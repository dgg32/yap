import Foundation

// MARK: - ConversationAssistant

/// Follows a Japanese conversation for a reader who loses the thread: keeps a running summary, and
/// points out what needs an answer (a question, a request), with replies to say. `yap web` runs one per
/// session and gives it the caption events; it works beside the captions and never holds them up.
///
/// One LLM request at a time covers all of it. A request carries the summary so far, the last lines and
/// the new ones, so its size doesn't grow with the session. It's sent soon after a line that sounds like
/// a question, and otherwise once enough has been said.
@MainActor
final class ConversationAssistant {
    struct Line: Equatable {
        var id: Int
        var text: String
    }

    /// A line that was corrected after the model had seen it as heard.
    struct Correction: Equatable {
        var line: Int
        var heard: String
        var meant: String
    }

    struct State: Equatable {
        struct Reply: Equatable, Encodable {
            var text: String
            var meaning: String
            /// `[[text, reading]]` pieces, as in a line's reading note.
            var ruby: [[String]]?
        }

        struct Ask: Equatable, Encodable {
            enum Kind: String, Encodable { case question, request }

            /// The line it was asked in.
            var line: Int
            var kind: Kind
            /// What is asked, in the reader's language.
            var text: String
            var replies: [Reply]
        }

        /// One point of the summary. It stays as it is while the reader reads on, unless it was wrong.
        struct Point: Equatable, Encodable {
            /// Counts up from 1.
            var id: Int
            var text: String
            /// How often it was corrected, and what it said before the last time.
            var edits = 0
            var was: String?
            /// When it was added, in seconds since 1970.
            var time = 0
        }

        /// What is being talked about right now.
        var now = ""
        /// The summary, oldest first. Points are only ever added at the end.
        var points: [Point] = []
        /// What still needs an answer, oldest first.
        var asks: [Ask] = []

        /// The event sent to the page.
        var json: String? {
            struct Wire: Encodable {
                var type = "assist"
                var now: String
                var points: [Point]
                var asks: [Ask]
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(Wire(now: now, points: points, asks: asks))).map { String(decoding: $0, as: UTF8.self) }
        }
    }

    /// How many lines the model has already seen go with each request again.
    static let contextLines = 12
    /// How many of the latest points go with each request. Older ones stay on the page.
    nonisolated static let contextPoints = 40
    /// The most new lines in one request. More can pile up while a request is slow or requests keep
    /// failing; they go with the ones after it, oldest first.
    static let maxNewLines = 60
    nonisolated static let maxAsks = 5
    /// After a line that sounds like a question, wait this long for the rest of it.
    static let askDelay: Duration = .milliseconds(700)
    /// Otherwise a request goes out once this many lines are waiting, or the first has waited this long.
    static let batchLines = 6
    static let batchDelay: Duration = .seconds(15)
    static let retryDelay: Duration = .seconds(15)

    /// What the reader missed, for when they lose the thread.
    struct CatchUp: Equatable, Encodable {
        var missed: [String]
        var now: String
    }

    /// How far back a catch-up goes. When less was said, it covers the last `catchUpLines` lines.
    static let catchUpSpan: TimeInterval = 120
    static let catchUpLines = 5

    private(set) var state = State()
    private let chat: LLMChat
    private let language: String
    private let systemPrompt: String
    private let catchUpPrompt: String
    /// The lines of the last while and when they ended, corrected as corrections come in.
    private var recent: [(line: Line, time: Date)] = []
    /// The words being said, not a line yet.
    private var live = ""
    private let vocabulary: Vocabulary
    private let notify: (String) -> Void
    private let update: (State) -> Void

    /// Lines whose correction may still come.
    private var open: [Int: String] = [:]
    private(set) var waiting: [Line] = []
    private var seen: [Line] = []
    /// The new lines of the request under way.
    private var sending: [Line] = []
    /// Corrections the model hasn't been told about yet.
    private(set) var corrections: [Correction] = []
    /// When the waiting lines are sent.
    private var due: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var retryAfter: ContinuousClock.Instant?
    private var reportedFailure = false
    private var finishing = false
    private var cancelled = false

