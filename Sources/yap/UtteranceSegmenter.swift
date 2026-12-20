// MARK: - UtteranceSegmenter

/// Decides, pass by pass, what `--engine whisper` does with the pending audio: wait for more, drop
/// silence, transcribe an utterance at its pause, transcribe it speculatively before the pause is
/// confirmed, or split long speech without a pause.
///
/// It holds no audio and runs no model: given where the pending audio starts and ends and what the
/// voice detector says about it, it returns the next step and updates only its own positions. So the
/// timing rules can be tested with scripted speech decisions instead of recordings and a real clock.
/// Positions are absolute sample indices from the start of capture, as in `SpeechActivity`.
struct UtteranceSegmenter {
    /// Why an utterance was finalized.
    enum Reason: String, Equatable {
        /// It ended at a confirmed pause.
        case pause
        /// It grew long without a pause and was cut at its quietest moment.
        case split
        /// The audio ended.
        case end
    }

    enum Step: Equatable {
        /// Too little new audio since the last pass; check again shortly.
        case wait
        /// No speech in the pending audio. Drop it up to `dropUpTo` (a short tail is kept in case
        /// speech is starting) and let the current line end once the speaker has been quiet long enough.
        case silence(dropUpTo: Int, commitUpTo: Double, endsLine: Bool)
        /// Leading silence before speech: drop it so timestamps and decoding start near the speech.
        case trimLeading(dropUpTo: Int)
        /// An utterance is complete, for `reason`. Transcribe the first
        /// `length` pending samples into final lines, unless `reusesSpeculation` says the speculative
        /// decode made earlier is of exactly this audio. Then drop audio up to `dropUpTo` and commit.
        case finalize(
            length: Int,
            speechEnd: Int,
            reusesSpeculation: Bool,
            discardsSpeculation: Bool,
            dropUpTo: Int,
            commitUpTo: Double,
            endsLine: Bool,
            reason: Reason
        )
        /// Speech has gone quiet but the pause isn't confirmed yet: transcribe the first `length`
        /// pending samples now, and keep the result in case `finalize` can reuse it.
        /// `discardsSpeculation` says an earlier speculative decode is being replaced unused.
        case speculate(length: Int, speechEnd: Int, discardsSpeculation: Bool)
        /// Speech is going on without a pause; nothing to finalize yet. `length` is all the pending audio,
        /// for showing a tentative transcription of it.
        case continuing(length: Int)
    }

    let sampleRate: Double
    /// How long speech must have been quiet before it's transcribed speculatively.
    let speculateAfter: Double
    /// Seconds of audio kept before where speech was detected to start. The detector can miss a soft
    /// start (the 「だ」 of 黙って), and Whisper guesses at a word it hears only the end of.
    let leadIn: Double

    /// End of the last speech that was finalized, to tell when the speaker has gone quiet.
    private(set) var lastSpeechEnd = 0
    /// Audio end at the last pass that wasn't a `wait`, or 0 to make the next pass run at once.
    private(set) var lastDecodedEnd = 0
    /// Speech end and length of the speculative decode in hand, if any.
    private(set) var speculation: (speechEnd: Int, length: Int)?

    init(sampleRate: Double, speculateAfter: Double = 0.2, leadIn: Double = 0.6) {
        self.sampleRate = sampleRate
        self.speculateAfter = speculateAfter
        self.leadIn = leadIn
    }

    private func samples(_ seconds: Double) -> Int { Int(sampleRate * seconds) }

    /// Audio kept after speech, so decoding doesn't stop exactly on its edge (before it: `leadIn`).
    var padding: Int { samples(0.2) }

