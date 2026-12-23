import Foundation
import Testing
@testable import yap

@MainActor @Suite struct ConversationAssistantTests {
    typealias Assistant = ConversationAssistant

    private func ask(_ line: Int, _ text: String = "x") -> Assistant.State.Ask {
        .init(line: line, kind: .question, text: text, replies: [])
    }

    @Test func questionsAreSentSoon() {
        for text in ["来週の会議は何時からですか。", "資料を送っていただけますか？", "ご確認をお願いします。", "確認してください"] {
            #expect(Assistant.soundsLikeAsk(text), "\(text)")
        }
        for text in ["今日は天気がいいです。", "そうですか。", "あ、そうですか？", "売上は三割伸びました。"] {
            #expect(!Assistant.soundsLikeAsk(text), "\(text)")
        }
        let plain = Assistant.Line(id: 1, text: "今日は天気がいいです。")
        #expect(Assistant.delay(for: [plain]) == Assistant.batchDelay)
        #expect(Assistant.delay(for: [plain, .init(id: 2, text: "いかがですか。")]) == Assistant.askDelay)
        #expect(Assistant.delay(for: Array(repeating: plain, count: Assistant.batchLines)) == .zero)
    }

    @Test func questionDoesNotWaitForItsNotes() {
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        let assistant = Assistant(config: config, language: "en", notify: { _ in }, update: { _ in })
        defer { assistant.cancel() }
        assistant.handle(.line(id: 1, text: "構成の話です。"))
        #expect(assistant.waiting.isEmpty)
        assistant.handle(.line(id: 2, text: "公正はどうですか。"))
        #expect(assistant.waiting.map(\.id) == [1, 2])
        // Corrections that arrive before the request still count, and nothing is added twice
        assistant.handle(.note(line: 1, kind: .correction, text: "更生の話です。"))
        assistant.handle(.notesDone(line: 1))
        assistant.handle(.notesDone(line: 2))
        #expect(assistant.waiting.map(\.text) == ["更生の話です。", "公正はどうですか。"])
    }

    @Test func endingTakesTheLinesStillWaitingForNotes() {
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        let assistant = Assistant(config: config, language: "en", notify: { _ in }, update: { _ in })
        defer { assistant.cancel() }
        assistant.handle(.line(id: 1, text: "予算の話です。"))
        #expect(assistant.waiting.isEmpty)
        assistant.finish()
        #expect(assistant.waiting.map(\.id) == [1])
        // Notes that still come don't add it again
        assistant.handle(.notesDone(line: 1))
        #expect(assistant.waiting.map(\.id) == [1])
    }

    /// AS1: a backlog longer than one request takes used to lose its oldest lines.
    @Test func longBacklogIsSentFromTheFrontAndNothingIsLost() async throws {
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        var failed = false
        let assistant = Assistant(config: config, language: "en", notify: { _ in failed = true }, update: { _ in })
        defer { assistant.cancel() }
        for id in 1...80 {
            assistant.handle(.line(id: id, text: "予算の話です。"))
            assistant.handle(.notesDone(line: id))
        }
        assistant.send()
        #expect(assistant.waiting.map(\.id) == Array(61...80))
        // The request fails: its lines go back in front of the rest
        for _ in 0..<500 where !failed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(failed)
        #expect(assistant.waiting.map(\.id) == Array(1...80))
    }

    @Test func lateCorrectionIsToldToTheModel() async throws {
        // Nothing listens on port 9, so the request fails and the line waits again, corrected
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        var failed = false
        let assistant = Assistant(config: config, language: "en", notify: { _ in failed = true }, update: { _ in })
        defer { assistant.cancel() }
        assistant.handle(.line(id: 1, text: "構成はどうですか。"))
        assistant.send()
        #expect(assistant.waiting.isEmpty)
        assistant.handle(.note(line: 1, kind: .correction, text: "更生はどうですか。"))
        for _ in 0..<500 where !failed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(failed)
        #expect(assistant.waiting == [.init(id: 1, text: "更生はどうですか。")])
        #expect(assistant.corrections.isEmpty)

        let message = Assistant.userMessage(
            state: .init(), seen: [.init(id: 1, text: "更生")], corrections: [.init(line: 1, heard: "構成", meant: "更生")], new: []
        )
        #expect(message.contains("[1] 構成 → 更生"))
        #expect(message.hasSuffix("New lines:\n(none)"))
    }

    @Test func replyUpdatesTheState() throws {
        let old = Assistant.State(now: "a", points: [.init(id: 1, text: "old"), .init(id: 2, text: "三百(?)")], asks: [ask(3), ask(4)])
        let state = try Assistant.state(from: """
        ```json
        {"now": "预算", "add": ["一", " ", "old", "二"], "edit": [{"point": "P2", "text": "三千"}, {"point": 1, "text": "old"}, {"point": 9, "text": "x"}], "closed": ["3"], "asks": [
          {"line": 8, "kind": "request", "text": "发送资料", "replies": [
            {"ja": "明日送ります。", "reading": "あすおくります。", "meaning": "明天发。"}, {"ja": ""}]},
          {"line": 99, "kind": "question", "text": "not a line it was shown", "replies": []}
        ]}
        ```
        """, after: old, lines: [7, 8])
        #expect(state.now == "预算")
        // Added at the end; only the corrected point changes, and says what it was
        #expect(state.points.map(\.id) == [1, 2, 3, 4])
        #expect(state.points.map(\.text) == ["old", "三千", "一", "二"])
        #expect(state.points.map(\.edits) == [0, 1, 0, 0])
        #expect(state.points[1].was == "三百(?)")
        #expect(state.asks.map(\.line) == [4, 8])
        #expect(state.asks[1].kind == .request)
        #expect(state.asks[1].replies.count == 1)
        #expect(state.asks[1].replies[0].ruby == [["明日送", "あすおく"], ["ります。"]])
    }