    /// `language` is what the summary is written in, and `about` who the reader is.
    init(
        config: LLMTranslator.Config, language: String, about: String = "", prep: String = "", vocabulary: Vocabulary = Vocabulary(),
        notify: @escaping (String) -> Void, update: @escaping (State) -> Void
    ) {
        chat = LLMChat(config: config, timeout: 30)
        self.language = language
        let background = MeetingPrep.prompt(prep, limit: MeetingPrep.limit)
        systemPrompt = Self.systemPrompt(language: language, about: about, vocabulary: vocabulary) + background
        catchUpPrompt = Self.catchUpPrompt(language: language, about: about, vocabulary: vocabulary) + background
        self.vocabulary = vocabulary
        self.notify = notify
        self.update = update
    }

    // MARK: Events

    func handle(_ event: CaptionEvent) {
        switch event {
        case let .live(final, tentative):
            live = final + tentative
        case let .line(id, text):
            live = ""
            recent.append((Line(id: id, text: text), .now))
            if recent.count > 200 { recent.removeFirst() }
            open[id] = text
            // A question can't wait a second or two for its correction and translation: the reader has to
            // answer. The lines before it go along, so the order holds.
            if Self.soundsLikeAsk(text) {
                waiting += open.sorted { $0.key < $1.key }.map { Line(id: $0.key, text: $0.value) }
                open = [:]
                schedule()
            }
        case let .note(line, .correction, text, _):
            if let index = recent.lastIndex(where: { $0.line.id == line }) { recent[index].line.text = text }
            if open[line] != nil { open[line] = text }
            if let index = waiting.firstIndex(where: { $0.id == line }) { waiting[index].text = text }
            correctSent(line, to: text)
        case let .notesDone(line):
            guard let text = open.removeValue(forKey: line) else { return }
            waiting.append(Line(id: line, text: text))
            schedule()
        default:
            break
        }
    }

    /// Fixes a line the model was sent as heard, and has the next request tell it so.
    private func correctSent(_ id: Int, to text: String) {
        let heard: String
        if let index = sending.firstIndex(where: { $0.id == id }) {
            heard = sending[index].text
            sending[index].text = text
        } else if let index = seen.firstIndex(where: { $0.id == id }) {
            heard = seen[index].text
            seen[index].text = text
        } else {
            return
        }
        guard heard != text else { return }
        corrections.append(Correction(line: id, heard: heard, meant: text))
        schedule()
    }

    /// The captions ended: sends what's left.
    func finish() {
        finishing = true
        live = ""
        // No more notes to wait for, if captioning failed before they came
        waiting += open.sorted { $0.key < $1.key }.map { Line(id: $0.key, text: $0.value) }
        open = [:]
        schedule()
    }

    func cancel() {
        cancelled = true
        timer?.cancel()
        request?.cancel()
    }

    // MARK: Catching up

    /// Sums up the last two minutes, or nil if nothing has been said yet. It has its own request, so it
    /// neither waits for the summary's nor changes the summary.
    func catchUp() async throws -> CatchUp? {
        let lines = Self.catchUpLines(of: recent, at: .now)
        guard !lines.isEmpty || !live.isEmpty else { return nil }
        let user = Self.catchUpMessage(state: state, lines: lines, live: live)
        return try Self.catchUp(from: await Self.reply(from: chat, system: catchUpPrompt, user: user, language: language))
    }

    static func catchUpLines(of recent: [(line: Line, time: Date)], at now: Date) -> [Line] {
        let inSpan = recent.filter { now.timeIntervalSince($0.time) <= catchUpSpan }.count
        return recent.suffix(max(inSpan, catchUpLines)).map(\.line)
    }

    nonisolated static func catchUpMessage(state: State, lines: [Line], live: String) -> String {
        var parts: [String] = []
        if !state.points.isEmpty {
            parts.append("The conversation until then and since, for background:\n"
                + state.points.suffix(contextPoints).map { "- \($0.text)" }.joined(separator: "\n"))
        }
        parts.append("The last lines, oldest first:\n" + lines.map(\.text).joined(separator: "\n"))
        if !live.isEmpty { parts.append("Being said right now (still changing):\n" + live) }
        return parts.joined(separator: "\n\n")
    }

