import Testing
import WhisperKit
@testable import yap

@Suite struct WhisperFilterTests {
    let vocabulary = ["アテナ", "ハーデス", "聖闘士", "黄金聖闘士", "ゴールドセイント", "冥闘士", "聖域", "城戸沙織", "十二宮"]

    @Test(arguments: ["なるほどなるほどなるほど", "はいはいはいはい", "そうそうそうそう", "うんうんうんうん", "ハーデス様、ハーデス様"])
    func ordinaryReduplicationIsNotALoop(_ line: String) {
        #expect(!WhisperFilter.hasRepeatedPhrase(WhisperFilter.letters(line)))
    }

    @Test func whisperLoopIsDetected() {
        let loop = "アテナ、ハーデス、ローリコン、サイト、ハーデス、ローリコン、サイト、ハーデス、ローリコン、サイト、ハーデス、ローリコン、サイト"
        #expect(WhisperFilter.hasRepeatedPhrase(WhisperFilter.letters(loop)))
    }

    @Test(arguments: ["黄金聖闘士聖闘士聖域", "アテナハーデス冥闘士", "十二宮にアテナハーデス", "アテナとハーデスと聖闘士と十二宮"])
    func vocabularyHeavyDialogueIsKept(_ line: String) {
        #expect(!WhisperFilter.recitesVocabulary(WhisperFilter.letters(line), vocabulary: vocabulary))
    }

    @Test func recitedVocabularyIsDetected() {
        let echo = "アテナ、ハーデス、聖闘士、黄金聖闘士、冥闘士、聖域"
        #expect(WhisperFilter.recitesVocabulary(WhisperFilter.letters(echo), vocabulary: vocabulary))
    }

    @Test(arguments: ["ご視聴ありがとうございました", "ご視力ありがとうございました", "チャンネル登録よろしくお願いします", "Thank you for watching!"])
    func stockPhrasesAreHallucinations(_ line: String) {
        #expect(WhisperFilter.isLikelyHallucination(line))
    }

    @Test(arguments: ["字幕を消してください", "最後までご視聴ください", "チャンネル登録者が百万人を超えたんだって", "はい", "そう"])
    func speechContainingStockWordsIsKept(_ line: String) {
        #expect(!WhisperFilter.isLikelyHallucination(line))
    }

    @Test(arguments: ["ん", "んー", "っ。", "…"])
    func fillersAreHallucinations(_ line: String) {
        #expect(WhisperFilter.isLikelyHallucination(line))
    }

    @Test func sameSentenceTwiceIsDuplicate() {
        #expect(WhisperFilter.isNearDuplicate(
            "はい、俺たちは、俺たちは、何も知らず、いや、知ろうともせずに…",
            "はい、俺たちは、何も知らず、いや、知ろうともせずに…"
        ))
        #expect(WhisperFilter.isNearDuplicate("アーッ!", "アーッ!"))
    }

    @Test func similarButDifferentLinesAreNotDuplicates() {
        #expect(!WhisperFilter.isNearDuplicate("十二宮の聖闘士たち", "十二宮の黄金聖闘士たち"))
        #expect(!WhisperFilter.isNearDuplicate("教えてくれ、シオン!俺達は何をすればいいんだ!?", "アテナさえも死んだ今、俺たちは…一体何を…"))
        #expect(!WhisperFilter.isNearDuplicate("はい", "いいえ"))
    }

    @Test func detectsJapaneseScript() {
        #expect(ApplePreview.hasJapanese("未来永劫"))
        #expect(ApplePreview.hasJapanese("みらい"))
        #expect(ApplePreview.hasJapanese("ミライ"))
        #expect(!ApplePreview.hasJapanese("Mira, Diego"))
        #expect(ApplePreview.hasJapanese("、。"))
        #expect(ApplePreview.hasJapanese("ｱｲｳ"))
        #expect(ApplePreview.hasJapanese("𠮷"))
    }

    @Test func checksCanBeTurnedOff() {
        let unsure = TranscriptionSegment(text: "何かが聞こえた", avgLogprob: -1.5)
        #expect(WhisperFilter.unreliability(of: unsure) != nil)
        #expect(WhisperFilter.unreliability(of: unsure, checks: WhisperFilter.Check.enabled(disabling: [.confidence])) == nil)
        #expect(WhisperFilter.unreliability(of: unsure, checks: WhisperFilter.Check.enabled(disabling: [.compression])) != nil)

        let echo = TranscriptionSegment(text: "アテナ、ハーデス、聖闘士、黄金聖闘士、冥闘士、聖域")
        #expect(WhisperFilter.unreliability(of: echo, vocabulary: vocabulary) == "recites the vocabulary")
        #expect(WhisperFilter.unreliability(of: echo, vocabulary: vocabulary, checks: WhisperFilter.Check.enabled(disabling: [.all])) == nil)
    }

    @Test func noFilterOption() throws {
        let listen = try Listen.parse(["--engine", "whisper", "--no-filter", "confidence", "--no-filter", "duplicate"])
        #expect(WhisperFilter.Check.enabled(disabling: listen.noFilter) == [.hallucination, .compression, .repetition, .vocabulary])
        #expect(WhisperFilter.Check.enabled(disabling: []) == WhisperFilter.Check.every)
        #expect(!WhisperFilter.Check.every.contains(.all))
        #expect(throws: (any Error).self) { try Listen.parse(["--no-filter", "confidence"]) }
        #expect(throws: (any Error).self) { try Listen.parse(["--engine", "whisper", "--no-filter", "loudness"]) }
    }

    /// Options only Apple's engine has are refused with Whisper rather than quietly ignored.
    @Test(arguments: ["--censor", "--word-timestamps", "--no-fast"])
    func appleOnlyOptionsAreRejectedWithWhisper(option: String) throws {
        #expect(throws: (any Error).self) { try Listen.parse(["--engine", "whisper", option]) }
        _ = try Listen.parse([option])
    }
}

/// BUG.md S1: say which model was loaded, and list the real names when one is mistyped.
@Suite struct WhisperModelNamingTests {
    @Test func modelNotDownloadedIsDescribedByNameAndRepository() {
        #expect(WhisperModelStore.describe(model: "no-such-model", repo: nil) == "no-such-model (argmaxinc/whisperkit-coreml)")
        #expect(WhisperModelStore.describe(model: "kotoba-whisper-v2.2", repo: "someone/elsewhere").hasSuffix("(someone/elsewhere)"))
    }

    @Test func unknownModelListsWhatThereIs() {
        let message = ListenError.unknownWhisperModel("large-v3", repo: "argmaxinc/whisperkit-coreml", available: ["openai_whisper-large-v3", "openai_whisper-small"])
            .localizedDescription
        #expect(message.contains("\"large-v3\""))
        #expect(message.contains("openai_whisper-large-v3, openai_whisper-small"))
        #expect(message.contains("kotoba-whisper-v2.2"))
    }
}
