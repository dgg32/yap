import Testing
@testable import yap

/// The Whisper loop's timing rules, run on scripted speech decisions with 10 samples a second, so each
/// character of a script is 0.1 s: "s" speech, "-" silence, "?" undecided.
@Suite struct UtteranceSegmenterTests {
    /// Speech decisions revealed as capture goes on, as the voice detector would make them.
    final class Timeline: SpeechActivity {
        let frameLength = 1
        private let frames: [Bool?]
        var heard = 0
        init(_ script: String) {
            frames = script.map { $0 == "s" ? true : $0 == "-" ? false : nil }
        }
        var length: Int { frames.count }
        var frameCount: Int { heard }
        func add(_: ArraySlice<Float>) {}
        func isSpeech(frame: Int) -> Bool? { frames[frame] }
        func level(frame: Int) -> Float { frames[frame] == true ? 1 : 0 }
    }

    /// Plays `script` through a segmenter one 0.1 s frame at a time, applying each step's drops the way
    /// the Whisper loop does, and returns the steps other than `wait` and `continuing`.
    func play(_ script: String, finishing: Bool = true) -> [UtteranceSegmenter.Step] {
        let activity = Timeline(script)
        var segmenter = UtteranceSegmenter(sampleRate: 10)
        var offset = 0
        var steps: [UtteranceSegmenter.Step] = []
        func pass(finished: Bool) -> Bool {
            let step = segmenter.next(offset: offset, end: activity.heard, finished: finished, activity: activity)
            switch step {
            case .wait, .continuing: return false
            case let .silence(dropUpTo, _, _): offset = max(offset, min(dropUpTo, activity.heard))
            case let .trimLeading(dropUpTo): offset = dropUpTo
            case let .finalize(_, _, _, _, dropUpTo, _, _, _): offset = dropUpTo
            case .speculate: break
            }
            steps.append(step)
            return true
        }
        for heard in 1...activity.length {
            activity.heard = heard
            // The loop runs again at once after anything but a wait
            while pass(finished: false) {
                if case .silence = steps.last { break }
            }
        }
        if finishing {
            var guardCount = 0
            while guardCount < 20 {
                guardCount += 1
                _ = pass(finished: true)
                if case let .finalize(_, _, _, _, _, _, _, reason) = steps.last, reason == .end { break }
                if case .silence = steps.last { break }
            }
        }
        return steps
    }

    func finals(_ steps: [UtteranceSegmenter.Step]) -> [(length: Int, reason: UtteranceSegmenter.Reason, reused: Bool)] {
        steps.compactMap {
            guard case let .finalize(length, _, reused, _, _, _, _, reason) = $0 else { return nil }
            return (length, reason, reused)
        }
    }

    @Test func waitsForNewAudioBetweenPasses() {
        let activity = Timeline("ssssss")
        var segmenter = UtteranceSegmenter(sampleRate: 10)
        activity.heard = 2
        #expect(segmenter.next(offset: 0, end: 2, finished: false, activity: activity) == .wait)
        activity.heard = 3
        #expect(segmenter.next(offset: 0, end: 3, finished: false, activity: activity) == .continuing(length: 3))
        // Speech going on is looked at again 0.1 s of new audio later, not before
        #expect(segmenter.next(offset: 0, end: 3, finished: false, activity: activity) == .wait)
        #expect(segmenter.next(offset: 0, end: 4, finished: false, activity: activity) == .continuing(length: 4))
    }

    /// 0.6 s is kept before detected speech: the detector can miss a soft start.
    @Test func trimsLeadingSilenceToTheLeadIn() {
        let activity = Timeline("----------sss")
        activity.heard = 13
        var segmenter = UtteranceSegmenter(sampleRate: 10)
        #expect(segmenter.next(offset: 0, end: 13, finished: false, activity: activity) == .trimLeading(dropUpTo: 4))
    }

