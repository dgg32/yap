import Foundation
import Testing
@testable import yap

@Suite struct LLMTranslatorTests {
    @Test func dotEnvParsesKeysQuotesExportAndComments() {
        let values = DotEnv.parse("""
        # comment
        OPENCODE_API_KEY=
        export OPENCODE_MODEL="glm-5.3-flash"
        OPENCODE_REASONING_EFFORT=low # keep it quick
        OPENCODE_BASE_URL='https://example.com/v1'
        not a setting
        """)
        #expect(values["OPENCODE_API_KEY"] == nil)
        #expect(values["OPENCODE_MODEL"] == "glm-5.3-flash")
        #expect(values["OPENCODE_REASONING_EFFORT"] == "low")
        #expect(values["OPENCODE_BASE_URL"] == "https://example.com/v1")
        #expect(values.count == 3)
    }

    @Test func dotEnvDropsCommentAfterQuotedValue() {
        let values = DotEnv.parse("""
        OPENCODE_API_KEY="oc_sk_abc" # my key
        OPENCODE_MODEL='glm-5.3-flash'   # fast
        OPENCODE_BASE_URL="https://example.com/#anchor"
        """)
        #expect(values["OPENCODE_API_KEY"] == "oc_sk_abc")
        #expect(values["OPENCODE_MODEL"] == "glm-5.3-flash")
        #expect(values["OPENCODE_BASE_URL"] == "https://example.com/#anchor")
    }

    @MainActor @Test func failedRequestStaysInContext() async throws {
        // Nothing listens on port 9, so the request fails at once
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        let llm = LLMTranslator(config: config, source: Locale(identifier: "ja-JP"), target: "zh-Hans", corrects: true)
        await #expect(throws: (any Error).self) { try await llm.process("構成は十分可能") }
        #expect(llm.history.map(\.source) == ["構成は十分可能"])
    }

    @Test func correctRequiresJapanese() throws {
        #expect(throws: (any Error).self) { try Listen.parse(["--engine", "whisper", "--correct", "-l", "en-US"]) }
        _ = try Listen.parse(["--engine", "whisper", "--correct", "-l", "ja-JP"])
    }

    @Test func otherHearingIsSentOnlyWhenItDiffers() {
        #expect(LLMTranslator.differs("拘置所や刑務所ではなく", from: "公地所や刑務所ではなく"))
        #expect(!LLMTranslator.differs("拘置所や、刑務所ではなく。", from: "拘置所や刑務所ではなく"))
        #expect(!LLMTranslator.differs("", from: "拘置所"))
    }

    @Test func environmentWinsOverDotEnv() {
        let values = DotEnv.load(environment: ["OPENCODE_MODEL": "other-model", "EMPTY": ""])
        #expect(values["OPENCODE_MODEL"] == "other-model")
        #expect(values["EMPTY"] == nil)
    }

    @Test func cleanStripsReasoningAndWholeReplyQuotes() {
        #expect(LLMTranslator.clean("<think>hmm</think>\n今天有点冷。") == "今天有点冷。")
        #expect(LLMTranslator.clean("“谢谢。”") == "谢谢。")
        #expect(LLMTranslator.clean("「你好」") == "你好")
        #expect(LLMTranslator.clean("  请。 \n") == "请。")
        // E9: a line that is quoted as a whole keeps its quotes when the model echoes them
        #expect(LLMTranslator.clean("「そうか」", keepingQuotesOf: "「そうか」") == "「そうか」")
        #expect(LLMTranslator.clean("「そうか」", keepingQuotesOf: "そうか") == "そうか")
        // Quotes that aren't around the whole reply stay
        #expect(LLMTranslator.clean("“好”他说，“走吧”") == "“好”他说，“走吧”")
    }

    @Test func soundAlikeCorrectionsAreKept() {
        #expect(LLMTranslator.soundsAlike("公地所や刑務所ではなく", "拘置所や刑務所ではなく"))
        #expect(LLMTranslator.soundsAlike("教育施設でなら構成は十分可能", "教育施設でなら更生は十分可能"))
        #expect(LLMTranslator.soundsAlike("彼を犯行に借り立てたのは", "彼を犯行に駆り立てたのは"))
        #expect(LLMTranslator.soundsAlike("だからこその公正主義ではありませんか", "だからこその更生主義ではありませんか"))
    }

