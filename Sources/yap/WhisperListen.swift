import ArgumentParser
@preconcurrency import AVFoundation
import CoreMedia
import NaturalLanguage
@preconcurrency import Noora
import Speech
@preconcurrency import WhisperKit

// MARK: - Whisper engine for Listen

extension Listen {
    /// Reports that the translator couldn't be set up, naming what goes missing.
    func reportTranslatorFailure(_ error: Error, to notify: (String) -> Void) {
        let without = [translate != nil ? "translation" : nil, correct ? "correction" : nil].compactMap(\.self).joined(separator: " or ")
        notify("\(error.localizedDescription) Continuing without \(without).")
    }

    /// Live system-audio transcription with WhisperKit.
    ///
    /// Audio is collected into a pending utterance, which Whisper transcribes once speech pauses (or,
    /// without a pause, once it grows long). Apple's transcriber runs alongside: on a terminal it shows
    /// words as they're heard, and in every output format it supplies the text for lines Whisper loses.
    /// Without Apple's transcriber, live text output falls back to re-transcribing the pending audio
    /// to show Whisper's own tentative text.
    @MainActor func runWhisper(vocabulary terms: Vocabulary, sink: CaptionSink, control: CaptureControl) async throws {
        let vocabulary = terms.terms
        let checks = WhisperFilter.Check.enabled(disabling: noFilter)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(WhisperKit.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw ListenError.noCompatibleAudioFormat
        }
        let sampleRate = Double(WhisperKit.sampleRate)

        // Start capturing first, so speech during the (possibly long) model load is buffered, not lost
        let audio = PendingAudio()
        let previewInput = PreviewInput()
        // With --replay, the loop below reads the file itself, on the recording's time (see `Replay`)
        var replayFeed: Replay?
        let source: LiveAudioSource
        if replay, let input {
            let file = try await FileAudioSource(path: input, format: targetFormat, speed: 1) { _ in }
            replayFeed = Replay(source: file, audio: audio, sampleRate: sampleRate, environment: control.environment)
            source = file
        } else {
            source = try await makeAudioSource(input: input, speed: inputSpeed, capture: capture, format: targetFormat, notify: control.notify) { buffer in
                audio.append(buffer)
                previewInput.feed(buffer)
            }
        }
        let shutdown = once {
            await source.stop()
            audio.finish()
        }
        if replayFeed == nil { try await source.start(onEnd: shutdown) }
        control.started(shutdown)
        let timing = DebugTiming.isEnabled ? DebugTiming(sampleRate: sampleRate, speed: input == nil ? 1 : inputSpeed) : nil

        let output = CaptionAssembler(layout: outputFormat == .txt ? .lines : .cues(maxLength: maxLength), sink: sink)
        let live = outputFormat == .txt && sink.wantsLiveText
        // Set up the translator while the Whisper model loads, rather than before it: done first, it
        // delayed the first line by 1–3 s. The LLM's test request doesn't hold anything up at all.
        var translatorSetup: Task<CaptionTranslator?, Never>?
        if translate != nil || correct {
            let (locale, translate, translator, correct, reading, gist) = (locale, translate, translator, correct, reading, gist)
            let context = context.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
            translatorSetup = Task {
                do {
                    return try await CaptionTranslator.make(
                        from: locale, to: translate, backend: translator, corrects: correct, readings: reading, gists: gist,
                        vocabulary: terms, context: context,
                        environment: control.environment, notify: control.notify
                    )
                } catch {
                    reportTranslatorFailure(error, to: control.notify)
                    return nil
                }
            }
        }

        // Apple's transcriber is small and quick to start, so it comes before the Whisper model
        var preview: ApplePreview?
        var previewFlushed = false
        // Stop capturing however this ends, a thrown error included (nothing on a normal end, which has stopped already)
        defer {
            preview?.stop()
            Task { await shutdown() }
        }
        if self.preview {
            do {
                let started = try await ApplePreview.start(
                    locale: locale,
                    vocabulary: vocabulary,
                    sourceFormat: targetFormat
                ) {
                    Task { @MainActor in output.render() }
                }
                if replay, let input {
                    // Apple hears the whole recording first, so what it supplies doesn't depend on timing
                    let file = try await FileAudioSource(path: input, format: targetFormat, speed: 1) { _ in }
                    while let buffer = file.read(count: 16000) { started.feed(buffer) }
                    await started.flush()
                    previewFlushed = true
                } else {
                    // Catch it up on the audio captured so far, then feed it live, keeping both timelines aligned
                    source.queue.sync {
                        previewInput.attach(started, replaying: audio.snapshot().samples, format: targetFormat)
                    }
                }
                preview = started
            } catch {
                control.notify("Apple transcriber unavailable (\(error.localizedDescription)); using Whisper output only.")
            }
        }
        output.preview = preview
        output.showsReading = reading
        output.pins = terms.readings

        let activity: SpeechActivity
        if vad == .silero {
            do {
                activity = try await SileroModelStore.load()
            } catch {
                control.notify("Silero voice detection unavailable (\(error.localizedDescription)); using loudness instead.")
                activity = EnergyActivity()
            }
        } else {
            activity = EnergyActivity()
        }

        nonisolated(unsafe) let whisper = try await WhisperModelStore.loaded(model: whisperModel, repo: whisperRepo)
        control.notify("Whisper model: \(WhisperModelStore.describe(model: whisperModel, repo: whisperRepo))")
        if let translatorSetup, let made = await translatorSetup.value {
            output.translator = made
            Task {
                do {
                    try await made.verify()
                } catch {
                    reportTranslatorFailure(error, to: control.notify)
                    if output.translator === made { output.translator = nil }
                }
            }
        }
        var options = DecodingOptions(
            task: .transcribe,
            language: locale.language.languageCode?.identifier,
            temperature: 0,
            // A fallback decodes the audio again; more than one rarely helps and made the slowest
            // lines take 3–4 s (measured on four drama clips: the same CER with 1 as with 3)
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            detectLanguage: locale.language.languageCode == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            // WhisperKit skips the last second of the audio (1 s by default) to avoid hallucinating at
            // the end of long recordings, so an utterance of a second or less was never decoded at all.
            // Each utterance here ends at a detected pause, so there's no ragged end to protect.
            windowClipTime: 0.2
        )
        // Whisper conditions on the prompt as preceding text: the vocabulary biases spelling toward its
        // terms, and the previous line gives short utterances the context they lack on their own
        // (未来永劫 alone can come out as "Mira, Diego").
        let tokenizer = whisper.tokenizer
        func tokens(_ text: String, limit: Int) -> [Int] {
            guard let tokenizer, !text.isEmpty else { return [] }
            return Array(
                tokenizer.encode(text: " " + text)
                    .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
                    .suffix(limit)
            )
        }
        // Every prompt token is one more decoder step on every decode, so the list is capped. Whole
        // terms are kept from the top of the file, so a long file loses its last terms, not its first.
        // The longest prefix of terms that fits, found by halving: a prefix with more terms never has
        // fewer tokens, and trying every length re-tokenized the whole list each time.
        func prompt(fitting terms: [String]) -> (tokens: [Int], kept: Int) {
            func prompt(_ count: Int) -> [Int] { tokens(terms.prefix(count).joined(separator: "、"), limit: .max) }
            let whole = prompt(terms.count)
            guard whole.count > 160 else { return (whole, terms.count) }
            var fits = 0, tooLong = terms.count
            while tooLong - fits > 1 {
                let middle = (fits + tooLong) / 2
                if prompt(middle).count <= 160 { fits = middle } else { tooLong = middle }
            }
            return (prompt(fits), fits)
        }
        let (vocabularyTokens, keptTerms) = prompt(fitting: vocabulary)
        if keptTerms < vocabulary.count {
            control.notify(
                "--vocabulary: using the first \(keptTerms) of \(vocabulary.count) terms; the rest don't fit in Whisper's 160-token prompt."
            )
        }
        var previousLine = ""

        output.start()

        /// What the last decode's own filtering removed. Reported only when the decode is used for a
        /// line, so the filter log leaves out tentative and discarded speculative decodes.
        var decodeNotes: [String] = []

        // With Apple's transcriber running, each decode is prompted only with the terms it heard in that
        // audio (see `VocabularySelection`); YAP_VOCABULARY_PROMPT=all prompts with the whole list
        let selection = preview != nil && !vocabulary.isEmpty && control.environment["YAP_VOCABULARY_PROMPT"] != "all"
            ? VocabularySelection(terms) : nil
        /// `samples` start at absolute sample position `start`.
        func transcribe(_ samples: [Float], from start: Int, withPreviousLine: Bool = true) async throws -> [TranscriptionSegment] {
            decodeNotes = []
            // Only the end of the previous line matters as context, and each prompt token costs decode time
            var termTokens = vocabularyTokens
            if let selection, let preview {
                let heard = preview.text(from: Double(start) / sampleRate, to: Double(start + samples.count) / sampleRate)
                let chosen = selection.terms(heardIn: heard)
                // Whole terms, from the top of the list, as for the whole list
                termTokens = prompt(fitting: chosen).tokens
                VocabularySelection.debug(chosen, heard: heard)
            }
            let prompt = termTokens + (withPreviousLine ? tokens(previousLine, limit: 16) : [])
            options.promptTokens = prompt.isEmpty ? nil : prompt
            timing?.decodeBegan()
            let results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
            timing?.decodeEnded(temperatures: results.flatMap(\.segments).map(\.temperature))
            // Audio that would have arrived while decoding
            replayFeed?.advanceByDecode()
            if results.flatMap(\.segments).isEmpty {
                decodeNotes.append(String(format: "Whisper heard no words in %.1f s of speech", Double(samples.count) / sampleRate))
            }
            return results
                .flatMap(\.segments)
                .map { segment in
                    // A character split across tokens can decode as U+FFFD
                    var segment = segment
                    segment.text = segment.text.replacingOccurrences(of: "\u{FFFD}", with: "")
                    // WhisperKit gives every segment the confidence and compression ratio of the whole
                    // decode, so one unclear stretch got every line of a long utterance dropped. Judge
                    // each segment on its own tokens instead.
                    let logProbs = segment.tokenLogProbs.flatMap(\.values)
                    if !logProbs.isEmpty {
                        segment.avgLogprob = logProbs.reduce(0, +) / Float(logProbs.count)
                    }
                    if let tokenizer {
                        let textTokens = segment.tokens.filter { $0 < tokenizer.specialTokens.specialTokenBegin }
                        if !textTokens.isEmpty {
                            segment.compressionRatio = TextUtilities.compressionRatio(of: textTokens)
                        }
                    }
                    return segment
                }
                .filter {
                    // A line without letters is never shown; the rest only with the check on
                    let empty = WhisperFilter.letters($0.text).isEmpty
                    guard empty || (checks.contains(.hallucination) && WhisperFilter.isLikelyHallucination($0)) else { return true }
                    decodeNotes.append(DebugFilters.dropNote($0.text, reason: "hallucination or filler"))
                    return false
                }
        }

        var recentFinals: [String] = []
        /// `audio` is what was transcribed, from `offset`.
        func emitFinal(_ segment: TranscriptionSegment, offset: Int, audio: [Float]) async throws {
            let length = audio.count
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let base = Double(offset) / sampleRate
            // For a short utterance Whisper can place the end well past the audio it was given (its
            // window is padded to 30 s), overlapping the next line
            let end = base + min(Double(segment.end), Double(length) / sampleRate)
            let start = min(base + Double(segment.start), end)
            let unreliability = WhisperFilter.unreliability(of: segment, vocabulary: vocabulary, checks: checks)
            DebugSettle.segment(text, start: start, end: end, avgLogprob: segment.avgLogprob,
                                compressionRatio: segment.compressionRatio, dropped: unreliability)
            if let reason = unreliability {
                DebugFilters.dropped(text, reason: reason)
                return
            }
            // A line nearly identical to a recent one may be Whisper looping: prompted with the previous
            // line, it can hear that line again in new audio (over music, say). Or the speaker said it
            // again. Decode the line's audio once more without the previous line: a real repeat is
            // heard again, a loop isn't.
            if checks.contains(.duplicate), let recent = recentFinals.first(where: { WhisperFilter.isNearDuplicate(text, $0) }) {
                let margin = Int(sampleRate * 0.2)
                let from = max(0, Int(Double(segment.start) * sampleRate) - margin)
                let to = min(length, Int(Double(segment.end) * sampleRate) + margin)
                let notes = decodeNotes
                let again = from < to ? try await transcribe(Array(audio[from..<to]), from: offset + from, withPreviousLine: false) : []
                decodeNotes = notes
                let heardAgain = again.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined()
                guard WhisperFilter.isNearDuplicate(heardAgain, recent) else {
                    DebugFilters.dropped(text, reason: "near-duplicate of 「\(recent)」, heard as 「\(heardAgain)」 without it as the prompt")
                    return
                }
                DebugFilters.keptRepeat(text, heardAgain: heardAgain)
            }
            recentFinals = Array((recentFinals + [text]).suffix(3))
            previousLine = text
            output.add(text, start: start, end: end)
        }

        // Each utterance is transcribed once, at its pause, whatever the output. Without Apple's
        // transcriber, live text shows Whisper's own tentative text: the pending audio decoded again,
        // at most once a second (BUG.md C6: re-decoding it every 0.3 s cost +78% CPU).
        let showsWhisperTentative = preview == nil && live
        var lastTentativeDecode = ContinuousClock.now - .seconds(1)
        func tentativeText(_ segments: [TranscriptionSegment]) -> String {
            segments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined()
        }
        var analyzedUpTo = 0
        var segmenter = UtteranceSegmenter(
            sampleRate: sampleRate,
            // For experiments: YAP_SPECULATE_AFTER=0.1 transcribes after 0.1 s of quiet instead of 0.2 s
            speculateAfter: control.environment["YAP_SPECULATE_AFTER"].flatMap(Double.init) ?? 0.2,
            leadIn: control.environment["YAP_LEAD_IN"].flatMap(Double.init) ?? 0.6
        )
        /// The speculative decode `segmenter` holds the position of: final lines for that audio if its
        /// pause is confirmed, and the filter notes to report with them.
        var speculative: (segments: [TranscriptionSegment], notes: [String])?

        capture: while true {
            replayFeed?.advance(by: 0)
            let (samples, offset, finished) = audio.snapshot()
            if finished, !previewFlushed {
                // Apple's transcriber holds back its text for the last words until its input ends;
                // get it before the final commit, which may need it as the fallback
                await preview?.flush()
                previewFlushed = true
            }
            let end = offset + samples.count
            if end > analyzedUpTo {
                activity.add(samples[max(0, analyzedUpTo - offset)...])
                analyzedUpTo = end
            }

            switch segmenter.next(offset: offset, end: end, finished: finished, activity: activity) {
            case .wait:
                if replayFeed != nil {
                    replayFeed?.advance(by: 0.1)
                } else {
                    try await Task.sleep(for: .milliseconds(100))
                }

            case let .silence(dropUpTo, commitUpTo, endsLine):
                // Nothing worth transcribing; keep a short tail in case speech is starting
                audio.drop(upTo: dropUpTo)
                await output.commit(upTo: commitUpTo, endsLine: endsLine)
                if finished { break capture }

            case let .trimLeading(dropUpTo):
                audio.drop(upTo: dropUpTo)

            case let .finalize(length, speechEnd, reusesSpeculation, discardsSpeculation, dropUpTo, commitUpTo, endsLine, reason):
                let utterance = Array(samples[..<length])
                let segments: [TranscriptionSegment]
                if reusesSpeculation, let speculative {
                    segments = speculative.segments
                    DebugFilters.report(speculative.notes)
                    timing?.speculationUsed()
                } else {
                    if discardsSpeculation { timing?.speculationWasted() }
                    segments = try await transcribe(utterance, from: offset)
                    DebugFilters.report(decodeNotes)
                }
                speculative = nil
                // Whisper's tentative text for this audio goes before its final lines are shown
                output.whisperTentative = ""
                for segment in segments {
                    try await emitFinal(segment, offset: offset, audio: utterance)
                }
                audio.drop(upTo: dropUpTo)
                await output.commit(upTo: commitUpTo, endsLine: endsLine)
                if reason == .end { break capture }
                timing?.lineWritten(speechEnd: speechEnd, audioLength: length, reason: reason.rawValue)

            case let .speculate(length, _, discardsSpeculation):
                if discardsSpeculation { timing?.speculationWasted() }
                let segments = try await transcribe(Array(samples[..<length]), from: offset)
                speculative = (segments, decodeNotes)
                if showsWhisperTentative {
                    output.whisperTentative = tentativeText(segments)
                    output.render()
                }

            case .continuing:
                if showsWhisperTentative, ContinuousClock.now - lastTentativeDecode >= .seconds(1) {
                    let notes = decodeNotes
                    output.whisperTentative = tentativeText(try await transcribe(samples, from: offset))
                    decodeNotes = notes
                    lastTentativeDecode = .now
                    output.render()
                }
            }
        }

        preview?.stop()
        await output.finish()
        timing?.summary()
    }
}