    /// The next step for the pending audio `offset..<end`. `finished` is true once capture has ended.
    mutating func next(offset: Int, end: Int, finished: Bool, activity: SpeechActivity) -> Step {
        // Wait for some new audio between decodes
        if !finished, end - lastDecodedEnd < samples(0.3) {
            return .wait
        }
        lastDecodedEnd = end

        guard let speechStart = activity.firstSpeech(in: offset..<end).map({ $0 - offset }) else {
            // The current line ends once the speaker has been quiet for a while
            // The tail kept for the lead-in isn't committed: it may be decoded as the next utterance's start
            let dropUpTo = end - samples(max(0.3, leadIn))
            return .silence(
                dropUpTo: dropUpTo,
                commitUpTo: Double(dropUpTo) / sampleRate,
                endsLine: end - lastSpeechEnd >= samples(0.8)
            )
        }
        if speechStart > samples(leadIn) {
            lastDecodedEnd = 0
            return .trimLeading(dropUpTo: offset + speechStart - samples(leadIn))
        }

        // A pause ends the utterance before it, even if it fell between two decodes. A short utterance
        // needs a longer pause, so a sentence isn't cut into fragments too short to transcribe well;
        // a pause still growing at the end of the audio is checked again on the next pass.
        var searchFrom = offset
        while let pause = activity.firstPause(in: searchFrom..<end, minimumLength: samples(0.4)) {
            let utteranceLength = Double(pause.lowerBound - offset) / sampleRate
            let pauseLength = Double(pause.count) / sampleRate
            if finished || utteranceLength >= 3 || pauseLength >= 0.8 {
                let length = min(end - offset, pause.lowerBound - offset + padding)
                let reuses = speculation.map { $0.speechEnd == pause.lowerBound && $0.length == length } ?? false
                return finalize(
                    length: length, speechEnd: pause.lowerBound, reuses: reuses,
                    // The next utterance starts `leadIn` early, within the pause, even where this decode had that audio
                    dropUpTo: max(pause.lowerBound, pause.upperBound - samples(leadIn)), endsLine: pause.count >= samples(0.8), reason: .pause
                )
            }
            searchFrom = pause.upperBound
        }

        // The speaker may have stopped: transcribe now, while the pause is confirmed, and use the
        // result if it is. If speech resumes instead, the result is thrown away.
        if !finished, let silence = activity.trailingSilence(in: offset..<end),
           end - silence >= samples(speculateAfter), speculation?.speechEnd != silence {
            let length = min(end - offset, silence - offset + padding)
            let discards = speculation != nil
            speculation = (silence, length)
            // Check again soon: the pause may be confirmed by now
            lastDecodedEnd = end - samples(0.2)
            return .speculate(length: length, speechEnd: silence, discardsSpeculation: discards)
        }

        if !finished {
            lastDecodedEnd = end - samples(0.2)
            // Without a pause (e.g. over loud music), split long speech at its quietest moment,
            // well inside Whisper's 30 s window
            guard Double(end - offset) / sampleRate >= 10 else {
                return .continuing(length: end - offset)
            }
            let split = activity.quietestPoint(
                in: (offset + samples(4))..<min(end - samples(1), offset + samples(25))
            )
            return finalize(
                length: split - offset, speechEnd: split, reuses: false,
                dropUpTo: split, endsLine: false, reason: .split
            )
        }

        // The audio has ended: what's left is the last utterance
        return finalize(length: end - offset, speechEnd: end, reuses: false, dropUpTo: end, endsLine: true, reason: .end)
    }

    private mutating func finalize(length: Int, speechEnd: Int, reuses: Bool, dropUpTo: Int, endsLine: Bool, reason: Reason) -> Step {
        let discards = speculation != nil && !reuses
        // A speculative decode is of audio from the current offset, which this moves past
        speculation = nil
        lastSpeechEnd = speechEnd
        lastDecodedEnd = 0
        return .finalize(
            length: length, speechEnd: speechEnd, reusesSpeculation: reuses, discardsSpeculation: discards,
            dropUpTo: dropUpTo, commitUpTo: Double(dropUpTo) / sampleRate, endsLine: endsLine, reason: reason
        )
    }
}
