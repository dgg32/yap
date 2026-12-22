import Foundation

// MARK: - LLMTranslator

/// Translates caption lines, and with `corrects` also fixes misheard words in them, and with
/// `readings` reads them in hiragana, with an OpenAI-compatible chat model (by default GPT-6 Luna
/// through OpenCode Go). All of it is one request per line. Each request carries the last few lines,
/// so names, subjects and the topic carry over from line to line, and what the model settled on
/// earlier in the session (fixes, readings of names) so it stays consistent beyond those lines. The
/// captions come from speech recognition, so the model is asked to translate what was most likely said.
@MainActor
final class LLMTranslator {
    struct Config {
        var apiKey: String
        var baseURL: URL
        var model: String
        /// Sent as `reasoning_effort`, unless "default".
        var reasoningEffort: String

        /// The settings from `environment` (the process's, by default), then from `.env` in the current
        /// directory, then from `~/.config/yap/.env`. The environment wins, as with the other tools that
        /// use the same file.
        static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Config {
            let env = DotEnv.load(environment: environment)
            guard let apiKey = env["OPENCODE_API_KEY"], !apiKey.isEmpty else {
                throw CaptionTranslatorError.missingAPIKey
            }
            let base = env["OPENCODE_BASE_URL"] ?? "https://opencode.ai/inference/go/openai/v1"
            guard let baseURL = URL(string: base.hasSuffix("/") ? String(base.dropLast()) : base) else {
                throw CaptionTranslatorError.llmRequest("OPENCODE_BASE_URL isn't a URL: \(base)")
            }
            return Config(
                apiKey: apiKey,
                baseURL: baseURL,
                model: env["OPENCODE_MODEL"] ?? "gpt-6-luna",
                reasoningEffort: env["OPENCODE_REASONING_EFFORT"] ?? "low"
            )
        }
    }

    struct Reply {
        /// The corrected line; nil when not correcting or when the correction was rejected.
        var corrected: String?
        var translation: String?
        /// The reading of the line (corrected, if it was), checked against it; nil when not asked for
        /// or when the model's reading didn't fit the line.
        var reading: AlignedReading?
        /// The line in a few words; "" if the model found nothing to grasp in it, nil when not asked for.
        var gist: String?
    }

    /// How many earlier lines go with each request as context.
    static let contextLines = 4
    /// How many of the session's fixes and readings go with each request (the most recent).
    static let sessionMemory = 30
    /// How many vocabulary terms go into the system prompt.
    nonisolated static let vocabularyLimit = 200

    let config: Config
    let source: Locale
    let target: String?
    let corrects: Bool
    let readings: Bool
    let gists: Bool
    let vocabulary: Vocabulary
    /// Background on the session (`MeetingPrep`).
    let context: String
    private let translates: Bool
    let systemPrompt: String
    private let chat: LLMChat
    /// Earlier lines (corrected, when correcting) and their translations.
    private(set) var history: [(source: String, translation: String?)] = []
    /// Words fixed earlier in the session (heard → meant), most recent last. Like jp-reader's 前出,
    /// they go with every request, so a name fixed once is fixed again after it leaves `history`.
    private(set) var sessionFixes: [(heard: String, meant: String)] = []
    /// Kanji words of two or more characters the model read differently from the dictionary earlier
    /// in the session (names, mostly), most recent last, so they read the same every time.
    private(set) var sessionReadings: [(text: String, reading: String)] = []

    /// Whether the reply is JSON with named fields, rather than the bare translation.
    private var usesJSON: Bool { corrects || readings || gists }

    init(config: Config, source: Locale, target: String?, corrects: Bool = false, readings: Bool = false, gists: Bool = false,
         vocabulary: Vocabulary = Vocabulary(), context: String = "") {
        self.config = config
        self.source = source
        self.target = target
        self.corrects = corrects
        self.readings = readings
        self.gists = gists
        self.context = context
        self.vocabulary = vocabulary
        translates = target != nil
        systemPrompt = Self.systemPrompt(source: source, target: target, corrects: corrects, readings: readings, gists: gists, vocabulary: vocabulary)
            + MeetingPrep.prompt(context, limit: MeetingPrep.lineLimit)
        chat = LLMChat(config: config, timeout: 20)
    }