// MARK: - Replay

/// `--replay`: moves `audio` along the recording's own time instead of the clock. The loop advances
/// it by 0.1 s where it would sleep that long, and each decode by `decodeCost`, so what the loop sees
/// at each step, and so the captions, depend only on the recording.
struct Replay {
    let source: FileAudioSource
    let audio: PendingAudio
    let sampleRate: Double
    /// Seconds of audio a decode counts as.
    let decodeCost: Double
    private var time = 0.0
    private var position = 0

    init(source: FileAudioSource, audio: PendingAudio, sampleRate: Double, environment: [String: String]) {
        self.source = source
        self.audio = audio
        self.sampleRate = sampleRate
        decodeCost = environment["YAP_REPLAY_DECODE_COST"].flatMap(Double.init) ?? 0.8
    }

    /// Moves time on by what a decode counts as.
    mutating func advanceByDecode() { advance(by: decodeCost) }

    /// Moves time on by `seconds` and appends the audio up to it, finishing `audio` at the end of the file.
    mutating func advance(by seconds: Double) {
        time += seconds
        let due = Int(time * sampleRate)
        while position < due {
            guard let buffer = source.read(count: min(1600, due - position)) else {
                audio.finish()
                return
            }
            audio.append(buffer)
            position += Int(buffer.frameLength)
        }
    }
}

