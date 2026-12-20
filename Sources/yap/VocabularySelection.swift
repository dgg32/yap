import Foundation
import NaturalLanguage

// MARK: - VocabularySelection

/// Picks the `--vocabulary` terms to prompt Whisper with for one utterance: those Apple's transcriber
/// heard in it, by spelling or by sound.
///
/// Every prompt token is a decoder step on every decode, so the whole list made each line slower
/// (BUG.md, round 8: the median line delay went from 0.96 s to 1.8 s with a 62-token list, 2.5 s with
/// 160 tokens) and steered lines that mention none of its terms. Apple's transcriber is given the whole
/// list as contextual strings, so it tends to spell the names it hears right; when it doesn't, it
/// usually gets the sound right (のぎ for 乃木), which is what is matched here.
struct VocabularySelection {
    /// The terms with their readings in hiragana, in the order of the list.
    private let terms: [(term: String, reading: String)]
    private let pins: [String: String]

    init(_ vocabulary: Vocabulary) {
        pins = vocabulary.readings
        terms = vocabulary.terms.map { term in
            (term, Self.reading(of: term, pins: vocabulary.readings))
        }
    }

    static func reading(of text: String, pins: [String: String] = [:]) -> String {
        JapaneseReading.foldKatakana(JapaneseReading.hiragana(text, pins: pins))
            .filter { !$0.isPunctuation && !$0.isWhitespace && !$0.isSymbol }
    }

    /// The terms written in `heard`, or heard by sound: a reading of three kana or more anywhere in its
    /// reading, a two-kana one only as the reading of a word written in kanji or katakana. Two kana
    /// turn up inside everyday words (アリ in ありません, はら in はらはら); a name heard as another
    /// spelling of itself (野木 for 乃木) is a word of its own.
    func terms(heardIn heard: String) -> [String] {
        guard !heard.isEmpty else { return [] }
        let sound = Self.reading(of: heard, pins: pins)
        lazy var wordSounds = Set(Self.words(in: heard)
            .filter { !$0.unicodeScalars.allSatisfy { (0x3041...0x309F).contains($0.value) } }
            .map { Self.reading(of: $0, pins: pins) })
        return terms.filter { term, reading in
            if heard.contains(term) { return true }
            if reading.count >= 3 { return sound.contains(reading) }
            return reading.count == 2 && wordSounds.contains(reading)
        }.map(\.term)
    }

    private static func words(in text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.setLanguage(.japanese)
        return tokenizer.tokens(for: text.startIndex..<text.endIndex).map { String(text[$0]) }
    }
}

extension VocabularySelection {
    static let debugEnabled = ProcessInfo.processInfo.environment["YAP_DEBUG_VOCABULARY"] == "1"

    /// With YAP_DEBUG_VOCABULARY=1, logs the terms chosen for each decode and what Apple heard.
    static func debug(_ chosen: [String], heard: String) {
        guard debugEnabled else { return }
        FileHandle.standardError.write(Data("[vocabulary] \(chosen.joined(separator: "、")) ← 「\(heard)」\n".utf8))
    }
}