    static func systemPrompt(source: Locale, target: String?, corrects: Bool, readings: Bool, gists: Bool = false, vocabulary: Vocabulary) -> String {
        let english = Locale(identifier: "en")
        let sourceName = english.localizedString(forIdentifier: source.language.minimalIdentifier) ?? source.identifier
        let targetName = target.map { "\(english.localizedString(forIdentifier: $0) ?? $0) (\($0))" } ?? ""
        let asr = """
        The captions come from automatic speech recognition, so they may contain misheard words, wrong \
        homophones (the wrong kanji for the right sound) or a sentence cut in two.
        """
        var terms = ""
        if !vocabulary.terms.isEmpty {
            let listed = vocabulary.terms.prefix(vocabularyLimit).map { term in
                vocabulary.readings[term].map { "\(term) (\($0))" } ?? term
            }
            terms = "\nNames and terms that may come up, with their reading where it is fixed: \(listed.joined(separator: "、"))"
        }

        guard corrects || readings || gists else {
            return """
            You translate live speech captions from \(sourceName) into \(targetName).
            \(asr) Translate what the speaker most likely said, using the earlier lines for context \
            (who is speaking, names, what "it" refers to).
            Translate only the new line. Output the translation alone: no notes, quotes, readings or the original text.\(terms)
            """
        }

        let line = corrects ? "the corrected line" : "the new line"
        var fields: [(name: String, value: String, description: String)] = []
        if corrects {
            fields.append(("corrected", "...", """
            the line with recognition errors fixed. Only change a word when it is very likely \
            misheard: the fix must be read exactly the same (a homophone in different kanji), and fit the context clearly better. \
            When a second recognizer's text is given, it is strong evidence: where the two write the same \
            sound in different kanji, prefer the one that fits the context. \
            Check every word: one line can have several such errors, and a fix found in one place often \
            applies to the same sound elsewhere in the line or the earlier lines, and to the fixes made earlier in the session. \
            Keep everything else exactly as it is: wording, numbers, punctuation and kana/kanji spelling. \
            If unsure, leave the word as it is.
            """))
        }
        if translates(target) {
            fields.append(("translation", "...", "the translation of \(line) alone, with no notes or readings."))
        }
        if gists {
            fields.append(("gist", "...", """
            the least a listener needs in order to grasp \(line) at one glance while listening on, in \
            \(targetName.isEmpty ? "English" : targetName). Notes, not a sentence: at most about 15 Chinese characters or 8 words. \
            Put **double asterisks** around the one or two things that matter most (a number, date, name, "not", the \
            thing decided). Use symbols where they are shorter (1/20 → 1/27, 3件, ↑30%). Keep it recognizable in a word \
            or a mark when it is a proposal, a question, a condition or a doubt, and never lose a negation. \
            What someone wants or suggests (〜したいと思います, 〜はどうでしょうか) is a proposal, not decided: begin it with \
            the word for a proposal in the language of the gist (提议： in Chinese, Proposal: in English). Asking \
            someone to do something (〜していただけますか) is a request, not a proposal: end it with a question mark. Only what \
            this line says, with a subject from the earlier lines if it can't be understood without. No remarks about \
            the speaker or the captions, or that a sentence is unfinished. "" when the line has nothing to grasp: \
            greetings, thanks, fillers, listening sounds, a scrap of a sentence.
            """))
        }
        if readings {
            fields.append(("reading", "...", """
            \(line) as it was spoken, in hiragana. Replace only the kanji, together with any digits written \
            next to them, by how they were read (2月1日 → にがつついたち, 3分の2 → さんぶんのに); keep kana, \
            Latin letters, other digits and punctuation exactly as written. Choose each reading from the context, \
            as a native speaker would read the sentence aloud: counters and dates (1日 ついたち or いちにち, 3階 さんがい), \
            words with several readings (方 かた or ほう, 抱く だく or いだく, 人気 にんき or ひとけ, 上手 じょうず or かみて), \
            and names (from the terms above or the earlier lines). Keep the readings used earlier in the session for the \
            same words unless the context clearly differs. A dictionary's reading of each kanji word in the line \
            (as heard) is given. Most are right: check each one in context and change only those that are wrong, \
            typically numbers with counters and dates, words with several readings, and names. Don't change a reading that is right.
            """))
        }
        let tasks = [corrects ? "correct" : nil, translates(target) ? "translate" : nil, gists ? "condense" : nil, readings ? "read out" : nil]
            .compactMap { $0 }
        let taskList = tasks.count > 1 ? tasks.dropLast().joined(separator: ", ") + " and " + tasks.last! : tasks[0]
        let into = translates(target) ? " (translating into \(targetName))" : ""
        let numbered = fields.enumerated().map { "\($0.offset + 1). \"\($0.element.name)\": \($0.element.description)" }
        let json = "{" + fields.map { "\"\($0.name)\": \"\($0.value)\"" }.joined(separator: ", ") + "}"
        return """
        You \(taskList) live speech captions in \(sourceName)\(into).
        \(asr)
        Use the earlier lines for context (topic, who is speaking, names). For the new line, give:
        \(numbered.joined(separator: "\n"))
        Reply with JSON only: \(json)\(terms)
        """
    }