// MARK: - PreviewInput

/// Forwards captured audio to Apple's transcriber once it has started. Used on the audio queue.
final class PreviewInput: @unchecked Sendable {
    private var preview: ApplePreview?

    func feed(_ buffer: AVAudioPCMBuffer) {
        preview?.feed(buffer)
    }

    /// Feeds `samples` (everything captured so far) to `preview`, then forwards live audio to it.
    func attach(_ preview: ApplePreview, replaying samples: [Float], format: AVAudioFormat) {
        let chunk = 1600
        for start in stride(from: 0, to: samples.count, by: chunk) {
            let count = min(chunk, samples.count - start)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channel = buffer.floatChannelData?[0] else { continue }
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { source in
                channel.update(from: source.baseAddress! + start, count: count)
            }
            preview.feed(buffer)
        }
        self.preview = preview
    }
}

// MARK: - ApplePreview

/// Runs Apple's SpeechTranscriber on the same audio, to show words as soon as they're heard and to
/// supply text for lines Whisper loses. Both transcribers receive identical audio from the start of
/// capture, so their timelines line up.
final class ApplePreview: @unchecked Sendable {
    private let lock = NSLock()
    private var text = PreviewText()
    private let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let analyzer: SpeechAnalyzer
    private var resultsTask: Task<Void, Never>?

