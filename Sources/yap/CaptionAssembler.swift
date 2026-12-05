import CoreMedia
import Foundation
import NaturalLanguage

// MARK: - CaptionAssembler

/// Turns the Whisper engine's final text into caption events. Final lines come from Whisper, or from
/// Apple's transcriber when Whisper lost most of a stretch of audio. With live text, the words after the
/// last final line are reported as tentative text (from Apple's transcriber when available, else from
/// Whisper). How any of it is shown is up to the sink.
@MainActor
final class CaptionAssembler {
    enum Layout {
        /// Lines that grow until a sentence ends, each followed by its notes (text output).
        case lines
        /// Timed cues of at most `maxLength` characters (SRT, VTT, JSON).
        case cues(maxLength: Int)
    }

    var preview: ApplePreview?
    var translator: CaptionTranslator? {
        didSet { sink.handle(.translatorActive(translator != nil)) }
    }
    var showsReading = false
    /// Readings pinned by the vocabulary file (一輝=かずき), used where the dictionary reads a line.
    var pins: [String: String] = [:]
    var whisperTentative = ""

    let sink: CaptionSink
    private let layout: Layout
    private var line = LineBuilder()
    /// Audio before this time (in seconds) already has final text.
    private var committedTime = 0.0
    /// Whisper's final lines for the audio since the last commit.
    private var pending: [(text: String, start: Double, end: Double)] = []
    /// Reports the notes (correction, reading, translation) of the last ended text line once they
    /// arrive. Each line's notes are chained after the previous line's, so they arrive in order and
    /// the LLM gets its requests one at a time. The captions carry on meanwhile; a line ending waits
    /// at most `noteWait` per commit for the previous line's notes, so they usually land under their own line.
    private var note: Task<Void, Never>?
    /// Apple's translation takes ~25 ms + 2 ms per character and an LLM about a second, so this
    /// rarely runs out; a slow model (20 s and more) would otherwise stall the captions.
    private let noteWait: Duration = .seconds(1)
    /// Apple's text for the audio since the last text line ended, the --correct hint for that line.
    /// It's collected per commit, so a line that ends partway through a commit shares that commit's
    /// text with the next line; the LLM is told the hint may cover a little more or less.
    private var appleSinceLineEnd = ""

    private func takeAppleSinceLineEnd(keeping rest: String) -> String {
        defer { appleSinceLineEnd = rest }
        return appleSinceLineEnd
    }
    /// Emits subtitle cues in order, each once its translation is ready, without holding up the captions.
    private var writing: Task<Void, Never>?

    init(layout: Layout, sink: CaptionSink) {
        self.layout = layout
        self.sink = sink
    }

    func start() {
        sink.handle(.listening)
    }

    func add(_ text: String, start: Double, end: Double) {
        pending.append((text, start, end))
    }

    /// Marks audio up to `time` as final and emits its lines, hiding the preview words they replaced.
    /// If Whisper dropped most of what Apple's transcriber heard (e.g. it hallucinated and was filtered),
    /// Apple's text is used instead.
    ///
    /// With the lines layout, the final text stays on the current line, with the preview's words
    /// continuing after it, until a sentence ends: at sentence-ending punctuation, when `endsLine`
    /// (the speaker paused for a while), or when the line grows long.
    ///
    /// With a translator, each line is translated once it's complete: with the lines layout when the
    /// line ends, so whole sentences are translated rather than halves. Translations are emitted when
    /// they arrive, so they don't delay the captions.
    func commit(upTo time: Double, endsLine: Bool) async {
        let commitEnd = max(committedTime, time)
        var lines = pending
        // What Apple's transcriber heard for this audio: a hint for --correct when the two disagree
        var appleHeard = ""
        if let settled = preview?.settle(pending.map(\.text).joined(), from: committedTime, to: commitEnd) {
            appleHeard = settled.heard
            if let fallback = settled.fallback {
                DebugFilters.replaced(pending.map(\.text).joined(), with: fallback)
                lines = [(fallback, committedTime, commitEnd)]
                // The line is Apple's text already, so there's nothing to compare it with
                appleHeard = ""
            }
        }
        appleSinceLineEnd += appleHeard
        pending = []
        committedTime = commitEnd
        // One deadline for the whole commit, which can end several lines
        let noteDeadline = ContinuousClock.now + noteWait
        for (index, line) in lines.enumerated() {
            let isLast = index == lines.count - 1
            await write(line.text, start: line.start, end: line.end, endsLine: endsLine && isLast, noteDeadline: noteDeadline,
                        appleHeard: appleHeard, isLastOfCommit: isLast)
        }
        if endsLine, lines.isEmpty, line.openWidth > 0 {
            await waitForNote(until: noteDeadline)
            if let ended = line.endLine() { emitLine(ended, appleHeard: takeAppleSinceLineEnd(keeping: "")) }
        }
        render()
    }