    private static func translates(_ target: String?) -> Bool { target != nil }

    /// Corrects, translates and/or reads `text`. The line goes into the context of the next requests
    /// even when this one fails (as heard), so the context stays in step with the captions.
    ///
    /// `otherHearing` is another recognizer's text for about the same audio (Apple's, when the preview
    /// runs). With `corrects`, it's sent along when it differs from `text`.
    func process(_ text: String, otherHearing: String = "") async throws -> Reply {
        let reply: Reply
        do {
            reply = try await request(text, otherHearing: otherHearing)
        } catch {
            remember(text, translation: nil)
            throw error
        }
        remember(reply, for: text)
        return reply
    }

    /// Adds a reply to the context: the line and its translation, the words it fixed, and the
    /// readings it chose that the dictionary would have got differently.
    func remember(_ reply: Reply, for text: String) {
        remember(reply.corrected ?? text, translation: reply.translation)
        if let corrected = reply.corrected {
            for fix in Self.fixes(from: text, to: corrected) {
                sessionFixes.removeAll { $0.heard == fix.heard }
                sessionFixes.append(fix)
            }
            if sessionFixes.count > Self.sessionMemory { sessionFixes.removeFirst(sessionFixes.count - Self.sessionMemory) }
        }
        if let reading = reply.reading {
            // Words of two or more kanji (names, mostly), without numbers, that the model read otherwise
            // than the dictionary did in the same line
            for (word, read) in reading.changedFromDictionary {
                let kanji = word.unicodeScalars.filter(JapaneseReading.isKanji).count
                // Numbers (一九九五年, 十八歳) are read from the line itself; a name may have one kanji numeral (一輝)
                let hasDigits = word.unicodeScalars.contains { (0x30...0x39).contains($0.value) || (0xFF10...0xFF19).contains($0.value) }
                let numerals = word.filter { "〇一二三四五六七八九十百千万".contains($0) }.count
                guard kanji >= 2, vocabulary.readings[word] == nil, !hasDigits, numerals < 2 else { continue }
                sessionReadings.removeAll { $0.text == word }
                sessionReadings.append((word, read))
            }
            if sessionReadings.count > Self.sessionMemory { sessionReadings.removeFirst(sessionReadings.count - Self.sessionMemory) }
        }
    }