    private init(
        format: AVAudioFormat,
        converter: AVAudioConverter,
        input: AsyncStream<AnalyzerInput>.Continuation,
        analyzer: SpeechAnalyzer
    ) {
        self.format = format
        self.converter = converter
        self.input = input
        self.analyzer = analyzer
    }

    static func start(
        locale: Locale,
        vocabulary: [String],
        sourceFormat: AVAudioFormat,
        onChange: @escaping @Sendable () -> Void
    ) async throws -> ApplePreview {
        try await reserveSpeechAssets(for: locale)
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        let modules: [any SpeechModule] = [transcriber]
        try await installSpeechAssets(for: locale, modules: modules)

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules),
              let converter = AVAudioConverter(from: sourceFormat, to: format) else {
            throw ListenError.noCompatibleAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try await analyzer.setContext(context)
        }
        try await analyzer.prepareToAnalyze(in: format)
        let (inputSequence, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        try await analyzer.start(inputSequence: inputSequence)

        let preview = ApplePreview(format: format, converter: converter, input: input, analyzer: analyzer)
        preview.resultsTask = Task.detached {
            do {
                for try await result in transcriber.results {
                    preview.update(result.text, isFinal: result.isFinal)
                    onChange()
                }
            } catch {
                // The preview is best effort; Whisper output continues without it
            }
        }
        return preview
    }