    /// The next utterance starts 0.6 s before its speech was detected, though the audio just finalized
    /// overlaps it, but never before the pause (「いけません」, then 「黙って」 whose 「だ」 the detector missed).
    @Test func nextUtteranceStartsBeforeItsDetectedSpeech() {
        let speech = String(repeating: "s", count: 32)
        let steps = play(speech + "-----" + "ssssssssss--------", finishing: false)
        let drops: [Int] = steps.compactMap {
            guard case let .finalize(_, _, _, _, dropUpTo, _, _, _) = $0 else { return nil }
            return dropUpTo
        }
        // The pause is confirmed at 0.4 s, while still growing: the next utterance starts where it began
        // (with 0.2 s instead of 0.6 s, it started at 3.4 s, after a soft start)
        #expect(drops.first == 32)
    }

    @Test func silenceKeepsAShortTailAndEndsTheLineAfterAQuietSpell() {
        let activity = Timeline("----------")
        activity.heard = 10
        var segmenter = UtteranceSegmenter(sampleRate: 10)
        #expect(segmenter.next(offset: 0, end: 10, finished: false, activity: activity)
            == .silence(dropUpTo: 4, commitUpTo: 0.4, endsLine: true))
    }

    /// A short utterance isn't cut at a 0.5 s pause, so a sentence isn't split into fragments.
    @Test func shortUtteranceWaitsForALongPause() {
        let steps = play("sssssssssss-----ssssssssss--------", finishing: false)
        let finals = finals(steps)
        #expect(finals.count == 1)
        // Both pieces of speech, the 0.5 s gap between them and 0.2 s of padding
        #expect(finals.first?.length == 28)
    }

    /// After 3 s of speech, a 0.4 s pause is enough.
    @Test func longUtteranceEndsAtAShortPause() {
        let speech = String(repeating: "s", count: 32)
        let steps = play(speech + "-----" + "ssssssssss--------", finishing: false)
        let finals = finals(steps)
        #expect(finals.count == 2)
        #expect(finals.first?.length == 34)
        #expect(finals.first?.reason == .pause)
    }

    /// The decode made while the pause was still growing is the one used once it's confirmed.
    @Test func confirmedPauseReusesTheSpeculativeDecode() {
        let steps = play("ssssssssss----------", finishing: false)
        let speculations = steps.filter { if case .speculate = $0 { true } else { false } }
        #expect(speculations.count == 1)
        let finals = finals(steps)
        #expect(finals.count == 1)
        #expect(finals.first?.reused == true)
    }

    /// Speech resuming after a guessed pause throws that decode away; the next one is made fresh.
    @Test func resumedSpeechDiscardsTheSpeculativeDecode() {
        let steps = play("ssssssssss----sssssssssss----------", finishing: false)
        var discarded = 0
        for step in steps {
            if case let .speculate(_, _, discards) = step, discards { discarded += 1 }
        }
        #expect(discarded == 1)
        #expect(finals(steps).map(\.reused) == [true])
    }

    /// Speech without a pause is cut once it's 10 s long, after its first 4 s and before its last 1 s.
    @Test func longSpeechWithoutAPauseIsSplit() {
        let speech = String(repeating: "s", count: 120)
        let finals = finals(play(speech, finishing: false))
        #expect(finals.first?.reason == .split)
        #expect((40...90).contains(finals.first?.length ?? 0))
    }

    /// When the audio ends mid-utterance, what's left is finalized whatever its pause.
    @Test func endOfAudioFinalizesTheRest() {
        let steps = play("ssssssssss--")
        let finals = finals(steps)
        #expect(finals.count == 1)
        #expect(finals.last?.reason == .pause || finals.last?.reason == .end)
        #expect(finals.last?.length == 12)
    }

    @Test func positionsStayAbsoluteAfterDrops() {
        let activity = Timeline("ssssssssss----------sssssssssssss----------")
        var segmenter = UtteranceSegmenter(sampleRate: 10)
        activity.heard = activity.length
        var offset = 0
        var speechEnds: [Int] = []
        for _ in 0..<10 {
            let step = segmenter.next(offset: offset, end: activity.heard, finished: true, activity: activity)
            guard case let .finalize(_, speechEnd, _, _, dropUpTo, _, _, reason) = step else { break }
            speechEnds.append(speechEnd)
            offset = dropUpTo
            if reason == .end { break }
        }
        #expect(speechEnds == [10, 33])
    }
}