    private func remember(_ source: String, translation: String?) {
        history.append((source, translation))
        if history.count > Self.contextLines { history.removeFirst() }
    }

    /// The user message for `text`: the earlier lines, what the session settled on, the new line, what
    /// the other recognizer heard, and the dictionary's reading of each kanji word.
    ///
    /// The dictionary's readings go word by word, for the model to check, as jp-reader has the model
    /// pick among dictionary readings. Measured with glm-5.3-flash on `Tests/reading_golden.txt` and
    /// 80 sentences of the read-aloud corpus: with the whole line's reading as a hint the model copied
    /// its mistakes (26/35 golden); with no hint it got 32/35 but misread about 17 ordinary words in
    /// the corpus (罪 つい, 執務室 しむしつ); word by word, 29/35 and about 2. gpt-6-luna: 34/35 and none.
    func userMessage(for text: String, otherHearing: String = "") -> String {
        var user = ""
        if !history.isEmpty {
            user += "Earlier lines, for context only:\n"
            for line in history {
                user += line.source + "\n"
                if let translation = line.translation { user += "→ \(translation)\n" }
            }
            user += "\n"
        }
        if corrects, !sessionFixes.isEmpty {
            user += "Fixes made earlier in this session (the same sound is likely the same word again): "
            user += sessionFixes.map { "\($0.heard)→\($0.meant)" }.joined(separator: "、") + "\n\n"
        }
        if readings, !sessionReadings.isEmpty {
            user += "Readings used earlier in this session: "
            user += sessionReadings.map { "\($0.text)=\($0.reading)" }.joined(separator: "、") + "\n\n"
        }
        user += usesJSON ? "New line:\n\(text)" : "New line to translate:\n\(text)"
        if corrects, Self.differs(otherHearing, from: text) {
            user += "\n\nA second recognizer heard about the same audio (it may cover a little more or less) as:\n\(otherHearing)"
        }
        if readings, let words = Self.dictionaryReadings(of: text, pins: vocabulary.readings) {
            user += "\n\nDictionary readings of its kanji words: \(words)"
        }
        return user
    }

    private func request(_ text: String, otherHearing: String) async throws -> Reply {
        let content = try await chat.reply(
            system: systemPrompt, user: userMessage(for: text, otherHearing: otherHearing),
            json: usesJSON, temperature: usesJSON ? 0 : 0.3
        )
        return try reply(from: content, for: text, otherHearing: otherHearing)
    }

    /// `一輝=かずき、方=ほう…`: the dictionary's reading of each kanji word in `text`, once each, or
    /// nil if the line has no kanji or the dictionary's reading can't be lined up with it.
    nonisolated static func dictionaryReadings(of text: String, pins: [String: String] = [:]) -> String? {
        guard JapaneseReading.hasKanji(text),
              let aligned = AlignedReading(text: text, reading: JapaneseReading.hiragana(text, pins: pins))
        else { return nil }
        var seen = Set<String>()
        let words = aligned.kanjiReadings.filter { seen.insert("\($0.text)=\($0.reading)").inserted }
        return words.isEmpty ? nil : words.map { "\($0.text)=\($0.reading)" }.joined(separator: "、")
    }