    /// Called on the audio queue with 16 kHz mono Float32 buffers.
    func feed(_ buffer: AVAudioPCMBuffer) {
        let capacity = AVAudioFrameCount(
            ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate)
        )
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let source = buffer
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return source
        }
        if error == nil, converted.frameLength > 0 {
            input.yield(AnalyzerInput(buffer: converted))
        }
    }

    /// Ends the input and waits for the transcriber's final results for the audio it was given.
    func flush() async {
        input.finish()
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
    }

    func stop() {
        input.finish()
        resultsTask?.cancel()
    }

    private func update(_ result: AttributedString, isFinal: Bool) {
        DebugSettle.apple(result, isFinal: isFinal)
        lock.withLock { text.update(result, isFinal: isFinal) }
    }

    /// Recognized text for audio after `time` seconds.
    func text(after time: Double) -> String {
        let text = lock.withLock { self.text }
        return text.text(after: time)
    }

    /// Recognized text for audio between `start` and `end` seconds, so far.
    func text(from start: Double, to end: Double) -> String {
        let text = lock.withLock { self.text }
        return text.text(from: start, to: end)
    }

    /// See `PreviewText.settle`.
    func settle(_ whisperText: String, from start: Double, to end: Double,
                mayWait: Bool = false) -> (heard: String, fallback: String?, waits: Bool) {
        lock.withLock {
            let consumedBefore = text.volatileConsumed
            let result = text.settle(whisperText, from: start, to: end, mayWait: mayWait)
            if DebugSettle.isEnabled {
                DebugSettle.settle([
                    "whisper": whisperText, "start": start, "end": end, "volatile": String(text.volatile.characters),
                    "consumedBefore": consumedBefore, "consumedAfter": text.volatileConsumed,
                    "heard": result.heard, "fallback": result.fallback ?? NSNull(), "mayWait": mayWait, "waits": result.waits,
                ])
            }
            return result
        }
    }

    /// True when `text` contains Japanese: CJK punctuation, kana (including half-width) or kanji.
    static func hasJapanese(_ text: String) -> Bool { PreviewText.hasJapanese(text) }
}