    /// The reading of `text`, if it's shown and differs from the text: the LLM's, when it read the
    /// line, or else the dictionary's with the pinned readings.
    private func reading(of text: String, llm: AlignedReading? = nil) -> String? {
        guard showsReading, JapaneseReading.hasKanji(text) else { return nil }
        if let llm, llm.text == text { return llm.reading }
        return JapaneseReading.hiragana(text, pins: pins)
    }

    /// Emits a line event, and for an ended line starts on its notes.
    private func emitLine(_ event: CaptionEvent, appleHeard: String) {
        sink.handle(event)
        if case let .line(id, text) = event {
            emitNotes(for: text, line: id, appleHeard: appleHeard)
        }
    }

    /// Emits the reading of a line that just ended, and its translation once it arrives, after the
    /// previous line's notes. Call `waitForNote()` before ending another line.
    ///
    /// With --correct, the reading waits for the correction too, so it's the reading of the corrected
    /// line, and the corrected line comes first.
    private func emitNotes(for text: String, line index: Int, appleHeard: String) {
        let translator = translator
        let sink = sink
        guard translator != nil || reading(of: text) != nil else {
            sink.handle(.notesDone(line: index))
            return
        }
        let previous = note
        note = Task {
            defer { sink.handle(.notesDone(line: index)) }
            await Self.waitCancellingWith(previous)
            guard !Task.isCancelled else { return }
            // The reading waits for the LLM when the LLM reads the line, or may correct it first
            let waitsForLLM = (translator?.corrects ?? false) || (translator?.reads ?? false)
            if !waitsForLLM, let reading = reading(of: text) {
                let ruby = AlignedReading(text: text, reading: reading)?.ruby
                sink.handle(.note(line: index, kind: .reading, text: reading, ruby: ruby))
            }
            guard let translator else { return }
            let result = await translator.process(text, appleHeard: appleHeard)
            if result.text != text {
                sink.handle(.note(line: index, kind: .correction, text: result.text))
            }
            if waitsForLLM, let reading = reading(of: result.text, llm: result.reading) {
                let ruby = result.reading.flatMap { $0.text == result.text ? $0.ruby : nil }
                    ?? AlignedReading(text: result.text, reading: reading)?.ruby
                sink.handle(.note(line: index, kind: .reading, text: reading, ruby: ruby))
            }
            if let translation = result.translation, !translation.isEmpty {
                sink.handle(.note(line: index, kind: .translation, text: translation))
            }
        }
    }

    /// Waits for `task`, and cancels it if the waiting task is cancelled. Notes and cues are chained,
    /// each task waiting for the one before, so cancelling the newest cancels them all: `yap web` does
    /// that to stop a capture whose LLM requests are slow to finish.
    private static func waitCancellingWith(_ task: Task<Void, Never>?) async {
        await withTaskCancellationHandler {
            await task?.value
        } onCancel: {
            task?.cancel()
        }
    }