    @Test func textsLeftInJapaneseAreFound() {
        let copied = "マイナ保険証とは、健康保険証として利用登録したマイナンバーカード。"
        let reply = """
        {"now": "マイナ保険証的登记", "add": ["\(copied)", "さくら银行将于3月关闭", "注册方法请参阅另附资料。"], "asks": [
          {"line": 1, "kind": "question", "text": "是否已登记", "replies": [{"ja": "はい、もう登録しました。", "reading": "はい、もうとうろくしました。", "meaning": "是的，已登记。"}]}]}
        """
        #expect(Assistant.untranslated(in: reply, language: "zh-Hans") == [copied])
        #expect(Assistant.untranslated(in: reply, language: "ja").isEmpty)
        #expect(Assistant.untranslated(in: "{\"missed\": [\"\(copied)\"], \"now\": \"x\"}", language: "en") == [copied])
    }

    @Test func missingPartsKeepTheState() throws {
        let old = Assistant.State(now: "a", points: [.init(id: 1, text: "old"), .init(id: 2, text: "三百(?)")], asks: [ask(3)])
        #expect(try Assistant.state(from: "{}", after: old, lines: []) == old)
        #expect(throws: (any Error).self) { try Assistant.state(from: "sorry", after: old, lines: []) }
    }

    @Test func readingThatDoesNotFitFallsBackToTheDictionary() throws {
        let state = try Assistant.state(from: """
        {"asks": [{"line": 1, "text": "t", "replies": [{"ja": "確認します。", "reading": "ちがうぶん", "meaning": "m"}]}]}
        """, after: .init(), lines: [1])
        #expect(state.asks[0].replies[0].ruby == [["確認", "かくにん"], ["します。"]])
    }

    @Test func blanksInAReplyKeepTheFurigana() throws {
        let state = try Assistant.state(from: """
        {"asks": [{"line": 1, "text": "t", "replies": [{"ja": "〇〇日までに送ります。", "reading": "〇〇にちまでにおくります。", "meaning": "m"}]}]}
        """, after: .init(), lines: [1])
        #expect(state.asks[0].replies[0].ruby == [["〇〇"], ["日", "にち"], ["までに"], ["送", "おく"], ["ります。"]])
    }

    @Test func catchUpCoversTwoMinutesOrTheLastLines() throws {
        let now = Date.now
        func line(_ id: Int, _ ago: TimeInterval) -> (line: Assistant.Line, time: Date) { (.init(id: id, text: "\(id)"), now - ago) }
        let busy = (1...10).map { line($0, Double(11 - $0) * 15) }
        #expect(Assistant.catchUpLines(of: busy, at: now).map(\.id) == Array(3...10))
        // After a long silence, the last lines still
        let quiet = (1...10).map { line($0, 1000) }
        #expect(Assistant.catchUpLines(of: quiet, at: now).map(\.id) == Array(6...10))
        #expect(try Assistant.catchUp(from: #"{"missed": ["一", " ", 3, "二"], "now": "预算"}"#) == .init(missed: ["一", "二"], now: "预算"))
        #expect(throws: (any Error).self) { try Assistant.catchUp(from: "sorry") }
    }

    @Test func prepIsBackgroundAndGoesToBoth() throws {
        #expect(MeetingPrep.prompt("  \n", limit: 10) == "")
        #expect(MeetingPrep.prompt("abcdef", limit: 3).contains("\nabc\n"))
        #expect(try MeetingPrep.terms(from: ##"{"terms": ["Neo4j", " Neo4j", "", "#x", "一輝=かずき"]}"##) == ["Neo4j", "一輝=かずき"])
        let config = LLMTranslator.Config(apiKey: "x", baseURL: URL(string: "http://127.0.0.1:9")!, model: "m", reasoningEffort: "low")
        let llm = LLMTranslator(config: config, source: Locale(identifier: "ja-JP"), target: "zh-Hans", context: "議題：予算")
        #expect(llm.systemPrompt.contains("議題：予算"))
    }

    @Test func assistantIsOnlyForJapaneseAndNotForcedOnLocalSettings() throws {
        func settings(_ json: String) throws -> WebSettings { try JSONDecoder().decode(WebSettings.self, from: Data(json.utf8)) }
        #expect(WebSettings().assists)
        var english = WebSettings()
        english.locale = "en-US"
        #expect(!english.assists)
        // Settings saved before the assistant: don't start sending captions out if nothing did before
        #expect(try settings("{}").assist)
        #expect(try !settings(#"{"translator": "apple", "correct": false}"#).assist)
        #expect(try !settings(#"{"engine": "apple"}"#).assist)
        #expect(try settings(#"{"engine": "apple", "assist": true}"#).assists)
    }
}