// MARK: - PendingAudio

/// Thread-safe buffer of 16 kHz mono samples that have not been finalized yet.
final class PendingAudio: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    /// Number of samples already dropped from the front, so absolute positions stay stable.
    private var offset = 0
    private var finished = false

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let chunk = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        lock.withLock { samples.append(contentsOf: chunk) }
    }

    func snapshot() -> (samples: [Float], offset: Int, finished: Bool) {
        lock.withLock { (samples, offset, finished) }
    }

    /// Drops samples before absolute position `position`.
    func drop(upTo position: Int) {
        lock.withLock {
            let count = min(max(0, position - offset), samples.count)
            samples.removeFirst(count)
            offset += count
        }
    }

    func finish() {
        lock.withLock { finished = true }
    }
}

// MARK: - AudioLevel

enum AudioLevel {
    /// RMS level below which a 30 ms frame counts as silence, until a noise floor has been measured.
    static let silenceThreshold: Float = 0.01

    static func rms(_ samples: [Float], from start: Int, length: Int = 480) -> Float {
        let end = min(start + length, samples.count)
        guard end > start else { return 0 }
        var sum: Float = 0
        for i in start..<end {
            sum += samples[i] * samples[i]
        }
        return (sum / Float(end - start)).squareRoot()
    }
}

// MARK: - WhisperFilter

enum WhisperFilter {
    /// The checks that drop a final Whisper line, each of which `--no-filter` can turn off.
    enum Check: String, ExpressibleByArgument, CaseIterable, Sendable {
        /// Stock phrases Whisper invents on silence (ご視聴ありがとうございました) and lines of fillers
        case hallucination
        /// Whisper is very unsure of the line (average token log-probability below -1.2)
        case confidence
        /// The line compresses too well: Whisper looping
        case compression
        /// A phrase repeated back to back for most of the line: Whisper looping
        case repetition
        /// The line is the --vocabulary list read back
        case vocabulary
        /// A line nearly the same as a recent one that isn't heard again without that line as the prompt
        case duplicate
        /// Every check above
        case all

        static let every = Set(allCases).subtracting([.all])

        /// The checks left on when `disabled` are turned off.
        static func enabled(disabling disabled: [Check]) -> Set<Check> {
            disabled.contains(.all) ? [] : every.subtracting(disabled)
        }
    }

    /// Phrases Whisper tends to invent on music or silence (learned from video subtitles). Matched as
    /// regular expressions to also catch misspellings like ご視力ありがとうございました, and only when
    /// the phrase is essentially the whole line, so real speech that contains these words is kept.
    static let knownHallucinations = [
        "ご視.{0,2}ありがとうございま(した|す)",
        "ご清聴ありがとうございま(した|す)",
        "最後までご視.{0,2}(いただき)?ありがとうございま(した|す)",
        "チャンネル登録(を)?(よろしく)?お願いします",
        "字幕.{0,12}(作成|提供|制作)",
        "thank(s| you) (so much )?for watching",
    ]

    /// Fillers Whisper emits for breaths, grunts and sound effects.
    static let fillerCharacters = Set("んンーっッ〜")

    static func letters(_ text: String) -> String {
        text.filter { !$0.isPunctuation && !$0.isWhitespace && !$0.isSymbol }
    }

    static func isLikelyHallucination(_ segment: TranscriptionSegment) -> Bool {
        isLikelyHallucination(segment.text)
    }

