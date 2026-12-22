import CoreMedia
import Foundation

// MARK: - CaptionEvent

/// What `yap listen` produces, independent of how it's shown. The caption engine only emits these;
/// a `CaptionSink` turns them into terminal text, subtitle cues or the JSON event stream.
enum CaptionEvent {
    enum NoteKind: String {
        case correction, reading, translation
        /// The line in a few words, with **bold** around what matters most; empty if it says nothing.
        case gist
    }

    /// Audio is being transcribed.
    case listening
    /// The line in progress changed: its final text so far and the in-progress words after it.
    case live(final: String, tentative: String)
    /// A line ended. Ids count up from 1.
    case line(id: Int, text: String)
    /// A note for an ended line. A reading carries `ruby`: `[[text, reading]]` pieces, where the reading
    /// is present only for kanji.
    case note(line: Int, kind: NoteKind, text: String, ruby: [[String]]? = nil)
    /// The line has all the notes it will get.
    case notesDone(line: Int)
    /// A timed subtitle cue (SRT, VTT, JSON output).
    case cue(Cue)
    /// Whether lines are being translated, which the terminal shows by coloring the original text.
    case translatorActive(Bool)
    /// No more events follow.
    case finished
}

struct Cue {
    struct Word {
        var text: String
        var timeRange: CMTimeRange
    }

    var timeRange: CMTimeRange
    var text: String
    var reading: String?
    /// `reading` lined up with `text`, for ruby: runs of text, each with its reading if it has kanji.
    var ruby: [[String]]?
    var translation: String?
    var words: [Word]?
}

// MARK: - CaptionSink

@MainActor
protocol CaptionSink: AnyObject {
    /// Whether the sink shows in-progress text, so the engine should produce it.
    var wantsLiveText: Bool { get }
    func handle(_ event: CaptionEvent)
}

/// The sink for `yap listen`'s output options.
@MainActor
func makeCaptionSink(format: OutputFormat, eventStream: Bool, locale: Locale) -> CaptionSink {
    if eventStream { return EventStreamSink() }
    if format == .txt { return TerminalSink(redraw: isatty(STDOUT_FILENO) != 0) }
    return SubtitleSink(format: format, locale: locale)
}

// MARK: - EventStreamSink

/// Machine-readable output for `yap listen --event-stream`, which `yap web` reads: one JSON object per
/// line on stdout.
///
/// - `{"type":"status","state":"listening"}`
/// - `{"type":"live","final":"…","tentative":"…"}`
/// - `{"type":"line","id":3,"text":"…"}`
/// - `{"type":"note","line":3,"kind":"correction|reading|translation|gist","text":"…","ruby":[[…]]}`
/// - `{"type":"notesDone","line":3}`
final class EventStreamSink: CaptionSink {
    private struct Wire: Encodable {
        var type: String
        var state: String?
        var final: String?
        var tentative: String?
        var id: Int?
        var line: Int?
        var kind: String?
        var text: String?
        var ruby: [[String]]?
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    var wantsLiveText: Bool { true }

    func handle(_ event: CaptionEvent) {
        guard let json = Self.json(for: event) else { return }
        FileHandle.standardOutput.write(Data((json + "\n").utf8))
    }