    /// Reads the model's answer for `text`, keeping only a correction that sounds the same and a
    /// reading that fits the final line.
    func reply(from content: String, for text: String, otherHearing: String = "") throws -> Reply {
        guard usesJSON else {
            let translation = Self.clean(content)
            return Reply(translation: translation.isEmpty ? nil : translation)
        }
        guard let fields = Self.jsonObject(in: content) else {
            throw CaptionTranslatorError.llmRequest("\(config.model) didn't reply with JSON: \(content.prefix(200))")
        }
        var reply = Reply()
        // The text the reading has to fit: the corrected line if the correction is kept
        var readingFits = true
        if corrects, let corrected = fields["corrected"].map({ Self.clean($0, keepingQuotesOf: text) }), !corrected.isEmpty, corrected != text {
            if Self.soundsAlike(text, corrected, pins: vocabulary.readings) {
                reply.corrected = corrected
                DebugFilters.corrected(text, to: corrected, otherHearing: Self.differs(otherHearing, from: text) ? otherHearing : "")
            } else {
                DebugFilters.correctionRejected(text, corrected)
                // The reading is of the refused correction, not of the line that's shown
                readingFits = false
            }
        }
        reply.translation = fields["translation"].map { Self.clean($0) }.flatMap { $0.isEmpty ? nil : $0 }
        if gists { reply.gist = fields["gist"].map { Self.clean($0) } }
        let line = reply.corrected ?? text
        if readings, readingFits, let reading = fields["reading"].map({ Self.clean($0, keepingQuotesOf: line) }), !reading.isEmpty {
            reply.reading = AlignedReading.checked(reading, of: line, pins: vocabulary.readings)
            if reply.reading == nil { DebugFilters.readingRejected(line, reading) }
        }
        return reply
    }

