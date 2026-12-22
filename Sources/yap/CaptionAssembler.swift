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
    /// A commit whose fallback waits for Apple to hear the rest of the sentence (see `commit`).
    private var waitingCommit: (end: Double, endsLine: Bool)?

    let sink: CaptionSink
    private let layout: Layout
    private var line = LineBuilder()
    /// Audio before this time (in seconds) already has final text.
    private var committedTime = 0.0
    /// Where the last line written ends (in seconds).
    private var writtenEnd = 0.0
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
    /// Where each Whisper line sits in the text line in progress, to time the cues cut from it.
    private var openSpans: [(characters: Range<Int>, start: Double, end: Double)] = []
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
    /// `mayWait`: Apple's text for this audio may stand in for Whisper's later, once Apple has heard the
    /// rest of the sentence. The Whisper lines stay pending until then.
    func commit(upTo time: Double, endsLine: Bool, mayWait: Bool = true) async {
        let commitEnd = max(committedTime, time)
        var lines = pending
        // What Apple's transcriber heard for this audio: a hint for --correct when the two disagree
        var appleHeard = ""
        if let settled = preview?.settle(pending.map(\.text).joined(), from: committedTime, to: commitEnd, mayWait: mayWait) {
            if settled.waits {
                waitingCommit = (commitEnd, endsLine)
                render()
                return
            }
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
        waitingCommit = nil
        // One deadline for the whole commit, which can end several lines
        let noteDeadline = ContinuousClock.now + noteWait
        for (index, line) in lines.enumerated() {
            let isLast = index == lines.count - 1
            // A decode's audio runs a little past its speech, and the next utterance's starts a little
            // before its own (the lead-in), so Whisper can time a line to start before the last one
            // ended. Cues are shown one at a time, so a line starts where the last one ended at the earliest.
            let start = max(line.start, writtenEnd)
            let end = max(line.end, start)
            writtenEnd = end
            await write(line.text, start: start, end: end, endsLine: endsLine && isLast, noteDeadline: noteDeadline,
                        appleHeard: appleHeard, isLastOfCommit: isLast, upcoming: lines[(index + 1)...].map(\.text))
        }
        if endsLine, lines.isEmpty, line.openWidth > 0 {
            await waitForNote(until: noteDeadline)
            if let ended = line.endLine() { lineEnded(ended, appleHeard: takeAppleSinceLineEnd(keeping: "")) }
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

    /// A line ended (`event` is `.line`). With the lines layout it's emitted and its notes follow; with
    /// the cues layout it's corrected, translated and read as a whole, then emitted as cues.
    private func lineEnded(_ event: CaptionEvent, appleHeard: String) {
        let timeline = CueTimeline(spans: openSpans)
        openSpans = []
        guard case let .line(id, text) = event else { return }
        switch layout {
        case .lines:
            sink.handle(event)
            emitNotes(for: text, line: id, appleHeard: appleHeard)
        case let .cues(maxLength):
            let previous = writing
            writing = Task {
                await Self.waitCancellingWith(previous)
                guard !Task.isCancelled else { return }
                await emitCues(text, timeline: timeline, maxLength: maxLength, appleHeard: appleHeard)
            }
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
            if let gist = result.gist {
                sink.handle(.note(line: index, kind: .gist, text: gist))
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
        let text = tentativeText()
        if text.isEmpty {
            if let event = line.clearTentative() { sink.handle(event) }
        } else {
            sink.handle(line.showTentative(text))
        }
    }

    /// The words after the final text: the Whisper lines of a commit not written yet (`upcoming`), then
    /// what is still being heard. Settling a commit hides its audio from the preview before its lines are
    /// written one by one, so the lines still to come are shown here; otherwise they would vanish until
    /// written, and the preview words they replaced would show next to the final text meanwhile.
    private func tentativeText(upcoming: [String] = []) -> String {
        (upcoming + [preview?.text(after: committedTime) ?? whisperTentative]).reduce("") { text, piece in
            if let last = text.last, let first = piece.first, LineBuilder.needsSpace(between: last, and: first) {
                return text + " " + piece
            }
            return text + piece
        }
    }

    func finish() async {
        if let waiting = waitingCommit {
            await commit(upTo: waiting.end, endsLine: true, mayWait: false)
        }
        if let event = line.clearTentative() { sink.handle(event) }
        await Self.waitCancellingWith(note)
        if let ended = line.endLine() {
            lineEnded(ended, appleHeard: takeAppleSinceLineEnd(keeping: ""))
        }
        await Self.waitCancellingWith(note)
        await Self.waitCancellingWith(writing)
        sink.handle(.finished)
    }

    /// Adds a final Whisper line to the text line in progress, which ends at the end of a sentence, a
    /// long pause or 80 columns. Both layouts build lines the same way, so text and subtitle output
    /// correct, translate and read the same unit.
    private func write(
        _ text: String, start: Double, end: Double, endsLine: Bool, noteDeadline: ContinuousClock.Instant,
        appleHeard: String, isLastOfCommit: Bool, upcoming: [String] = []
    ) async {
        let endsSentence = text.last.map { "。！？!?…".contains($0) } ?? false
        // 80 columns, not characters: a Japanese character takes two
        let endsLine = endsLine || endsSentence || line.openWidth + displayWidth(of: text) > 80
        if endsLine { await waitForNote(until: noteDeadline) }
        let showsLive = if case .lines = layout { sink.wantsLiveText } else { false }
        let event = line.appendFinal(text, endsLine: endsLine, tentative: showsLive ? tentativeText(upcoming: upcoming) : "")
        // The Whisper line is the end of the text line so far (after a space, if one was put before it)
        let lineLength: Int = switch event {
        case let .live(final, _): final.count
        case let .line(_, text): text.count
        default: 0
        }
        openSpans.append((max(0, lineLength - text.count)..<lineLength, start, end))
        if case .line = event {
            // Ending partway through the commit: the rest of its Apple text belongs to the next line too
            lineEnded(event, appleHeard: takeAppleSinceLineEnd(keeping: isLastOfCommit ? "" : appleHeard))
            // Keep showing the words after the line rather than clearing them until the commit is written
            if showsLive, case let tentative = tentativeText(upcoming: upcoming), !tentative.isEmpty {
                sink.handle(line.showTentative(tentative))
            }
        } else if case .lines = layout {
            sink.handle(event)
        }
    }

    /// Corrects, translates and reads the whole line, then splits it into cues timed by the Whisper
    /// lines it was made of, and shares the translation and the reading out over them.
    private func emitCues(_ heard: String, timeline: CueTimeline, maxLength: Int, appleHeard: String) async {
        var text = heard
        var translation: String?
        var llmReading: AlignedReading?
        if let translator {
            let result = await translator.process(heard, appleHeard: appleHeard)
            text = result.text
            translation = result.translation
            llmReading = result.reading.flatMap { $0.text == result.text ? $0 : nil }
        }
        // The line's reading, as text output shows it: the LLM's, or else the dictionary's for the whole line
        let lineReading = llmReading ?? reading(of: text).flatMap { AlignedReading(text: text, reading: $0) }
        // Cut by character offsets (a time range of 0...count gives them back), then timed by the timeline.
        // A correction can change the line's length a little, so offsets are scaled to the heard line.
        let cues = splitCaption(text, start: 0, end: Double(text.count), maxLength: maxLength)
        let scale = text.isEmpty ? 1 : Double(heard.count) / Double(text.count)
        let translations: [String?] = translation.map { shareOut($0, over: cues.map(\.text)).map { $0.isEmpty ? nil : $0 } }
            ?? Array(repeating: nil, count: cues.count)
        for (cue, translation) in zip(cues, translations) {
            var cueReading: String?
            if showsReading, JapaneseReading.hasKanji(cue.text) {
                cueReading = lineReading.map { $0.reading(ofCharacters: Int(cue.start)..<Int(cue.end)) } ?? reading(of: cue.text)
            }
            let timeRange = CMTimeRange(
                start: CMTime(seconds: timeline.time(atCharacter: cue.start * scale, startingCue: true), preferredTimescale: 1000),
                end: CMTime(seconds: timeline.time(atCharacter: cue.end * scale, startingCue: false), preferredTimescale: 1000)
            )
            let ruby = cueReading.flatMap { AlignedReading(text: cue.text, reading: $0)?.ruby }
            sink.handle(.cue(Cue(timeRange: timeRange, text: cue.text, reading: cueReading, ruby: ruby, translation: translation)))
        }
    }
}

// MARK: - CueTimeline

/// The Whisper lines a text line was made of: which characters of it each one is, and its audio. Gives
/// the time at any character, so a cue cut from the line starts and ends where its words were heard.
struct CueTimeline {
    var spans: [(characters: Range<Int>, start: Double, end: Double)]

    /// The time at character `offset`, spread evenly over the Whisper line it's in. At the boundary
    /// between two Whisper lines, a cue's start is when the next one starts and a cue's end is when the
    /// previous one ends, so no cue is shown over the pause between them. The same goes for an offset
    /// on the space put between them.
    func time(atCharacter offset: Double, startingCue: Bool) -> Double {
        for (index, span) in spans.enumerated() where startingCue ? offset < Double(span.characters.upperBound) : offset <= Double(span.characters.upperBound) {
            let lower = Double(span.characters.lowerBound)
            if !startingCue, offset <= lower, index > 0 { return spans[index - 1].end }
            guard offset > lower, !span.characters.isEmpty else { return span.start }
            return span.start + (span.end - span.start) * (offset - lower) / Double(span.characters.count)
        }
        return spans.last?.end ?? 0
    }
}

/// `translation` split at word boundaries (which `NLTokenizer` finds for Chinese too) into one piece per
/// cue, each as long as its cue in proportion, preferring cuts after the end of a sentence, then after
/// other punctuation. A word is never cut or repeated: when there are fewer words than cues ("Yes." over
/// two), each word goes on one cue, in order from the first, and the cues after them get "" (no
/// translation). Repeating a word on each cue made the viewer read it twice ("Go", "Go", "now").
func shareOut(_ translation: String, over cues: [String]) -> [String] {
    let count = cues.count
    guard count > 1 else { return [translation] }
    // Each word with the spaces and punctuation after it, so the words put together are the translation
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = translation
    var starts = [translation.startIndex]
    tokenizer.enumerateTokens(in: translation.startIndex..<translation.endIndex) { range, _ in
        if range.lowerBound > starts.last! { starts.append(range.lowerBound) }
        return true
    }
    let words = zip(starts, starts.dropFirst() + [translation.endIndex]).map { String(translation[$0..<$1]) }
    let trimmed = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard words.count > count else {
        return (0..<count).map { $0 < words.count ? trimmed(words[$0]) : "" }
    }
    // Cut before word `index`, nearest each evenly spaced target, leaving a word for every piece after it
    var ends = [0]
    var lengthBefore = [0]
    for word in words { lengthBefore.append(lengthBefore.last! + word.count) }
    let cueLengths = cues.map { max(1, $0.count) }
    let cueTotal = Double(cueLengths.reduce(0, +))
    for piece in 1..<count {
        let target = Double(lengthBefore.last!) * Double(cueLengths.prefix(piece).reduce(0, +)) / cueTotal
        let candidates = (ends.last! + 1)...(words.count - (count - piece))
        func cost(_ index: Int) -> Double {
            let last = trimmed(words[index - 1]).last
            let bonus = last.map { "。！？.!?".contains($0) } == true ? 6.0 : last?.isPunctuation == true ? 3 : 0
            return abs(Double(lengthBefore[index]) - target) - bonus
        }
        guard let best = candidates.min(by: { cost($0) < cost($1) }) else { break }
        ends.append(best)
    }
    ends.append(words.count)
    return zip(ends, ends.dropFirst()).map { trimmed(words[$0..<$1].joined()) }
}

// MARK: - Cue splitting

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