    /// Waits until the last ended line's notes are emitted, but no later than `deadline`.
    private func waitForNote(until deadline: ContinuousClock.Instant) async {
        guard let note, deadline > .now else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await note.value }
            group.addTask { try? await Task.sleep(until: deadline, clock: .continuous) }
            await group.next()
            group.cancelAll()
        }
    }

    func render() {
        guard case .lines = layout, sink.wantsLiveText else { return }
        let text = preview?.text(after: committedTime) ?? whisperTentative
        if text.isEmpty {
            if let event = line.clearTentative() { sink.handle(event) }
        } else {
            sink.handle(line.showTentative(text))
        }
    }

    func finish() async {
        switch layout {
        case .lines:
            if let event = line.clearTentative() { sink.handle(event) }
            await Self.waitCancellingWith(note)
            if let ended = line.endLine() {
                emitLine(ended, appleHeard: takeAppleSinceLineEnd(keeping: ""))
                await Self.waitCancellingWith(note)
            }
        case .cues:
            await Self.waitCancellingWith(writing)
        }
        sink.handle(.finished)
    }

    private func write(
        _ text: String, start: Double, end: Double, endsLine: Bool, noteDeadline: ContinuousClock.Instant,
        appleHeard: String, isLastOfCommit: Bool
    ) async {
        switch layout {
        case .lines:
            let endsSentence = text.last.map { "。！？!?…".contains($0) } ?? false
            // 80 columns, not characters: a Japanese character takes two
            let endsLine = endsLine || endsSentence || line.openWidth + displayWidth(of: text) > 80
            if endsLine { await waitForNote(until: noteDeadline) }
            // Ending partway through the commit: the rest of its Apple text belongs to the next line too
            let event = line.appendFinal(text, endsLine: endsLine)
            if case .line = event {
                emitLine(event, appleHeard: takeAppleSinceLineEnd(keeping: isLastOfCommit ? "" : appleHeard))
            } else {
                sink.handle(event)
            }
        case let .cues(maxLength):
            appleSinceLineEnd = ""
            let previous = writing
            writing = Task {
                await Self.waitCancellingWith(previous)
                guard !Task.isCancelled else { return }
                await emitCues(text, start: start, end: end, maxLength: maxLength, appleHeard: appleHeard)
            }
        }
    }

    private func emitCues(_ heard: String, start: Double, end: Double, maxLength: Int, appleHeard: String) async {
        // Correct and translate the whole line, then split it into cues and share the translation out over them
        var text = heard
        var translation: String?
        var lineReading: AlignedReading?
        if let translator {
            let result = await translator.process(heard, appleHeard: appleHeard)
            text = result.text
            translation = result.translation
            lineReading = result.reading.flatMap { $0.text == result.text ? $0 : nil }
        }
        let cues = splitCaption(text, start: start, end: end, maxLength: maxLength)
        var translations: [String?] = Array(repeating: nil, count: cues.count)
        if let translation {
            translations = splitEvenly(translation, into: cues.count)
        }
        // Where each cue sits in the line, to give it its share of the LLM's reading
        let characters = Array(text)
        var cursor = 0
        for (cue, translation) in zip(cues, translations) {
            var cueReading = reading(of: cue.text)
            if let lineReading, cueReading != nil {
                let piece = Array(cue.text)
                if let start = (cursor...max(cursor, characters.count - piece.count)).first(where: {
                    $0 + piece.count <= characters.count && Array(characters[$0..<$0 + piece.count]) == piece
                }) {
                    cueReading = lineReading.reading(ofCharacters: start..<start + piece.count)
                    cursor = start + piece.count
                }
            }
            let timeRange = CMTimeRange(
                start: CMTime(seconds: cue.start, preferredTimescale: 1000),
                end: CMTime(seconds: cue.end, preferredTimescale: 1000)
            )
            sink.handle(.cue(Cue(timeRange: timeRange, text: cue.text, reading: cueReading, translation: translation)))
        }
    }
}

// MARK: - Cue splitting