    /// The words `corrected` changed in `heard`, each widened to the whole run of kanji it's in on
    /// both sides (公地所 → 拘置所, not 公地 → 拘置), so they can be remembered and offered again.
    nonisolated static func fixes(from heard: String, to corrected: String) -> [(heard: String, meant: String)] {
        let old = Array(heard), new = Array(corrected)
        let difference = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }
        func isKanji(_ character: Character) -> Bool { character.unicodeScalars.contains(where: JapaneseReading.isKanji) }
        var result: [(heard: String, meant: String)] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            guard removed.contains(i) || inserted.contains(j) else {
                i += 1
                j += 1
                continue
            }
            var (oldStart, newStart) = (i, j)
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            var (oldEnd, newEnd) = (i, j)
            // Widen to the kanji run around the change; the unchanged characters are the same on both sides
            while oldStart > 0, newStart > 0, !removed.contains(oldStart - 1), isKanji(old[oldStart - 1]) {
                oldStart -= 1
                newStart -= 1
            }
            while oldEnd < old.count, newEnd < new.count, !removed.contains(oldEnd), !inserted.contains(newEnd), isKanji(old[oldEnd]) {
                oldEnd += 1
                newEnd += 1
            }
            let fix = (String(old[oldStart..<oldEnd]), String(new[newStart..<newEnd]))
            if !fix.0.isEmpty, fix.0 != fix.1, JapaneseReading.hasKanji(fix.1),
               !result.contains(where: { $0.heard == fix.0 }) {
                result.append(fix)
            }
        }
        return result
    }

    /// Whether the other recognizer's text is worth sending: present, and not the same once punctuation
    /// and spaces are ignored.
    nonisolated static func differs(_ other: String, from text: String) -> Bool {
        func letters(_ s: String) -> String { String(s.filter { $0.isLetter || $0.isNumber }) }
        let other = letters(other)
        return !other.isEmpty && other != letters(text)
    }

    /// The string fields of the JSON object in `reply`.
    nonisolated static func jsonObject(in reply: String) -> [String: String]? {
        LLMChat.jsonObject(in: reply)?.compactMapValues { $0 as? String }
    }

    /// Whether `corrected` reads the same as `heard`: a correction may swap the kanji of a misheard
    /// word (構成 → 更生, both こうせい), but not change what was said. Even a one-sound difference is
    /// refused, because that's how the model "fixes" a correct word into a plausible wrong one
    /// (公正 → 公平). Compared as hiragana, ignoring punctuation and spaces. With pinned readings, it's
    /// enough that the two agree with the pins or without them: Whisper may write a name in other kanji
    /// (和樹 for 一輝, both かずき), and the dictionary reads the pinned spelling wrong (一輝 いっき).
    nonisolated static func soundsAlike(_ heard: String, _ corrected: String, pins: [String: String] = [:]) -> Bool {
        func sounds(_ text: String, _ pins: [String: String]) -> String {
            String(JapaneseReading.hiragana(text, pins: pins).filter { $0.isLetter || $0.isNumber })
        }
        if sounds(heard, [:]) == sounds(corrected, [:]) { return true }
        return !pins.isEmpty && sounds(heard, pins) == sounds(corrected, pins)
    }

    /// The reply without any reasoning block, surrounding whitespace or quotes the model put around
    /// the whole of it, unless `line` was quoted the same way (a corrected 「そうか」 keeps its brackets).
    nonisolated static func clean(_ reply: String, keepingQuotesOf line: String = "") -> String {
        var text = reply
        if let end = text.range(of: "</think>") {
            text = String(text[end.upperBound...])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close) in [("\"", "\""), ("“", "”"), ("「", "」")]
        where text.count > 2 && text.hasPrefix(open) && text.hasSuffix(close) && !(quoted.hasPrefix(open) && quoted.hasSuffix(close)) {
            let inner = text.dropFirst().dropLast()
            // Only quotes around the whole reply, not a line that starts and ends with two different quotes
            if !inner.contains(open), !inner.contains(close) { text = String(inner) }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - LLMChat

/// Sends chat requests to the OpenAI-compatible API in `config`.
struct LLMChat {
    let config: LLMTranslator.Config
    /// OpenCode Go routes requests by session and refuses ones without it.
    private let sessionID = UUID().uuidString
    private let urlSession: URLSession

    init(config: LLMTranslator.Config, timeout: TimeInterval) {
        self.config = config
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        urlSession = URLSession(configuration: configuration)
    }

    /// The model's answer to `user`. With `json`, the model is held to a JSON object.
    func reply(system: String, user: String, json: Bool, temperature: Double) async throws -> String {
        var body: [String: Any] = [
            "model": config.model,
            "stream": false,
            "temperature": temperature,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        if json {
            body["response_format"] = ["type": "json_object"]
        }
        if config.reasoningEffort != "default" {
            body["reasoning_effort"] = config.reasoningEffort
        }

        var request = URLRequest(url: config.baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("yap", forHTTPHeaderField: "User-Agent")
        request.setValue(sessionID, forHTTPHeaderField: "x-opencode-session")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = String(decoding: data.prefix(300), as: UTF8.self)
            throw CaptionTranslatorError.llmRequest("HTTP \(status) from \(config.model): \(detail)")
        }
        return try JSONDecoder().decode(ChatReply.self, from: data).choices.first?.message.content ?? ""
    }

    /// The JSON object in `reply`, which may be wrapped in a code fence or a reasoning block.
    static func jsonObject(in reply: String) -> [String: Any]? {
        var text = reply
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[open...close].utf8)) as? [String: Any]
    }

    private struct ChatReply: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
        }
        let choices: [Choice]
    }
}

// MARK: - DotEnv

/// `KEY=value` settings from the environment and `.env` files. The environment wins, then `.env` in
/// the current directory, then `~/.config/yap/.env`. Empty values are skipped, so a blank line in the
/// file doesn't hide a value from somewhere else.
enum DotEnv {
    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let files = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".env"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/yap/.env"),
        ]
        var values: [String: String] = [:]
        for file in files.reversed() {
            guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
            values.merge(parse(contents)) { _, new in new }
        }
        values.merge(environment.filter { !$0.value.isEmpty }) { _, new in new }
        return values
    }

    static func parse(_ contents: String) -> [String: String] {
        var values: [String: String] = [:]
        for raw in contents.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "\"" || quote == "'",
               let close = value.dropFirst().firstIndex(of: quote) {
                // A quoted value ends at its closing quote; anything after it (a comment) is dropped
                value = String(value[value.index(after: value.startIndex)..<close])
            } else if let comment = value.range(of: " #") {
                value = value[..<comment.lowerBound].trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty, !value.isEmpty { values[key] = value }
        }
        return values
    }
}