    nonisolated static func catchUp(from content: String) throws -> CatchUp {
        guard let object = LLMChat.jsonObject(in: content) else {
            throw CaptionTranslatorError.llmRequest("it didn't reply with JSON: \(content.prefix(200))")
        }
        func clean(_ value: Any?) -> String { (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let missed = (object["missed"] as? [Any] ?? []).map { clean($0) }.filter { !$0.isEmpty }
        return CatchUp(missed: Array(missed.prefix(3)), now: clean(object["now"]))
    }

    // MARK: Requests

    private func schedule() {
        guard !cancelled, request == nil, !(waiting.isEmpty && corrections.isEmpty) else { return }
        let now = ContinuousClock.now
        var next = min(due ?? now + Self.batchDelay, now + Self.delay(for: waiting))
        if finishing { next = now } else if let retryAfter { next = max(next, retryAfter) }
        guard next != due || timer == nil else { return }
        due = next
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.send()
        }
    }

    static func delay(for waiting: [Line]) -> Duration {
        if waiting.count >= batchLines { return .zero }
        return waiting.contains { soundsLikeAsk($0.text) } ? askDelay : batchDelay
    }

    /// Sends the waiting lines now. Not private, so a test needn't wait for the timer.
    func send() {
        timer?.cancel()
        timer = nil
        due = nil
        guard !cancelled, request == nil, !(waiting.isEmpty && corrections.isEmpty) else { return }
        sending = Array(waiting.prefix(Self.maxNewLines))
        waiting.removeFirst(sending.count)
        let corrected = corrections
        corrections = []
        let user = Self.userMessage(state: state, seen: seen, corrections: corrected, new: sending)
        request = Task { [weak self, chat, systemPrompt, language] in
            let result: Result<String, Error>
            do {
                result = .success(try await Self.reply(from: chat, system: systemPrompt, user: user, language: language))
            } catch {
                result = .failure(error)
            }
            self?.received(result, corrected: corrected)
        }
    }

    private func received(_ result: Result<String, Error>, corrected: [Correction]) {
        request = nil
        let new = sending
        sending = []
        guard !cancelled else { return }
        do {
            let known = Set((seen + new).map(\.id))
            state = try Self.state(from: result.get(), after: state, lines: known, pins: vocabulary.readings)
            seen = Array((seen + new).suffix(Self.contextLines))
            retryAfter = nil
            reportedFailure = false
            update(state)
        } catch {
            // The lines go with the next request, so the summary doesn't miss them
            waiting = new + waiting
            // Those lines are sent again as corrected; corrections of earlier lines still have to be told
            corrections = corrected + corrections.filter { correction in !new.contains { $0.id == correction.line } }
            retryAfter = .now + Self.retryDelay
            if !reportedFailure {
                reportedFailure = true
                notify("The summary couldn't be updated: \(error.localizedDescription)")
            }
            // The captions are over, so nothing more will come to retry with
            if finishing { return }
        }
        schedule()
    }

    /// The model's reply. Now and then it copies a caption instead of putting it in the reader's
    /// language; then it's asked once more.
    nonisolated private static func reply(from chat: LLMChat, system: String, user: String, language: String) async throws -> String {
        let first = try await chat.reply(system: system, user: user, json: true, temperature: 0)
        let copied = untranslated(in: first, language: language)
        guard !copied.isEmpty else { return first }
        let again = user + "\n\nYou answered this before, but left these texts in Japanese:\n"
            + copied.map { "- \($0)" }.joined(separator: "\n")
            + "\nGive the whole reply again, with these in \(name(of: language))."
        guard let second = try? await chat.reply(system: system, user: again, json: true, temperature: 0),
              LLMChat.jsonObject(in: second) != nil,
              untranslated(in: second, language: language).count < copied.count else { return first }
        return second
    }

    /// The texts for the reader in a reply that are in Japanese rather than in `language`.
    nonisolated static func untranslated(in content: String, language: String) -> [String] {
        guard Locale.Language(identifier: language).languageCode != .japanese,
              let object = LLMChat.jsonObject(in: content) else { return [] }
        let asks = object["asks"] as? [[String: Any]] ?? []
        var texts: [Any?] = [object["now"]]
        texts += object["add"] as? [Any] ?? []
        texts += object["missed"] as? [Any] ?? []
        texts += (object["edit"] as? [[String: Any]] ?? []).map { $0["text"] }
        texts += asks.map { $0["text"] }
        texts += asks.flatMap { $0["replies"] as? [[String: Any]] ?? [] }.map { $0["meaning"] }
        return texts.compactMap { $0 as? String }.filter(isJapanese)
    }

    /// Whether `text` is a Japanese sentence, not one in another language with a Japanese name in it
    /// (さくら银行将于3月关闭). Told by its hiragana, which Japanese grammar can't do without.
    nonisolated static func isJapanese(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter(\.properties.isAlphabetic)
        let hiragana = letters.filter { (0x3041 ... 0x3096).contains($0.value) }.count
        return hiragana >= 4 && hiragana * 100 >= letters.count * 15
    }

    // MARK: Prompt

    /// Goes last, where the model minds it most.
    nonisolated private static func languageRule(_ language: String, except: String = "") -> String {
        let name = name(of: language)
        return "Write every text in \(name)\(except). Never copy a Japanese sentence from the captions, not even a "
            + "definition or a title: put it in \(name). Only names may stay in Japanese."
    }

    /// Whether `text` sounds like it wants an answer. This only decides how soon the model looks at it;
    /// the model decides whether it is a question.
    nonisolated static func soundsLikeAsk(_ text: String) -> Bool {
        let bare = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "。．.、,！!」』")))
        // Said to show one is listening
        let plain = bare.trimmingCharacters(in: CharacterSet(charactersIn: "？?"))
        if ["そうですか", "そうなんですか", "そうでしたか", "本当ですか", "なるほど"].contains(where: { plain == $0 || plain == "あ、" + $0 || plain == "あ" + $0 }) {
            return false
        }
        if bare.contains("？") || bare.contains("?") { return true }
        let endings = [
            "か", "かね", "かな", "ください", "下さい", "お願いします", "お願いいたします", "お願いできれば",
            "ましょう", "教えて", "もらえる", "くれる", "いかが", "ほしいです", "欲しいです", "たいんですけど", "たいんですが",
        ]
        return endings.contains { bare.hasSuffix($0) }
    }

    nonisolated private static func name(of language: String) -> String {
        Locale(identifier: "en").localizedString(forIdentifier: language) ?? language
    }

    /// What every request starts with: the situation, the reader and how to write for them.
    nonisolated private static func preamble(language: String, about: String, vocabulary: Vocabulary) -> String {
        let name = name(of: language)
        let about = about.trimmingCharacters(in: .whitespacesAndNewlines)
        let reader = about.isEmpty ? "" : "\nAbout the reader: \(about)"
        var terms = ""
        if !vocabulary.terms.isEmpty {
            let listed = vocabulary.terms.prefix(LLMTranslator.vocabularyLimit).map { term in
                vocabulary.readings[term].map { "\(term) (\($0))" } ?? term
            }
            terms = "\nNames and terms that may come up: \(listed.joined(separator: "、"))"
        }
        return """
        You help someone follow a live conversation in Japanese, such as a meeting, a call or a talk. They read \
        the captions, but Japanese is not their first language and they lose the thread. They read \(name) (\(language)).
        The captions come from automatic speech recognition: words may be misheard, sentences cut in two, and \
        speakers are not marked. What the reader says is not captioned, so an answer of theirs never shows. \
        Go by what was most likely said, and never make up what wasn't.\(reader)\(terms)

        The reader glances at this in the middle of a stressful meeting. Every word has to help them grasp what was \
        said: be brief and dense, like notes, not full prose. State the content itself, without wrapping it in who is \
        talking or that they are talking: not "The speaker explains that shops must show their address" but "Shops \
        must show their address"; never "the speaker thinks", "is explaining", "is discussing", "has not finished". \
        Name a person only when it matters who (who decides, does or asks something). Keep a proposal, an opinion or \
        a doubt recognizable in a word or two ("Proposal: ...").
        """
    }

    nonisolated static func catchUpPrompt(language: String, about: String, vocabulary: Vocabulary) -> String {
        """
        \(preamble(language: language, about: about, vocabulary: vocabulary))

        The reader just lost the thread and pressed a button for help. You get the last lines. In \(name(of: language)), give:
        "missed": what was said in the last lines, as 1 to 3 points, oldest first, the most important things only: \
        what was decided, asked, proposed or explained, with its numbers, dates and names. Enough to follow on from here.
        "now": what is being talked about right now, in one short phrase, so that the next sentence makes sense.
        Use the background only to understand the lines. Don't mention the captions, or that something is unclear or \
        unfinished; leave out what can't be understood. Put "(?)" after a name, number or term that is likely misheard.
        \(languageRule(language))
        Reply with JSON only: {"missed": ["..."], "now": "..."}
        """
    }

    nonisolated static func systemPrompt(language: String, about: String, vocabulary: Vocabulary) -> String {
        let name = name(of: language)
        // Without a name, a question to 田中さん may well be the reader's: better one card too many
        let others = about.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(but do give questions put to someone by name, with that name in \"text\": it may be the reader)"
            : "questions put by name or role to someone who isn't the reader (as described above; but a question put "
                + "to nobody in particular about the reader's own field or work counts as theirs, also a basic one, "
                + "unless the speaker goes on to answer it),"
        return """
        \(preamble(language: language, about: about, vocabulary: vocabulary))

        You get the summary points so far (P1, P2, …), what is still open, earlier lines, and new lines with their numbers. Give:
        1. "now": the topic of this moment in \(name), as a short phrase like a headline, with its key fact if there is one.
        2. "add" and "edit": the summary, a list of points in \(name) in the order things were said. The reader \
        reads it while it grows, so points already there stay as they are.
           "add": new points for what the new lines bring, put after the ones there: usually one, at most three, \
        and [] when nothing worth remembering was said (greetings, fillers, repeats). One fact, decision or \
        question per point, as short as it can be and understandable on its own. Include decisions, numbers, dates, names and \
        who does what. Don't call a proposal a decision. Don't repeat what a point already says. When something \
        said earlier is answered, decided or changed, add a point saying so rather than editing the old one.
           "edit": only for a point that is wrong because of misheard words, or whose "(?)" is now settled: its \
        number and the whole corrected text. Never edit to reword, shorten, merge or extend. Usually [].
        Write only about what is said, never about the captions: no remark that something is cut off, incomplete, \
        garbled, unclear, misheard or not recognized, in any field. When the last new line breaks off in the middle of \
        a sentence, give what is complete and leave the rest out without saying so; you see that line again with the \
        next ones, so add its point then. Leave out what is too garbled to understand. Also leave out points that only \
        say what someone is about to talk about.
        Keep names in their original spelling. Put "(?)" right after a name, number, date or term that may be \
        misheard: it doesn't fit the context, contradicts another line, or the line is garbled there. Mark only real \
        doubts, not everything. Do the same in "now" and in the "text" of asks.
        3. "asks": what the new lines ask that the reader may have to answer or do: a question or a request to \
        them or to everyone listening. At most one per line: put two asks of one line together. Leave out rhetorical questions, questions the speaker answers themselves, \
        listening sounds (そうですか), general advice or instructions in a talk, lecture or \
        explanation about how something should be done (利用規約はサービスに合わせて書き分けてください: a point for the \
        summary, not a task for the reader), \(others) and those in a show, a story or a \
        quoted conversation the reader only watches. Usually there are none: then give []. For each:
           "line": the number of the line it is asked in;
           "kind": "question" or "request";
           "text": what is asked, in \(name), brief but clear without the captions, with any deadline;
           "replies": 2 or 3 different replies the reader could say, such as yes, no, or asking for time or \
        for a repeat, as fits. For each, "ja": one or two short, natural sentences in polite spoken Japanese that \
        fit how formally people speak here, with 〇〇 where the reader has to fill in a fact you don't know; \
        "reading": the same in hiragana, with kana, 〇〇 and punctuation as in "ja"; "meaning": it in \(name).
        4. "closed": the line numbers of open asks that no longer need an answer, because someone answered or the \
        conversation has clearly moved on. A request to do something later (send a file by Friday) stays open even \
        when the conversation moves on or ends: the reader marks it done. Don't repeat open asks in "asks", unless a new line changes what is \
        asked: then close the old one.
        Some lines are corrected after you saw them. Those are listed as corrections. Check every summary point \
        against them: each point that still carries the misheard meaning is wrong and must be in "edit", even if \
        you also correct an ask about it. If a correction changes what an open ask asks, give that ask again in "asks" \
        with the same line number, and don't close it.
        \(languageRule(language, except: ", except \"ja\" and \"reading\""))
        Reply with JSON only: {"now": "...", "add": ["..."], "edit": [{"point": "P3", "text": "..."}], "asks": [{"line": 12, "kind": "question", \
        "text": "...", "replies": [{"ja": "...", "reading": "...", "meaning": "..."}]}], "closed": []}
        """
    }

    nonisolated static func userMessage(state: State, seen: [Line], corrections: [Correction] = [], new: [Line]) -> String {
        func list(_ lines: [Line]) -> String { lines.map { "[\($0.id)] \($0.text)" }.joined(separator: "\n") }
        var parts: [String] = []
        if !state.points.isEmpty {
            parts.append("Summary points so far:\n"
                + state.points.suffix(contextPoints).map { "P\($0.id): \($0.text)" }.joined(separator: "\n"))
        }
        if !state.asks.isEmpty {
            parts.append("Open asks:\n" + state.asks.map { "[\($0.line)] \($0.text)" }.joined(separator: "\n"))
        }
        if !seen.isEmpty { parts.append("Earlier lines, already in the summary unless a sentence broke off:\n" + list(seen)) }
        if !corrections.isEmpty {
            parts.append("Corrections to lines you saw before:\n"
                + corrections.map { "[\($0.line)] \($0.heard) → \($0.meant)" }.joined(separator: "\n"))
        }
        parts.append("New lines:\n" + (new.isEmpty ? "(none)" : list(new)))
        return parts.joined(separator: "\n\n")
    }

    // MARK: Reply

    /// The state after the model's answer. An ask has to name one of `lines`, the lines the model was
    /// shown. A part that's missing keeps what it was.
    nonisolated static func state(
        from content: String, after old: State, lines: Set<Int>, pins: [String: String] = [:], at time: Date = .now
    ) throws -> State {
        guard let object = LLMChat.jsonObject(in: content) else {
            throw CaptionTranslatorError.llmRequest("it didn't reply with JSON: \(content.prefix(200))")
        }
        func string(_ value: Any?) -> String { (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        // Some models write numbers as strings
        func number(_ value: Any?) -> Int? { value as? Int ?? Int(string(value)) }

        var state = old
        let now = string(object["now"])
        if !now.isEmpty { state.now = now }
        for item in object["edit"] as? [[String: Any]] ?? [] {
            let text = string(item["text"])
            // The prompt numbers them P3
            let point = number(item["point"]) ?? Int(string(item["point"]).drop { $0 == "P" })
            guard !text.isEmpty, let index = state.points.firstIndex(where: { $0.id == point }),
                  state.points[index].text != text else { continue }
            state.points[index].was = state.points[index].text
            state.points[index].text = text
            state.points[index].edits += 1
        }
        for item in object["add"] as? [Any] ?? [] {
            let text = string(item)
            guard !text.isEmpty, !state.points.contains(where: { $0.text == text }) else { continue }
            state.points.append(State.Point(id: (state.points.last?.id ?? 0) + 1, text: text, time: Int(time.timeIntervalSince1970)))
        }

        let closed = Set((object["closed"] as? [Any] ?? []).compactMap { number($0) })
        state.asks.removeAll { closed.contains($0.line) }
        for item in object["asks"] as? [[String: Any]] ?? [] {
            let text = string(item["text"])
            guard let line = number(item["line"]), lines.contains(line), !text.isEmpty else { continue }
            let replies = (item["replies"] as? [[String: Any]] ?? []).compactMap { reply -> State.Reply? in
                let japanese = string(reply["ja"])
                guard !japanese.isEmpty else { return nil }
                return State.Reply(
                    text: japanese, meaning: string(reply["meaning"]),
                    ruby: ruby(of: japanese, reading: string(reply["reading"]), pins: pins)
                )
            }
            state.asks.removeAll { $0.line == line }
            state.asks.append(State.Ask(line: line, kind: State.Ask.Kind(rawValue: string(item["kind"])) ?? .question, text: text, replies: replies))
        }
        state.asks.sort { $0.line < $1.line }
        state.asks = Array(state.asks.suffix(maxAsks))
        return state
    }

    /// Furigana for a reply: the model's reading if it fits the text, else the dictionary's.
    nonisolated private static func ruby(of text: String, reading: String, pins: [String: String]) -> [[String]]? {
        guard JapaneseReading.hasKanji(text) else { return nil }
        // 〇 counts as a kanji, but the blanks have no reading, so the text around them is read piece by piece
        let blank = "〇〇"
        let parts = text.components(separatedBy: blank)
        if parts.count > 1 {
            let read = reading.components(separatedBy: blank)
            return Array(parts.enumerated().map { index, part in
                ruby(of: part, reading: read.count == parts.count ? read[index] : "", pins: pins) ?? [[part]]
            }.joined(separator: [[blank]])).filter { $0 != [""] }
        }
        let aligned = AlignedReading.checked(reading, of: text, pins: pins)
            ?? AlignedReading.dictionary(of: text, pins: pins)
        return aligned?.ruby
    }
}