    static func isLikelyHallucination(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = letters(text)
        if content.isEmpty { return true }
        if content.allSatisfy(fillerCharacters.contains) { return true }
        return knownHallucinations.contains { pattern in
            guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
                return false
            }
            return letters(String(text[range])).count * 5 >= content.count * 4
        }
    }

    /// Whisper thinks there's no speech, is very unsure of what it heard, is stuck in a loop, or is
    /// reciting the vocabulary prompt. Only applied to final text: tentative guesses on partial speech
    /// are often low-confidence, and hiding them would delay the captions.
    static func isUnreliable(_ segment: TranscriptionSegment, vocabulary: [String] = []) -> Bool {
        unreliability(of: segment, vocabulary: vocabulary) != nil
    }

    /// Why `isUnreliable` is true for `segment`, or nil.
    static func unreliability(of segment: TranscriptionSegment, vocabulary: [String] = [],
                              checks: Set<Check> = Check.every) -> String? {
        let content = letters(segment.text)
        // No `noSpeechProb` test: WhisperKit leaves it at 0, and would set it for the whole decode, not the segment.
        // -1.2 holds for Japanese too, despite its ~2.3× more tokens per character: on anime, lines at
        // -0.6 and above match Apple's transcription 97% of the time, lines below -1.2 are noise or
        // badly garbled speech, and almost none fall in between (BUG.md S4).
        if checks.contains(.confidence), segment.avgLogprob < -1.2 {
            return String(format: "low confidence (avgLogprob %.2f)", segment.avgLogprob)
        }
        if checks.contains(.compression), segment.compressionRatio > 2.4 {
            return String(format: "compression ratio %.2f", segment.compressionRatio)
        }
        if checks.contains(.repetition), hasRepeatedPhrase(content) { return "repeated phrase" }
        if checks.contains(.vocabulary), recitesVocabulary(content, vocabulary: vocabulary) { return "recites the vocabulary" }
        return nil
    }

    /// True when a phrase of 2–20 characters repeats back to back for at least 20 characters, making up
    /// at least half the line. Whisper loops like this on music and noise; ordinary reduplication
    /// (なるほどなるほどなるほど, はいはいはいはい) is much shorter.
    static func hasRepeatedPhrase(_ text: String) -> Bool {
        let characters = Array(text)
        guard characters.count >= 20 else { return false }
        for length in 2...20 {
            var start = 0
            while start + length * 2 <= characters.count {
                var repeats = 1
                while start + (repeats + 1) * length <= characters.count,
                      characters[(start + repeats * length)..<(start + (repeats + 1) * length)]
                      == characters[start..<(start + length)] {
                    repeats += 1
                }
                let span = repeats * length
                if repeats >= 3, span >= 20, span * 2 >= characters.count {
                    return true
                }
                start += 1
            }
        }
        return false
    }

    /// True when the line is the vocabulary list read back: at least four different terms, in the
    /// order of the list, with almost nothing else. Whisper does this when it echoes its prompt;
    /// real dialogue that mentions several terms has particles and other words between them.
    static func recitesVocabulary(_ text: String, vocabulary: [String]) -> Bool {
        let terms = vocabulary.enumerated()
            .map { (index: $0.offset, term: letters($0.element)) }
            .filter { !$0.term.isEmpty }
            .sorted { $0.term.count > $1.term.count }
        guard !terms.isEmpty else { return false }

        // Match the longest term at each position, so 黄金聖闘士 isn't also counted as 聖闘士
        var matches: [Int] = []
        var unmatched = 0
        var rest = Substring(text)
        while !rest.isEmpty {
            if let match = terms.first(where: { rest.hasPrefix($0.term) }) {
                matches.append(match.index)
                rest = rest.dropFirst(match.term.count)
            } else {
                unmatched += 1
                rest = rest.dropFirst()
            }
        }
        guard Set(matches).count >= 4, unmatched * 10 <= text.count else { return false }
        let inOrder = zip(matches, matches.dropFirst()).filter { $0 < $1 }.count
        return inOrder * 5 >= (matches.count - 1) * 4
    }

    /// True when two lines are the same speech transcribed twice: nearly the same length and nearly
    /// all of their character pairs in common. Lines that merely share a phrase (十二宮の聖闘士たち,
    /// 十二宮の黄金聖闘士たち) are different lines.
    static func isNearDuplicate(_ a: String, _ b: String) -> Bool {
        let x = Array(letters(a))
        let y = Array(letters(b))
        let (shorter, longer) = (min(x.count, y.count), max(x.count, y.count))
        guard shorter > 6 else { return x == y }
        guard shorter * 5 >= longer * 4 else { return false }

        func bigrams(_ characters: [Character]) -> Set<String> {
            Set((0..<(characters.count - 1)).map { String(characters[$0...($0 + 1)]) })
        }
        let (bx, by) = (bigrams(x), bigrams(y))
        return Double(bx.intersection(by).count) / Double(bx.union(by).count) >= 0.8
    }
}

// MARK: - WhisperModelStore

enum WhisperModelStore {
    static let defaultRepo = "argmaxinc/whisperkit-coreml"

    /// Short names for models outside the default repository, as (repository, variant).
    static let shortcuts: [String: (repo: String, variant: String)] = [
        // Whisper large-v3 distilled and retrained on Japanese TV speech (ReazonSpeech) by Kotoba
        // Technologies; community Core ML conversion
        "kotoba-whisper-v2.2": ("yslinear/kotoba-whisper-v2.2-coreml", "kotoba-tech_kotoba-whisper-v2.2"),
    ]

