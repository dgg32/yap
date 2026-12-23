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

    /// R15: in --replay Apple's text is all final. A fallback cut inside a final sentence waits for the
    /// rest, as it does when the text is volatile, instead of coming out as 「この」 then 「銀行」.
    @Test func fallbackCutInsideAFinalSentenceWaits() {
        var preview = PreviewText()
        preview.update(timed([("この", 0, 0.5), ("銀行", 0.6, 1.2), ("です", 1.2, 1.5), ("。", -1, 0)]), isFinal: true)
        #expect(preview.settle("", from: 0, to: 0.55, mayWait: true).waits)
        #expect(preview.settle("", from: 0, to: 1.6, mayWait: true).fallback == "この銀行です。")
    }

    /// R16: the same when the sentence is in two final results and the cut falls between them.
    @Test func fallbackCutBetweenFinalsOfOneSentenceWaits() {
        var preview = PreviewText()
        preview.update(timed([("みま", 10, 10.4)]), isFinal: true)
        preview.update(timed([("せん", 10.4, 10.8), ("。", -1, 0)]), isFinal: true)
        #expect(preview.settle("", from: 9.9, to: 10.4, mayWait: true).waits)
        #expect(preview.settle("", from: 9.9, to: 10.9, mayWait: true).fallback == "みません。")
    }

    @Test func fallbackBetweenSeparateUtterancesDoesNotWait() {
        // A pause between them, though Apple wrote no punctuation
        var preview = PreviewText()
        preview.update(timed([("人が多い", 10, 11)]), isFinal: true)
        preview.update(timed([("それ詳しく", 11.6, 12.4)]), isFinal: true)
        #expect(preview.settle("", from: 9.9, to: 11.3, mayWait: true).fallback == "人が多い")
        // Or punctuation, without a pause
        preview = PreviewText()
        preview.update(timed([("はい", 10, 10.4), ("。", -1, 0)]), isFinal: true)
        preview.update(timed([("それで", 10.4, 11)]), isFinal: true)
        #expect(preview.settle("", from: 9.9, to: 10.4, mayWait: true).fallback == "はい。")
    }

    /// R17, seen on VIVANT ep01: the audio of Whisper's line ran into the next utterance, whose first
    /// words were hidden with it.
    @Test func liveWordsAfterWhispersLineAreKept() {
        var preview = PreviewText()
        preview.update(timed([("そこに", 162, 162.6), ("ありますよね", 162.6, 163.2), ("。", -1, 0)]), isFinal: true)
        preview.update(volatile("すみません", 164.4, 165.29), isFinal: false)
        #expect(preview.settle("そこにありますよね?", from: 161, to: 164.87, mayWait: true).fallback == nil)
        #expect(preview.text(after: 164.87) == "すみません")
        #expect(preview.settle("", from: 164.87, to: 166.2, mayWait: true).fallback == "すみません")

        // Where Whisper's line does go on into the live words, they're cut as before
        preview = PreviewText()
        preview.update(timed([("そこにありますよね", 162, 163.2), ("。", -1, 0)]), isFinal: true)
        preview.update(volatile("すみません行きましょう", 163.4, 165.6), isFinal: false)
        _ = preview.settle("そこにありますよね。すみません", from: 161, to: 164.4)
        #expect(preview.text(after: 164.4) == "行きましょう")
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

/// L9: a fallback from Apple's live text ends where Apple marks a pause, never mid-word.
@Suite struct PreviewFallbackCutTests {
    func volatile(_ text: String, _ start: Double, _ end: Double) -> AttributedString {
        var result = AttributedString(text)
        result.audioTimeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000),
                                            end: CMTime(seconds: end, preferredTimescale: 1000))
        return result
    }

    /// Seen on anime: Whisper heard nothing for 2 s, and the time estimate cut Apple's sentence at
    /// 「いくら辰巳さ」, which became a line of its own before Whisper's whole sentence. With no pause
    /// to cut at, the fallback waits for the rest; it can't wait at the end of the audio, so it keeps
    /// everything rather than lose words.
    @Test func fallbackWithNoPauseToCutAtWaits() {
        var preview = PreviewText()
        preview.update(volatile("いくら辰巳さんが止めたって行くよ。僕はアテナのセイント", 0, 8), isFinal: false)
        #expect(preview.settle("", from: 0, to: 2, mayWait: true) == ("いくら辰巳さん", nil, true))
        #expect(preview.volatileConsumed == 0)
        #expect(preview.settle("", from: 0, to: 2).fallback == "いくら辰巳さん")
    }

    /// Seen on anime: Whisper heard only 「パンドラ様」 of a longer stretch. Apple's text stands in, decided
    /// on all Apple heard, once Apple reaches a pause: here it waits.
    @Test func fallbackIsDecidedOnAllAppleHeard() {
        var preview = PreviewText()
        preview.update(volatile("パンドラ様。がダマンティスパンドラ様天王星ワイバーの", 36, 42), isFinal: false)
        let settled = preview.settle("パンドラ様", from: 36, to: 41.5, mayWait: true)
        #expect(settled.waits)
        #expect(preview.volatileConsumed == 0)
    }

    /// Seen on anime: Whisper had nothing for 「アーデス様は心優しきお方」, then heard the rest of the
    /// sentence. After the wait, Apple's words go in front of Whisper's line.
    @Test func wordsWhisperMissedAtTheStartAreAddedAfterAWait() {
        var preview = PreviewText()
        preview.update(volatile("アーデス様は心優しきお方ご自分の戦士スペクターが", 89, 93.3), isFinal: false)
        #expect(preview.settle("", from: 89, to: 93.27, mayWait: true).waits)
        preview.update(volatile("アーデス様は心優しきお方ご自分の戦士スペクターが一人でも傷つくのをお好みになりません。", 89, 98.9), isFinal: false)
        let settled = preview.settle("ご自分の戦士、スペクターが、一人でも傷つくのをお好みになりません。", from: 89, to: 98.9, mayWait: true)
        #expect(settled.fallback == "アーデス様は心優しきお方ご自分の戦士、スペクターが、一人でも傷つくのをお好みになりません。")
        #expect(!settled.waits)
    }

    @Test func fallbackIsCutBackToAppleSPause() {
        var preview = PreviewText()
        preview.update(volatile("はい分かりました。それでは行きましょうか皆さん", 0, 6), isFinal: false)
        let result = preview.settle("", from: 0, to: 3.6)
        #expect(result.fallback == "はい分かりました。")
        #expect(preview.text(after: 3.6) == "それでは行きましょうか皆さん")
    }

    @Test func fallbackOfAllTheLiveTextIsKept() {
        var preview = PreviewText()
        preview.update(volatile("はいそうです分かりました", 0, 2), isFinal: false)
        #expect(preview.settle("", from: 0, to: 2.5).fallback == "はいそうです分かりました")
    }
}

