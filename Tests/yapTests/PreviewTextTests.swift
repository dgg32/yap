import CoreMedia
import Foundation
import Speech
import Testing
@testable import yap

/// `PreviewText` hides Apple's live words once Whisper's final line covers them (BUG.md J4, S7).
@Suite struct PreviewTextTests {
    /// Text with a time for each piece, as in Apple's final results; a negative start leaves a piece untimed.
    func timed(_ pieces: [(String, Double, Double)]) -> AttributedString {
        var result = AttributedString()
        for (text, start, end) in pieces {
            var piece = AttributedString(text)
            if start >= 0 {
                piece.audioTimeRange = CMTimeRange(
                    start: CMTime(seconds: start, preferredTimescale: 1000),
                    end: CMTime(seconds: end, preferredTimescale: 1000)
                )
            }
            result += piece
        }
        return result
    }

    /// A volatile result: one time range for the whole text.
    func volatile(_ text: String, _ start: Double, _ end: Double) -> AttributedString {
        timed([(text, start, end)])
    }

    @Test func volatileTextIsCutWhereWhisperEnds() {
        var preview = PreviewText()
        preview.update(volatile("あなたは冥王ハーデス。私に何の用です", 0, 4), isFinal: false)
        let result = preview.settle("あなたは冥王ハーデス", from: 0, to: 2)
        #expect(result.heard == "あなたは冥王ハーデス。")
        #expect(result.fallback == nil)
        #expect(preview.text(after: 2) == "私に何の用です")
    }

    /// J4: Whisper and Apple spell the same words differently, so counting Whisper's letters into
    /// Apple's text cuts too early (おうごんせ|いとうし). The time estimate doesn't depend on spelling.
    @Test func differentSpellingIsCutByTime() {
        var preview = PreviewText()
        preview.update(volatile("おうごんせいとうしだ。行くぞ", 0, 3), isFinal: false)
        _ = preview.settle("黄金聖闘士だ", from: 0, to: 2.1)
        #expect(preview.text(after: 2.1) == "行くぞ")
    }

    @Test func finalResultsAreCutByTheirWordTimes() {
        var preview = PreviewText()
        preview.update(timed([("今日は", 0, 0.5), ("いい", 0.5, 0.8), ("天気", 0.8, 1.2), ("ですね", 1.2, 1.6), ("。", -1, -1)]), isFinal: true)
        let result = preview.settle("今日はいい", from: 0, to: 0.8)
        #expect(result.heard == "今日はいい")
        #expect(result.fallback == nil)
        #expect(preview.text(after: 0.8) == "天気ですね。")

        // Once a Whisper line covers the rest, the final result is gone
        _ = preview.settle("天気ですね", from: 0.8, to: 1.6)
        #expect(preview.finals.isEmpty)
        #expect(preview.text(after: 1.6) == "")
    }

    /// Whisper lost most of what Apple heard (a loop that was filtered out, say): Apple's text stands in.
    @Test func missingWhisperTextFallsBackToApple() {
        var preview = PreviewText()
        preview.update(volatile("はいそうです分かりました", 0, 2), isFinal: false)
        let result = preview.settle("はい", from: 0, to: 2.5)
        #expect(result.fallback == "はいそうです分かりました")
        #expect(preview.volatileConsumed == 12)
    }

    @Test func shortWhisperLineInTheWrongScriptFallsBackToApple() {
        var preview = PreviewText()
        preview.update(volatile("未来永劫", 0, 1), isFinal: false)
        #expect(preview.settle("Mira, Diego", from: 0, to: 1.5).fallback == "未来永劫")
    }

    @Test(arguments: ["ん", "っ。", "はい"])
    func fillerOrShortReplyIsNotAFallback(_ apple: String) {
        var preview = PreviewText()
        preview.update(volatile(apple, 0, 0.5), isFinal: false)
        #expect(preview.settle("", from: 0, to: 1).fallback == (apple == "はい" ? "はい" : nil))
    }

    @Test func revisedShorterVolatileTextIsHandled() {
        var preview = PreviewText()
        preview.update(volatile("そうですね。分かりました", 0, 2), isFinal: false)
        _ = preview.settle("そうですね", from: 0, to: 1.9)
        // Apple revises the same result to something shorter than what was already hidden
        preview.update(volatile("そうですね", 0, 1), isFinal: false)
        #expect(preview.text(after: 1.9) == "")
        _ = preview.settle("", from: 1.9, to: 2.2)
        #expect(preview.volatileConsumed <= 5)
    }

    @Test func volatileResultWithANewStartStartsFresh() {
        var preview = PreviewText()
        preview.update(volatile("そうですね。", 0, 1), isFinal: false)
        _ = preview.settle("そうですね", from: 0, to: 1.2)
        preview.update(volatile("行くぞ", 3, 4), isFinal: false)
        #expect(preview.volatileConsumed == 0)
        #expect(preview.text(after: 1.2) == "行くぞ")
    }
}