    /// Models are kept in ~/Library/Application Support/yap/whisper.
    static var downloadBase: URL {
        URL.applicationSupportDirectory.appending(path: "yap/whisper", directoryHint: .isDirectory)
    }

    static func localFolder(variant: String, repo: String) -> URL {
        downloadBase.appending(path: "models/\(repo)/\(variant)", directoryHint: .isDirectory)
    }

    /// The model the last capture used. `yap web` restarts captioning whenever its settings change,
    /// and most changes don't need a different model, so the next capture can use it again.
    @MainActor private static var current: (key: String, whisper: WhisperKit)?

    /// The model `model` and `repo` name, as "variant (repository, n-layer decoder)". Variant names don't
    /// say which models are turbo: openai_whisper-large-v3_turbo is the full 32-layer decoder, while the
    /// default openai_whisper-large-v3-v20240930 is turbo, with 4.
    static func describe(model: String, repo: String?) -> String {
        let shortcut = shortcuts[model]
        let variant = shortcut?.variant ?? model
        let repo = repo ?? shortcut?.repo ?? defaultRepo
        var details = [repo]
        if let data = try? Data(contentsOf: localFolder(variant: variant, repo: repo).appending(path: "config.json")),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let layers = config["decoder_layers"] as? Int {
            details.append("\(layers)-layer decoder")
        }
        return "\(variant) (\(details.joined(separator: ", ")))"
    }

    /// `load(model:repo:)`, or the model already loaded if it's the same one.
    @MainActor static func loaded(model: String, repo: String?) async throws -> WhisperKit {
        let key = "\(repo ?? "")|\(model)"
        if let current, current.key == key { return current.whisper }
        // Let the old model go before loading another, rather than holding both in memory
        current = nil
        nonisolated(unsafe) let whisper = try await load(model: model, repo: repo)
        current = (key, whisper)
        return whisper
    }

    /// Downloads the model on first use (with a progress bar) and loads it. `model` is a variant
    /// name in `repo` (default: `defaultRepo`) or one of the `shortcuts`.
    static func load(model: String, repo: String?) async throws -> WhisperKit {
        let shortcut = shortcuts[model]
        let variant = shortcut?.variant ?? model
        let repo = repo ?? shortcut?.repo ?? defaultRepo
        var folder = localFolder(variant: variant, repo: repo)
        let isDownloaded = ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appending(path: $0).path)
        }
        let interactive = isatty(STDERR_FILENO) != 0

        if !isDownloaded {
            struct StderrPipeline: StandardPipelining {
                func write(content: String) { FileHandle.standardError.write(Data(content.utf8)) }
            }
            struct DevNull: StandardPipelining { func write(content _: String) {} }
            let noora = Noora(standardPipelines: .init(output: interactive ? StderrPipeline() : DevNull()))
            nonisolated(unsafe) var downloaded: URL?
            try await noora.progressBarStep(
                message: "Downloading Whisper model \(variant)…"
            ) { @Sendable progressCallback in
                struct ReportProgress: @unchecked Sendable {
                    let callAsFunction: (Double) -> Void
                }
                let reportProgress = ReportProgress(callAsFunction: progressCallback)
                do {
                    downloaded = try await WhisperKit.download(
                        variant: variant,
                        downloadBase: downloadBase,
                        from: repo
                    ) { progress in
                        reportProgress.callAsFunction(progress.fractionCompleted)
                    }
                } catch WhisperError.modelsUnavailable(let message) where message.hasPrefix("No models found") {
                    // WhisperKit's message is the file pattern it searched for; list what there is instead
                    let available = repo == defaultRepo
                        ? ((try? await WhisperKit.fetchAvailableModels(from: repo)) ?? []).sorted()
                        : []
                    throw ListenError.unknownWhisperModel(model, repo: repo, available: available)
                }
            }
            if let downloaded { folder = downloaded }
        }

        if interactive {
            FileHandle.standardError.write(Data("Loading Whisper model (the first run can take a few minutes)…\n".utf8))
        }
        let config = WhisperKitConfig(
            model: variant,
            downloadBase: downloadBase,
            modelRepo: repo,
            modelFolder: folder.path,
            tokenizerFolder: downloadBase,
            // The GPU runs the audio encoder faster than the Neural Engine on M-series Macs (~0.4 s vs ~1 s per decode)
            // The text decoder is as fast on the Neural Engine as on the GPU (measured), so it stays there
            computeOptions: ModelComputeOptions(audioEncoderCompute: .cpuAndGPU),
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: true,
            download: false
        )
        return try await WhisperKit(config)
    }
}