/// L9: with no speech detected (under music), each pass would show Apple's next few words as a line of
/// their own. The fallback waits until Apple has heard the rest of the sentence.
@Suite struct PreviewFallbackWaitTests {
    func volatile(_ text: String, _ start: Double, _ end: Double) -> AttributedString {
        var result = AttributedString(text)
        result.audioTimeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000),
                                            end: CMTime(seconds: end, preferredTimescale: 1000))
        return result
    }

    @Test func fallbackWaitsWhileAppleIsStillHearingTheSentence() {
        var preview = PreviewText()
        preview.update(volatile("こは本", 146, 146.7), isFinal: false)
        #expect(preview.settle("", from: 146, to: 146.74, mayWait: true) == ("こは本", nil, true))
        #expect(preview.volatileConsumed == 0)
        preview.update(volatile("こは本当にサンクチュアリ", 146, 148), isFinal: false)
        #expect(preview.settle("", from: 146, to: 148.02, mayWait: true).waits)
        // Apple ends the sentence: the whole of it is one line
        preview.update(volatile("ここは本当にサンクチュアリなのか。", 146, 148.8), isFinal: false)
        let settled = preview.settle("", from: 146, to: 148.87, mayWait: true)
        #expect(settled.fallback == "ここは本当にサンクチュアリなのか。")
        #expect(!settled.waits)
    }

    @Test func fallbackDoesNotWaitOnceAppleHasGoneQuiet() {
        var preview = PreviewText()
        preview.update(volatile("まさかそんなバカな", 250, 252), isFinal: false)
        #expect(preview.settle("", from: 250, to: 254, mayWait: true).fallback == "まさかそんなバカな")
    }

    @Test func fallbackDoesNotWaitForever() {
        var preview = PreviewText()
        preview.update(volatile("ずっと続いている長い話なんだけど", 0, 9), isFinal: false)
        #expect(preview.settle("", from: 0, to: 9, mayWait: true).fallback == "ずっと続いている長い話なんだけど")
    }
}