    /// The event as one line of JSON, or nil for the events the stream leaves out.
    static func json(for event: CaptionEvent) -> String? {
        let wire: Wire
        switch event {
        case .listening:
            wire = Wire(type: "status", state: "listening")
        case let .live(final, tentative):
            wire = Wire(type: "live", final: final, tentative: tentative)
        case let .line(id, text):
            wire = Wire(type: "line", id: id, text: text)
        case let .note(line, kind, text, ruby):
            wire = Wire(type: "note", line: line, kind: kind.rawValue, text: text, ruby: ruby)
        case let .notesDone(line):
            wire = Wire(type: "notesDone", line: line)
        case .cue, .translatorActive, .finished:
            return nil
        }
        guard let data = try? encoder.encode(wire) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - CallbackSink

/// Hands each event to a closure: how `yap web` receives the captions of the capture it runs.
final class CallbackSink: CaptionSink {
    private let receive: (CaptionEvent) -> Void

    init(_ receive: @escaping (CaptionEvent) -> Void) {
        self.receive = receive
    }

    var wantsLiveText: Bool { true }

    func handle(_ event: CaptionEvent) {
        receive(event)
    }
}

// MARK: - TerminalSink

/// Live text output. A line holds final text followed by dimmed tentative text, redrawn in place as
/// either changes, and its notes print under it as they arrive. When stdout is not a terminal, only
/// final text and notes are printed, one line at a time.
final class TerminalSink: CaptionSink {
    private let redraw: Bool
    /// Terminal rows the current line occupies.
    private var rows = 0
    /// The line in progress, as last drawn.
    private var open = ""
    private var tentative = ""
    /// ANSI color code for final text, or nil for the terminal's default color.
    private var finalColor: Int?
    private var lastLineID = 0
    private var lineTexts: [Int: String] = [:]
    /// Lines that have had a note printed (and so their heading, if they needed one).
    private var noted: Set<Int> = []

    init(redraw: Bool) {
        self.redraw = redraw
    }

    var wantsLiveText: Bool { redraw }

    func handle(_ event: CaptionEvent) {
        switch event {
        case .listening, .cue:
            break
        case let .live(final, tentative):
            open = final
            self.tentative = tentative
            draw(endingLine: false)
        case let .line(id, text):
            open = text
            tentative = ""
            draw(endingLine: true)
            lastLineID = id
            lineTexts[id] = text
        case let .note(line, kind, text, _):
            // A note that arrives after a later line has ended is headed by the start of its own line
            // (dimmed), so it isn't read as the later line's
            if noted.insert(line).inserted, lastLineID > line, let lineText = lineTexts[line] {
                let head = lineText.count > 16 ? "\(lineText.prefix(16))…" : lineText
                printNote("↑ \(head)", color: 2)
            }
            switch kind {
            case .correction: printNote("✎ \(text)", color: 32)
            case .reading: printNote(text, color: 33)
            case .translation: printNote(text)
            case .gist: if !text.isEmpty { printNote("▸ \(text)") }
            }
        case let .notesDone(line):
            lineTexts[line] = nil
            noted.remove(line)
        case let .translatorActive(active):
            // With a translation, the original text is shown in cyan and the translation in the default color
            finalColor = active ? 36 : nil
        case .finished:
            print()
        }
    }

    /// Prints a note line under the last ended line, in `color` (an ANSI color code, or nil for the
    /// terminal's default color). The current line, if any, is drawn again below it.
    private func printNote(_ note: String, color: Int? = nil) {
        defer { fflush(stdout) }
        guard redraw else {
            print(note)
            return
        }
        if rows > 1 { print("\u{1B}[\(rows - 1)A", terminator: "") }
        print("\r\u{1B}[J\(Self.colored(note, color))")
        rows = 0
        draw(endingLine: false)
    }

    private func draw(endingLine: Bool) {
        defer { fflush(stdout) }
        guard redraw else {
            if endingLine {
                print(open)
                open = ""
            }
            return
        }
        // Erase the line, which may have wrapped over several rows: move up to its first row,
        // return to column 0, and clear to the end of the screen. Then draw it again.
        if rows > 1 { print("\u{1B}[\(rows - 1)A", terminator: "") }
        print("\r\u{1B}[J\(Self.colored(open, finalColor))", terminator: "")
        if !tentative.isEmpty {
            print("\u{1B}[2m\(tentative)\u{1B}[0m", terminator: "")
        }
        if endingLine {
            print()
            open = ""
            rows = 0
        } else {
            rows = open.isEmpty && tentative.isEmpty ? 0 : terminalRows(for: open + tentative)
        }
    }

    private static func colored(_ text: String, _ color: Int?) -> String {
        guard let color, !text.isEmpty else { return text }
        return "\u{1B}[\(color)m\(text)\u{1B}[0m"
    }
}

// MARK: - SubtitleSink

/// SRT, VTT or JSON output: a header, the cues as they come, and a footer.
final class SubtitleSink: CaptionSink {
    /// A cue shorter than this is lengthened, up to the next cue's start: Whisper can end a short
    /// utterance early, and a 0.2 s 「はい」 only flashes on screen (BUG.md R13).
    nonisolated static let minimumDuration = 1.0

    private let format: OutputFormat
    private let locale: Locale
    private var segmentIndex = 0
    /// The last cue, written once the next one shows how far it may be lengthened.
    private var held: Cue?

    init(format: OutputFormat, locale: Locale) {
        self.format = format
        self.locale = locale
    }

    var wantsLiveText: Bool { false }

    func handle(_ event: CaptionEvent) {
        switch event {
        case .listening:
            if let header = format.header(locale: locale) {
                print(header)
            }
        case let .cue(cue):
            if let held { write(held, nextStart: cue.timeRange.start.seconds) }
            held = cue
        case .finished:
            if let held { write(held, nextStart: nil) }
            held = nil
            if segmentIndex > 0 { print() }
            if let footer = format.footer {
                print(footer)
            }
        case .live, .line, .note, .notesDone, .translatorActive:
            break
        }
    }

    /// `cue`'s time range, lengthened to `minimumDuration` where it ends before `nextStart`.
    nonisolated static func displayedRange(of cue: Cue, nextStart: Double?) -> CMTimeRange {
        let start = cue.timeRange.start.seconds, end = cue.timeRange.end.seconds
        guard end - start < minimumDuration else { return cue.timeRange }
        let lengthened = max(end, min(start + minimumDuration, nextStart ?? .infinity))
        return CMTimeRange(start: cue.timeRange.start, end: CMTime(seconds: lengthened, preferredTimescale: 1000))
    }

    private func write(_ cue: Cue, nextStart: Double?) {
        if segmentIndex > 0, let sep = format.segmentSeparator {
            print(sep, terminator: "")
        }
        segmentIndex += 1
        print(
            format.formatSegment(
                index: segmentIndex,
                timeRange: Self.displayedRange(of: cue, nextStart: nextStart),
                text: cue.text,
                words: cue.words?.map { ($0.text, $0.timeRange) },
                reading: cue.reading,
                ruby: cue.ruby,
                translation: cue.translation
            ),
            terminator: ""
        )
        fflush(stdout)
    }
}

// MARK: - LineBuilder

/// The text line in progress: final text, which can grow without ending the line, followed by
/// tentative text. Each change returns the event that reports it.
struct LineBuilder {
    private(set) var open = ""
    private(set) var tentative = ""
    private(set) var linesEnded = 0

    /// Columns the final text on the current line takes in a terminal.
    var openWidth: Int { displayWidth(of: open) }

    mutating func showTentative(_ text: String) -> CaptionEvent {
        tentative = text
        return .live(final: open, tentative: text)
    }

    /// Removes the tentative text, keeping the line's final text; nil if there was none.
    mutating func clearTentative() -> CaptionEvent? {
        guard !tentative.isEmpty else { return nil }
        tentative = ""
        return .live(final: open, tentative: "")
    }

    /// The pieces of a line are Whisper's segments, which end where the speaker paused or another one
    /// took over. Japanese pieces get a space between them, as Whisper puts within a segment at a pause
    /// (「やばすぎ 大丈夫ですか」), unless punctuation shows the break already (「。」 then 「次」). Other
    /// words get one after a letter, a digit or punctuation such as "…" or "," (BUG.md C9).
    static func needsSpace(between last: Character, and first: Character) -> Bool {
        if last.isWhitespace || first.isWhitespace { return false }
        let isJapanese = { (c: Character) in PreviewText.hasJapanese(String(c)) }
        let opens = [.openPunctuation, .initialPunctuation].contains(last.unicodeScalars.first?.properties.generalCategory)
        if isJapanese(last) || isJapanese(first) {
            return !last.isPunctuation && !first.isPunctuation && !last.isSymbol && !first.isSymbol
        }
        return (last.isLetter || last.isNumber || last.isPunctuation && !opens)
            && (first.isLetter || first.isNumber)
    }

    /// Adds final text to the current line, ending the line if `endsLine` (`.line`), else `.live` with
    /// `tentative` after it. The tentative text shown before can't stay: it had the words now final.
    mutating func appendFinal(_ text: String, endsLine: Bool, tentative: String = "") -> CaptionEvent {
        if let last = open.last, let first = text.first, Self.needsSpace(between: last, and: first) {
            open += " "
        }
        open += text
        self.tentative = tentative
        guard endsLine else { return .live(final: open, tentative: tentative) }
        return end()
    }

    /// Ends the current line if it has final text.
    mutating func endLine() -> CaptionEvent? {
        open.isEmpty ? nil : end()
    }

    private mutating func end() -> CaptionEvent {
        linesEnded += 1
        let event = CaptionEvent.line(id: linesEnded, text: open)
        open = ""
        tentative = ""
        return event
    }
}

extension AlignedReading {
    /// The pieces as `[text, reading]` pairs for ruby, with the reading only on kanji runs.
    var ruby: [[String]] {
        var result: [[String]] = []
        for piece in pieces {
            if piece.isKanji {
                result.append([piece.text, piece.reading])
            } else if let last = result.last, last.count == 1 {
                // Text without a reading joins the text before it
                result[result.count - 1] = [last[0] + piece.text]
            } else {
                result.append([piece.text])
            }
        }
        return result
    }
}