    @Test func rewritesThatSoundDifferentAreRejected() {
        #expect(!LLMTranslator.soundsAlike("彼を犯行に借り立てたのは", "彼が罪を犯した理由は"))
        #expect(!LLMTranslator.soundsAlike("ありがとう", "どういたしまして"))
        // One sound off is still a different word
        #expect(!LLMTranslator.soundsAlike("だからこその公正主義ではありませんか", "だからこその公平主義ではありませんか"))
        #expect(!LLMTranslator.soundsAlike("すみ", "すみません"))
    }

    @Test func jsonObjectFindsFieldsInFencesAndReasoning() {
        #expect(LLMTranslator.jsonObject(in: #"{"corrected": "更生", "translation": "改造"}"#) == ["corrected": "更生", "translation": "改造"])
        #expect(LLMTranslator.jsonObject(in: "<think>…{x}</think>\n```json\n{\"corrected\": \"更生\"}\n```") == ["corrected": "更生"])
        #expect(LLMTranslator.jsonObject(in: "更生") == nil)
    }

    // MARK: Readings and session memory

    @MainActor private func translator(
        target: String? = nil, corrects: Bool = false, readings: Bool = true, vocabulary: Vocabulary = Vocabulary()
    ) -> LLMTranslator {
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        return LLMTranslator(config: config, source: Locale(identifier: "ja-JP"), target: target, corrects: corrects, readings: readings, vocabulary: vocabulary)
    }