/// Splits `text` into `count` pieces of similar length at word boundaries.
func splitEvenly(_ text: String, into count: Int) -> [String?] {
    guard count > 1 else { return [text] }
    let pieceLength = (text.count + count - 1) / count
    var pieces: [String?] = splitCaption(text, start: 0, end: 1, maxLength: max(1, pieceLength)).map(\.text)
    while pieces.count > count {
        let last = pieces.removeLast() ?? ""
        let previous = pieces.removeLast() ?? ""
        let separator = previous.last?.isASCII == true && last.first?.isASCII == true ? " " : ""
        pieces.append(previous + separator + last)
    }
    while pieces.count < count {
        pieces.append(nil)
    }
    return pieces
}

/// Splits a caption longer than `maxLength` characters into evenly sized pieces at word boundaries
/// (which `NLTokenizer` finds for Japanese too), and divides its time range in proportion to each
/// piece's length. Boundaries after punctuation are preferred, then Japanese boundaries between a
/// particle and the next content word (kana followed by kanji or katakana), as in subtitles.
func splitCaption(
    _ text: String,
    start: Double,
    end: Double,
    maxLength: Int
) -> [(text: String, start: Double, end: Double)] {
    guard maxLength > 0, text.count > maxLength else { return [(text, start, end)] }

    // Possible cut points, as character offsets: after each word and any punctuation or spaces following it
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    func isHiragana(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x3041...0x309F).contains($0.value) }
    }
    func isContentStart(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) || (0x30A0...0x30FF).contains($0.value) }
    }
    var cuts: [(offset: Int, bonus: Int)] = []
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
        var index = range.upperBound
        var afterPunctuation = false
        while index < text.endIndex, text[index].isPunctuation || text[index].isWhitespace {
            afterPunctuation = afterPunctuation || text[index].isPunctuation
            index = text.index(after: index)
        }
        guard index < text.endIndex, index > text.startIndex else { return true }
        let betweenWords = isHiragana(text[text.index(before: index)]) && isContentStart(text[index])
        cuts.append((text.distance(from: text.startIndex, to: index), afterPunctuation ? 4 : betweenWords ? 2 : 0))
        return true
    }

    // Cut nearest each evenly spaced target; a boundary after punctuation wins within a few characters
    func cutOffsets(pieceCount: Int) -> [Int] {
        var offsets: [Int] = [0]
        for piece in 1..<pieceCount {
            let target = text.count * piece / pieceCount
            let best = cuts
                .filter { $0.offset > offsets.last! }
                .min { cost($0, target) < cost($1, target) }
            if let best { offsets.append(best.offset) }
        }
        offsets.append(text.count)
        return offsets
    }
    func fits(_ offsets: [Int]) -> Bool {
        zip(offsets, offsets.dropFirst()).allSatisfy { $1 - $0 <= maxLength }
    }

    // Use more pieces until every piece fits; cut within a word only if no word boundary allows it
    var pieceCount = (text.count + maxLength - 1) / maxLength
    let mostPieces = pieceCount * 2
    var offsets = cutOffsets(pieceCount: pieceCount)
    while !fits(offsets), pieceCount < mostPieces {
        pieceCount += 1
        offsets = cutOffsets(pieceCount: pieceCount)
    }
    if !fits(offsets) {
        var fitted = [0]
        for offset in offsets.dropFirst() {
            while offset - fitted.last! > maxLength {
                fitted.append(fitted.last! + maxLength)
            }
            fitted.append(offset)
        }
        offsets = fitted
    }

    let characters = Array(text)
    return zip(offsets, offsets.dropFirst()).compactMap { from, to in
        let piece = String(characters[from..<to]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else { return nil }
        return (
            piece,
            start + (end - start) * Double(from) / Double(text.count),
            start + (end - start) * Double(to) / Double(text.count)
        )
    }

    func cost(_ cut: (offset: Int, bonus: Int), _ target: Int) -> Int {
        abs(cut.offset - target) - cut.bonus
    }
}
