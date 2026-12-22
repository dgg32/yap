import Foundation

// MARK: - MeetingPrep

/// What the reader pastes in before a meeting: agenda, attendees, slide text. It goes to the LLM as
/// background, and names and terms can be picked from it for the vocabulary, which also steers Whisper.
enum MeetingPrep {
    /// How much of it goes with the assistant's requests, in characters.
    static let limit = 6000
    /// Each line's request is sent every few seconds and has to be quick, so it gets less.
    static let lineLimit = 2000
    static let maxTerms = 20

    /// The part of a system prompt that gives it as background, or "" without any.
    static func prompt(_ text: String, limit: Int) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        return """

        Material the reader prepared for this conversation. Use it only to recognize names, terms and topics; it has \
        not been said, so never report anything from it as said:
        <material>
        \(text.prefix(limit))
        </material>
        """
    }

    /// Names and terms in `text` worth adding to the vocabulary, as lines of the vocabulary file.
    static func terms(in text: String, config: LLMTranslator.Config) async throws -> [String] {
        let system = """
        From the material for a meeting held in Japanese, pick at most \(maxTerms) names and terms that speech recognition \
        would likely get wrong and that will likely be said: people, companies, products, projects, abbreviations, \
        technical terms. Leave out ordinary words. Write each as it would be written in Japanese captions, most important \
        first. Only when the material itself gives the reading of a name in kanji, add it in hiragana after "=" (一輝=かずき); \
        the reading must cover the whole term, so with the reading of a first name alone, list the first name by itself.
        Reply with JSON only: {"terms": ["...", "..."]}
        """
        let content = try await LLMChat(config: config, timeout: 30)
            .reply(system: system, user: String(text.prefix(limit)), json: true, temperature: 0)
        return try terms(from: content)
    }

    static func terms(from content: String) throws -> [String] {
        guard let terms = LLMChat.jsonObject(in: content)?["terms"] as? [Any] else {
            throw CaptionTranslatorError.llmRequest("it didn't reply with a list of terms.")
        }
        var seen = Set<String>()
        return Array(terms.compactMap { $0 as? String }
            .map { $0.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && seen.insert($0).inserted }
            .prefix(maxTerms))
    }
}