    @MainActor @Test func readingIsTakenWhenItFitsTheLine() throws {
        let llm = translator(target: "zh-Hans")
        let reply = try llm.reply(from: #"{"translation": "派遣的人来了。", "reading": "はけんのかたがきました"}"#, for: "派遣の方が来ました")
        #expect(reply.translation == "派遣的人来了。")
        #expect(reply.reading?.reading == "はけんのかたがきました")
    }

    @MainActor @Test func readingThatDoesNotFitIsDropped() throws {
        let llm = translator()
        let reply = try llm.reply(from: #"{"reading": "はけんのひとがきました"}"#, for: "派遣の方が来ます")
        #expect(reply.reading == nil)
    }

    @MainActor @Test func readingFollowsTheCorrection() throws {
        let llm = translator(corrects: true)
        let kept = try llm.reply(from: #"{"corrected": "更生は可能", "reading": "こうせいはかのう"}"#, for: "構成は可能")
        #expect(kept.corrected == "更生は可能")
        #expect(kept.reading?.text == "更生は可能")
        // A refused correction's reading is of the refused text, so it isn't used
        let refused = try llm.reply(from: #"{"corrected": "公平は可能", "reading": "こうへいはかのう"}"#, for: "公正は可能")
        #expect(refused.corrected == nil)
        #expect(refused.reading == nil)
    }

    @Test func fixesAreWholeKanjiWords() {
        #expect(LLMTranslator.fixes(from: "公地所や刑務所ではなく", to: "拘置所や刑務所ではなく").map(\.heard) == ["公地所"])
        #expect(LLMTranslator.fixes(from: "公地所や刑務所ではなく", to: "拘置所や刑務所ではなく").map(\.meant) == ["拘置所"])
        let two = LLMTranslator.fixes(from: "構成の話で公地所に", to: "更生の話で拘置所に")
        #expect(two.map(\.heard) == ["構成", "公地所"])
        #expect(two.map(\.meant) == ["更生", "拘置所"])
        #expect(LLMTranslator.fixes(from: "借り立てた", to: "駆り立てた").map(\.meant) == ["駆"])
        #expect(LLMTranslator.fixes(from: "同じ", to: "同じ").isEmpty)
    }

    @MainActor @Test func fixesAreRememberedPastTheContextLines() throws {
        let llm = translator(target: nil, corrects: true, readings: false)
        llm.remember(LLMTranslator.Reply(corrected: "更生は可能"), for: "構成は可能")
        for line in ["一", "二", "三", "四", "五"] { llm.remember(LLMTranslator.Reply(), for: line) }
        #expect(!llm.history.contains { $0.source == "更生は可能" })
        #expect(llm.userMessage(for: "構成が大事").contains("構成→更生"))
    }

    @MainActor @Test func contextReadingsOfLongerWordsAreRemembered() throws {
        let llm = translator()
        let reply = try llm.reply(from: #"{"reading": "かずきがひとけのないみちでだいた"}"#, for: "一輝が人気のない道で抱いた")
        llm.remember(reply, for: "一輝が人気のない道で抱いた")
        let remembered = llm.sessionReadings.map { "\($0.text)=\($0.reading)" }
        // Two-kanji words the dictionary reads otherwise; not single kanji like 抱 (だ/いだ), which depend on the sentence
        #expect(remembered == ["一輝=かずき", "人気=ひとけ"])
        // Words read as the dictionary does in the line aren't remembered, even if it reads them otherwise alone
        let same = try llm.reply(from: #"{"reading": "そのきもちはわかる"}"#, for: "その気持ちは分かる")
        llm.remember(same, for: "その気持ちは分かる")
        #expect(llm.sessionReadings.count == 2)
        // Numbers aren't remembered
        let year = try llm.reply(from: #"{"reading": "せんきゅうひゃくきゅうじゅうごねんにじゅうはっさい"}"#, for: "一九九五年に十八歳")
        llm.remember(year, for: "一九九五年に十八歳")
        #expect(llm.sessionReadings.count == 2)
        #expect(llm.userMessage(for: "一輝").contains("一輝=かずき"))
    }

    @MainActor @Test func pinnedReadingsGoToTheModelAndAreNotRememberedAgain() throws {
        let llm = translator(vocabulary: Vocabulary(parsing: "一輝=かずき\n聖闘士"))
        #expect(llm.systemPrompt.contains("一輝 (かずき)"))
        #expect(llm.systemPrompt.contains("聖闘士"))
        let reply = try llm.reply(from: #"{"reading": "かずきがきた"}"#, for: "一輝が来た")
        llm.remember(reply, for: "一輝が来た")
        #expect(llm.sessionReadings.isEmpty)
    }

    @MainActor @Test func promptAsksForTheFieldsInUse() {
        let readOnly = translator()
        #expect(readOnly.systemPrompt.contains(#"{"reading": "..."}"#))
        #expect(!readOnly.systemPrompt.contains("translation"))
        let all = translator(target: "zh-Hans", corrects: true)
        #expect(all.systemPrompt.contains(#"{"corrected": "...", "translation": "...", "reading": "..."}"#))
        #expect(all.systemPrompt.contains("correct, translate and read out"))
        let plain = translator(target: "zh-Hans", readings: false)
        #expect(!plain.systemPrompt.contains("JSON"))
        #expect(plain.userMessage(for: "東京").hasPrefix("New line to translate:"))
    }

    @MainActor @Test func dictionaryReadingsGoWordByWord() {
        #expect(LLMTranslator.dictionaryReadings(of: "派遣の方が来た。派遣") == "派遣=はけん、方=ほう、来=き")
        #expect(LLMTranslator.dictionaryReadings(of: "一輝が来た", pins: ["一輝": "かずき"]) == "一輝=かずき、来=き")
        #expect(LLMTranslator.dictionaryReadings(of: "ひらがなだけ") == nil)
        #expect(translator().userMessage(for: "派遣の方").contains("Dictionary readings of its kanji words: 派遣=はけん、方=ほう"))
        #expect(!translator(target: "zh-Hans", readings: false).userMessage(for: "派遣の方").contains("Dictionary"))
    }

    @Test func pinnedReadingLetsANameBeRespelled() {
        // Whisper wrote the name in other kanji; the dictionary reads the right spelling as いっき
        #expect(!LLMTranslator.soundsAlike("和樹が来た", "一輝が来た"))
        #expect(LLMTranslator.soundsAlike("和樹が来た", "一輝が来た", pins: ["一輝": "かずき"]))
        #expect(!LLMTranslator.soundsAlike("和樹が来た", "一騎が来た", pins: ["一輝": "かずき"]))
    }
}
