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
        let source = try await makeAudioSource(input: input, speed: inputSpeed, format: targetFormat) { buffer in
            audio.append(buffer)
            previewInput.feed(buffer)
        }
        let shutdown = once {
            await source.stop()
            audio.finish()
        }
        try await source.start(onEnd: shutdown)
        control.started(shutdown)
        let timing = DebugTiming.isEnabled ? DebugTiming(sampleRate: sampleRate, speed: input == nil ? 1 : inputSpeed) : nil

        let output = CaptionAssembler(layout: outputFormat == .txt ? .lines : .cues(maxLength: maxLength), sink: sink)
        let live = outputFormat == .txt && sink.wantsLiveText
        // Set up the translator while the Whisper model loads, rather than before it: done first, it
        // delayed the first line by 1–3 s. The LLM's test request doesn't hold anything up at all.
        var translatorSetup: Task<CaptionTranslator?, Never>?
        if translate != nil || correct {
            let (locale, translate, translator, correct, reading) = (locale, translate, translator, correct, reading)
            translatorSetup = Task {
                do {
                    return try await CaptionTranslator.make(
                        from: locale, to: translate, backend: translator, corrects: correct, readings: reading, vocabulary: terms,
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
                // Catch it up on the audio captured so far, then feed it live, keeping both timelines aligned
                source.queue.sync {
                    previewInput.attach(started, replaying: audio.snapshot().samples, format: targetFormat)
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
        var vocabularyTokens: [Int] = []
        var keptTerms = 0
        for count in stride(from: vocabulary.count, through: 1, by: -1) {
            let candidate = tokens(vocabulary.prefix(count).joined(separator: "、"), limit: .max)
            if candidate.count <= 160 {
                vocabularyTokens = candidate
                keptTerms = count
                break
            }
        }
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

        func transcribe(_ samples: [Float], withPreviousLine: Bool = true) async throws -> [TranscriptionSegment] {
            decodeNotes = []
            // Only the end of the previous line matters as context, and each prompt token costs decode time
            let prompt = vocabularyTokens + (withPreviousLine ? tokens(previousLine, limit: 16) : [])
            options.promptTokens = prompt.isEmpty ? nil : prompt
            timing?.decodeBegan()
            let results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
            timing?.decodeEnded(temperatures: results.flatMap(\.segments).map(\.temperature))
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
                let again = from < to ? try await transcribe(Array(audio[from..<to]), withPreviousLine: false) : []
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

        // Transcribe each utterance once, unless Whisper's own tentative text is the only live feedback
        let oncePerUtterance = preview != nil || !live
        var analyzedUpTo = 0
        /// End of the last speech that was finalized, to tell when the speaker has gone quiet.
        var lastSpeechEnd = 0
        var lastDecodedEnd = 0
        let padding = Int(sampleRate * 0.2)
        var previewFlushed = false
        /// A transcription of the utterance ending at `speechEnd`, made before its pause was confirmed.
        var speculative: (speechEnd: Int, length: Int, segments: [TranscriptionSegment], notes: [String])?

        while true {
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

            // Wait for some new audio between decodes
            if !finished, end - lastDecodedEnd < Int(sampleRate * 0.3) {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            lastDecodedEnd = end

            guard let speechStart = activity.firstSpeech(in: offset..<end).map({ $0 - offset }) else {
                // Nothing worth transcribing; keep a short tail in case speech is starting
                audio.drop(upTo: end - Int(sampleRate * 0.3))
                // The current line ends once the speaker has been quiet for a while
                await output.commit(upTo: Double(end) / sampleRate - 0.3, endsLine: end - lastSpeechEnd >= Int(sampleRate * 0.8))
                if finished { break }
                continue
            }
            if speechStart > padding {
                // Trim leading silence so timestamps and decoding start near the speech
                audio.drop(upTo: offset + speechStart - padding)
                lastDecodedEnd = 0
                continue
            }

            // A pause ends the utterance before it, even if it fell between two decodes. A short utterance
            // needs a longer pause, so a sentence isn't cut into fragments too short to transcribe well;
            // a pause still growing at the end of the audio is checked again on the next pass.
            var searchFrom = offset
            var acceptedPause: Range<Int>?
            while let pause = activity.firstPause(in: searchFrom..<end, minimumLength: Int(sampleRate * 0.4)) {
                let utteranceLength = Double(pause.lowerBound - offset) / sampleRate
                let pauseLength = Double(pause.count) / sampleRate
                if finished || utteranceLength >= 3 || pauseLength >= 0.8 {
                    acceptedPause = pause
                    break
                }
                searchFrom = pause.upperBound
            }
            if let pause = acceptedPause.map({ ($0.lowerBound - offset)..<($0.upperBound - offset) }) {
                let utterance = Array(samples[..<min(samples.count, pause.lowerBound + padding)])
                let segments: [TranscriptionSegment]
                if let speculative, speculative.speechEnd == offset + pause.lowerBound, speculative.length == utterance.count {
                    segments = speculative.segments
                    DebugFilters.report(speculative.notes)
                    timing?.speculationUsed()
                } else {
                    if speculative != nil { timing?.speculationWasted() }
                    segments = try await transcribe(utterance)
                    DebugFilters.report(decodeNotes)
                }
                speculative = nil
                for segment in segments {
                    try await emitFinal(segment, offset: offset, audio: utterance)
                }
                audio.drop(upTo: offset + pause.upperBound - padding)
                lastSpeechEnd = offset + pause.lowerBound
                await output.commit(
                    upTo: Double(offset + pause.upperBound - padding) / sampleRate,
                    endsLine: pause.count >= Int(sampleRate * 0.8)
                )
                timing?.lineWritten(speechEnd: offset + pause.lowerBound, audioLength: utterance.count, reason: "pause")
                lastDecodedEnd = 0
                continue
            }

            // The speaker may have stopped: transcribe now, while the pause is confirmed, and use the
            // result if it is. If speech resumes instead, the result is thrown away.
            if !finished, let silence = activity.trailingSilence(in: offset..<end),
               end - silence >= Int(sampleRate * 0.2), speculative?.speechEnd != silence {
                if speculative != nil { timing?.speculationWasted() }
                let utterance = Array(samples[..<min(samples.count, silence - offset + padding)])
                let segments = try await transcribe(utterance)
                speculative = (silence, utterance.count, segments, decodeNotes)
                // Check again soon: the pause may be confirmed by now
                lastDecodedEnd = end - Int(sampleRate * 0.2)
                continue
            }

            let duration = Double(samples.count) / sampleRate
            if oncePerUtterance, !finished {
                // Without a pause (e.g. over loud music), split long speech at its quietest moment,
                // well inside Whisper's 30 s window
                lastDecodedEnd = end - Int(sampleRate * 0.2)
                guard duration >= 10 else { continue }
                let split = activity.quietestPoint(
                    in: (offset + Int(sampleRate * 4))..<min(end - Int(sampleRate * 1), offset + Int(sampleRate * 25))
                ) - offset
                let chunk = Array(samples[..<split])
                let segments = try await transcribe(chunk)
                DebugFilters.report(decodeNotes)
                for segment in segments {
                    try await emitFinal(segment, offset: offset, audio: chunk)
                }
                audio.drop(upTo: offset + split)
                lastSpeechEnd = offset + split
                await output.commit(upTo: Double(offset + split) / sampleRate, endsLine: false)
                timing?.lineWritten(speechEnd: offset + split, audioLength: split, reason: "split")
                lastDecodedEnd = 0
                continue
            }

            let segments = try await transcribe(samples)
            // Without a pause, settle everything only at the end or before Whisper's 30 s window fills up;
            // otherwise earlier segments are settled once Whisper starts a new one.
            let settled = finished || duration >= 25
            let finalCount = settled ? segments.count : max(0, segments.count - 1)
            // Until settled, this decode is re-done on the next pass
            if settled { DebugFilters.report(decodeNotes) }

            for segment in segments.prefix(finalCount) {
                try await emitFinal(segment, offset: offset, audio: samples)
            }

            if settled {
                audio.drop(upTo: end)
                output.whisperTentative = ""
                lastSpeechEnd = end
                await output.commit(upTo: Double(end) / sampleRate, endsLine: finished)
            } else {
                output.whisperTentative = segments.dropFirst(finalCount)
                    .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .joined()
                if finalCount > 0 {
                    let committedEnd = min(offset + Int(Double(segments[finalCount - 1].end) * sampleRate), end)
                    audio.drop(upTo: committedEnd)
                    lastSpeechEnd = committedEnd
                    await output.commit(upTo: Double(committedEnd) / sampleRate, endsLine: false)
                } else {
                    output.render()
                }
            }

            if finished { break }
        }

        preview?.stop()
        await output.finish()
        timing?.summary()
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
    private var finals: [AttributedString] = []
    private var volatile = AttributedString()
    /// Characters at the start of `volatile` that final Whisper text already replaced.
    private var volatileConsumed = 0
    private var volatileStart = 0.0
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

    private func update(_ text: AttributedString, isFinal: Bool) {
        DebugSettle.apple(text, isFinal: isFinal)
        lock.withLock {
            if isFinal {
                finals.append(text)
                volatile = AttributedString()
                volatileConsumed = 0
            } else {
                // A volatile result with a new start time follows a final result and starts fresh
                let start = text.runs.compactMap(\.audioTimeRange).first?.start.seconds ?? 0
                if start != volatileStart { volatileConsumed = 0 }
                volatileStart = start
                volatile = text
            }
        }
    }

    /// Recognized text for audio after `time` seconds.
    func text(after time: Double) -> String {
        // Typed out: Swift 6.3 can't infer the tuple and crashes ("failed to produce diagnostic")
        let (finals, volatile, consumed): ([AttributedString], AttributedString, Int) = lock.withLock {
            (finals, volatile, volatileConsumed)
        }
        let text = finals.map { Self.words(in: $0, after: time) }.joined()
            + String(volatile.characters).dropFirst(consumed)
        return String(text.drop { Self.isPunctuation($0) })
    }

    /// Hides the preview words for audio between `start` and `end`, which Whisper turned into `whisperText`.
    /// Returns the preview's text for that audio (`heard`), and the same text as `fallback` when
    /// Whisper's text is missing most of it.
    ///
    /// Final Apple results have per-character times, so they're cut by time. Volatile results carry a
    /// single time range for the whole text, so the cut is estimated from where `end` falls in that
    /// range, then moved to where Whisper's last letters appear in Apple's text, and to punctuation.
    func settle(_ whisperText: String, from start: Double, to end: Double) -> (heard: String, fallback: String?) {
        lock.withLock {
            let consumedBefore = volatileConsumed
            let result = settleLocked(whisperText, from: start, to: end)
            if DebugSettle.isEnabled {
                DebugSettle.settle([
                    "whisper": whisperText, "start": start, "end": end, "volatile": String(volatile.characters),
                    "consumedBefore": consumedBefore, "consumedAfter": volatileConsumed,
                    "heard": result.heard, "fallback": result.fallback ?? NSNull(),
                ])
            }
            return result
        }
    }

    /// `settle`, with the lock held.
    private func settleLocked(_ whisperText: String, from start: Double, to end: Double) -> (heard: String, fallback: String?) {
        do {
            func letters(_ text: String) -> Int { text.filter { !Self.isPunctuation($0) }.count }

            // Apple's final results for this audio
            let finalsText = finals.map {
                String(Self.words(in: $0, after: start).dropLast(Self.words(in: $0, after: end).count))
            }.joined()
            finals.removeAll { Self.words(in: $0, after: end).isEmpty }

            // Apple's volatile text for this audio, by time estimate
            let characters = Array(volatile.characters)
            // Apple can revise a volatile result to be shorter than what was already consumed
            volatileConsumed = min(volatileConsumed, characters.count)
            let ranges = volatile.runs.compactMap(\.audioTimeRange)
            var estimatedCut = volatileConsumed
            if let rangeStart = ranges.first?.start.seconds, let rangeEnd = ranges.last?.end.seconds,
               rangeStart < end {
                estimatedCut = rangeEnd <= end
                    ? characters.count
                    : max(volatileConsumed, Self.cutIndex(in: characters, at: (end - rangeStart) / (rangeEnd - rangeStart)))
            }
            let previewText = finalsText + String(characters[volatileConsumed..<estimatedCut])
            let heard = previewText.trimmingCharacters(in: .whitespacesAndNewlines)

            // Even two characters (はい, そう) are a complete reply, but filler alone (ん, っ) is not
            let previewLetters = letters(previewText)
            let previewContent = previewText.filter { !Self.isPunctuation($0) }
            // A short Whisper line in the wrong script ("Mira, Diego" for 未来永劫) while Apple heard Japanese
            // is a mishearing. Longer non-Japanese lines are kept: in a meeting someone may really speak English.
            // Apple must have heard more than a short reply, or an English "OK" would become Apple's 「はい」.
            let wrongScript = Self.hasJapanese(previewText) && !Self.hasJapanese(whisperText)
                && letters(whisperText) <= 12 && previewLetters >= 4
            if previewLetters >= 2, !previewContent.allSatisfy(WhisperFilter.fillerCharacters.contains),
               letters(whisperText) * 2 < previewLetters || wrongScript {
                volatileConsumed = estimatedCut
                return (heard, heard)
            }

            if estimatedCut == characters.count || estimatedCut == volatileConsumed {
                volatileConsumed = estimatedCut
            } else {
                // Start from the time estimate. Counting Whisper's letters into Apple's text drifts when
                // the two spell the same words differently (黄金聖闘士, おうごんせいとうし); measured on four
                // drama clips (scripts/settle_replay.py), the time estimate misses by 1.06 letters on
                // average against 2.06 for counting.
                var index = estimatedCut
                // Better: where Whisper's last few letters also appear in Apple's text nearby (0.82)
                let tail = Array(whisperText.filter { !Self.isPunctuation($0) }.suffix(3))
                let lowest = max(volatileConsumed + tail.count, index - 8)
                let highest = min(characters.count, index + 8)
                let candidates = lowest <= highest ? Array(lowest...highest) : []
                if tail.count == 3,
                   let match = candidates
                    .filter({ Array(characters[($0 - tail.count)..<$0]) == tail })
                    .min(by: { abs($0 - index) < abs($1 - index) }) {
                    index = match
                }
                // Then to punctuation close by, where Apple marks the pause that ended Whisper's sentence
                let nearby = max(volatileConsumed, index - 3)..<min(characters.count, index + 3)
                if let punctuation = nearby
                    .filter({ Self.isPunctuation(characters[$0]) && !characters[$0].isWhitespace })
                    .min(by: { abs($0 + 1 - index) < abs($1 + 1 - index) }) {
                    index = punctuation + 1
                }
                while index < characters.count, Self.isPunctuation(characters[index]) {
                    index += 1
                }
                volatileConsumed = index
            }
            return (heard, nil)
        }
    }

    /// Index after which `fraction` of `characters` lies, moved to nearby punctuation where pauses usually fall.
    private static func cutIndex(in characters: [Character], at fraction: Double) -> Int {
        let estimate = Int((Double(characters.count) * fraction).rounded())
        let window = max(0, estimate - 8)..<min(characters.count, estimate + 8)
        let snapped = window
            .filter { isPunctuation(characters[$0]) && !characters[$0].isWhitespace }
            .map { $0 + 1 }
            .min { abs($0 - estimate) < abs($1 - estimate) }
        return min(snapped ?? estimate, characters.count)
    }

    /// True when `text` contains Japanese: CJK punctuation, kana (including half-width) or kanji.
    static func hasJapanese(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            switch $0.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x3FFFD:
                true
            default:
                false
            }
        }
    }

    private static func isPunctuation(_ character: Character) -> Bool {
        character.isPunctuation || character.isWhitespace || character.isSymbol
    }

    private static func words(in text: AttributedString, after time: Double) -> String {
        var result = ""
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let range = run.audioTimeRange {
                // Keep words that are mostly after the cut
                if (range.start.seconds + range.end.seconds) / 2 > time { result += piece }
            } else if !result.isEmpty {
                // Untimed text (like punctuation) follows the word before it
                result += piece
            }
        }
        return result
    }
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
                downloaded = try await WhisperKit.download(
                    variant: variant,
                    downloadBase: downloadBase,
                    from: repo
                ) { progress in
                    reportProgress.callAsFunction(progress.fractionCompleted)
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
