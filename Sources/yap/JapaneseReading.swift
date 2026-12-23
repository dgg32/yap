import Foundation

// MARK: - JapaneseReading

/// The reading of Japanese text in hiragana, from macOS's own Japanese word segmentation. Only words
/// containing kanji are converted; kana, Latin letters, digits and punctuation are kept as written.
/// Names, numbers with counters and words read by context can come out wrong (一輝 as いっき rather
/// than かずき, 1日 as 1か, 人気のない as にんきのない). Pinned readings (from `--vocabulary`) win
/// over the tokenizer, and with an LLM the line's reading comes from the model (`AlignedReading`).
enum JapaneseReading {
    /// The reading of `text`. `pins` maps terms to their reading in hiragana; the longest pinned term
    /// at each position is read as pinned, and the rest goes to the tokenizer.
    static func hiragana(_ text: String, pins: [String: String] = [:]) -> String {
        words(text, pins: pins).map(\.reading).joined()
    }

    /// `text` cut into words, each with its reading, as `hiragana` reads it.
    static func words(_ text: String, pins: [String: String] = [:]) -> [(text: String, reading: String)] {
        guard !pins.isEmpty else { return tokenized(text) }
        let terms = pins.keys.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        var result: [(text: String, reading: String)] = []
        var plain = ""
        var rest = Substring(text)
        while !rest.isEmpty {
            if let term = terms.first(where: { rest.hasPrefix($0) }), let reading = pins[term] {
                result += tokenized(plain) + [(term, reading)]
                plain = ""
                rest = rest.dropFirst(term.count)
            } else {
                plain.append(rest.removeFirst())
            }
        }
        return result + tokenized(plain)
    }

    private static func tokenized(_ text: String) -> [(text: String, reading: String)] {
        guard !text.isEmpty else { return [] }
        let string = text as NSString
        let tokenizer = CFStringTokenizerCreate(
            nil,
            string,
            CFRange(location: 0, length: string.length),
            kCFStringTokenizerUnitWordBoundary,
            Locale(identifier: "ja") as CFLocale
        )
        var result: [(text: String, reading: String)] = []
        func keep(_ text: String) {
            if !text.isEmpty { result.append((text, text)) }
        }
        var position = 0
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            keep(string.substring(with: NSRange(location: position, length: range.location - position)))
            let word = string.substring(with: NSRange(location: range.location, length: range.length))
            // The tokenizer gives readings in romaji; turn them back into kana
            if hasKanji(word),
               let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String {
                let reading = NSMutableString(string: latin)
                CFStringTransform(reading, nil, kCFStringTransformLatinHiragana, false)
                result.append((word, reading as String))
            } else {
                keep(word)
            }
            position = range.location + range.length
        }
        keep(string.substring(from: position))
        return result
    }

    /// True when `text` contains kanji (including 々), so its reading differs from how it's written.
    /// 〇 alone doesn't count: the tokenizer would spell it from its romaji, "ring" (りんぐ).
    static func hasKanji(_ text: String) -> Bool {
        text.unicodeScalars.contains { isKanji($0) && $0.value != 0x3007 }
    }

    /// Kanji, and the marks written among them that only a reading can spell out (々, 〆, 〇, ヶ).
    static func isKanji(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3005, 0x3006, 0x3007, 0x30F6, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFD:
            true
        default:
            false
        }
    }

    /// `text` with katakana turned into hiragana (ー and other marks are kept).
    static func foldKatakana(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            (0x30A1...0x30F5).contains($0.value) ? Unicode.Scalar($0.value - 0x60)! : $0
        }))
    }

    /// Whether `text` is a usable reading: hiragana (or katakana) only, with the long-vowel mark.
    static func isKana(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { (0x3041...0x3096).contains($0.value) || (0x309D...0x30FA).contains($0.value) || $0.value == 0x30FC }
    }
}

// MARK: - AlignedReading

/// A line's reading split into pieces that line up with the line: each run of kanji (with any digits
/// next to it, which belong to its reading: 2月1日 にがつついたち) next to its reading, and every
/// other character next to itself. Made from a reading the LLM chose, and checked against the line
/// on the way in, as jp-reader does with the AI's picks: a reading that changes anything but the
/// kanji is refused, so the model can't rewrite the line under cover of reading it. What can't be
/// caught is kana added inside a kanji run's own reading (東京 → とうきょうです), which looks like a
/// long reading; a length bound limits it.
///
/// Where a reading could be split more than one way (寺脇や崎山が: てらわき・さきやま, or
/// てらわきやさき・ま), each run takes the dictionary's reading if that fits, and otherwise as little
/// as it can. The split matters: the session remembers readings per word, and a wrong split taught
/// the model 崎山=ま.
struct AlignedReading: Equatable {
    struct Piece: Equatable {
        var text: String
        var reading: String
        /// A run of kanji (and digits), whose reading the model chose.
        var isKanji: Bool
        /// The dictionary's reading of this run in the same line, when the reading was checked against it.
        var dictionary: String?
    }

    let pieces: [Piece]

    var text: String { pieces.map(\.text).joined() }
    var reading: String { pieces.map(\.reading).joined() }

    /// `reading` (the LLM's) lined up with `text` and with the dictionary's reading of it, or nil if it
    /// isn't a reading of `text`.
    static func checked(_ reading: String, of text: String, pins: [String: String] = [:]) -> AlignedReading? {
        AlignedReading(text: text, reading: reading, guide: dictionary(of: text, pins: pins)?.kanjiReadings.map(\.reading))
    }

    /// The dictionary's reading of `text`, lined up with it word by word. Over a whole line the split
    /// can go wrong: 確認に少し has two に in its reading, and became 確認=かく, 少=んにすこ.
    static func dictionary(of text: String, pins: [String: String] = [:]) -> AlignedReading? {
        let words = JapaneseReading.words(text, pins: pins)
        let reading = words.map(\.reading).joined()
        guard let line = AlignedReading(text: text, reading: reading) else { return nil }
        var split: [(offset: Int, reading: String)] = []
        var offset = 0
        for word in words {
            guard let aligned = AlignedReading(text: word.text, reading: word.reading) else { return line }
            for piece in aligned.pieces {
                split.append((offset, piece.reading))
                offset += piece.text.count
            }
        }
        // A run of the line can span words (健康保険証)
        var guide: [String] = []
        var start = 0
        for piece in line.pieces {
            let end = start + piece.text.count
            if piece.isKanji {
                guide.append(split.filter { (start ..< end).contains($0.offset) }.map(\.reading).joined())
            }
            start = end
        }
        return AlignedReading(text: text, reading: reading, guide: guide) ?? line
    }

    /// Lines up `reading` with `text`, or nil if `reading` isn't a reading of it: everything outside
    /// the kanji runs has to be kept (katakana may become hiragana; punctuation and spaces may be
    /// dropped or added), and each kanji run must be read in a plausible amount of hiragana.
    /// `guide` is the dictionary's reading of each kanji run, in order, tried first for each run.
    init?(text: String, reading: String, guide: [String]? = nil) {
        // Runs of kanji and digits (with separators inside numbers: 3,000円) are read as a whole when
        // they contain a kanji, since the digits belong to the number the kanji count (3分, 1ヶ月).
        // Every other character, and digits that touch no kanji, are kept as written.
        let characters = Array(text)
        var split: [(text: String, kind: Kind)] = []
        var index = 0
        while index < characters.count {
            var end = index
            while end < characters.count {
                let character = characters[end]
                let kind = Kind(character)
                let inNumber = Self.isNumberSeparator(character) && end > index && Self.isDigit(characters[end - 1])
                    && end + 1 < characters.count && Self.isDigit(characters[end + 1])
                guard kind == .kanji || kind == .digits || inNumber else { break }
                end += 1
            }
            let run = characters[index..<end]
            if run.contains(where: { Kind($0) == .kanji }) {
                split.append((String(run), .kanji))
                index = end
            } else {
                split.append((String(characters[index]), Kind(characters[index])))
                index += 1
            }
        }

        let kanjiRuns = split.filter { $0.kind == .kanji }.count
        let guide = guide?.count == kanjiRuns ? guide : nil
        var run = 0
        var pattern = "^\\s*"
        for part in split {
            switch part.kind {
            case .kanji:
                let known = guide.map { NSRegularExpression.escapedPattern(for: $0[run]) + "|" } ?? ""
                // The length bounds checked below, in the pattern too, so a run that would be read too
                // short is matched again with a longer reading rather than failing the whole line:
                // 黄色い絨毯 would otherwise take 黄色=き, the い of きいろ as the い, and fail
                let kanjiCount = part.text.unicodeScalars.filter(JapaneseReading.isKanji).count
                let digitCount = part.text.filter(Self.isDigit).count
                let fewest = digitCount > 0 ? 1 : kanjiCount
                pattern += "(" + known + "[ぁ-ゖゝゞー0-9０-９,，.．]{\(fewest),\(kanjiCount * 6 + digitCount * 5)}?)"
                run += 1
            case .space:
                pattern += "(\\s*)"
            case .punctuation:
                pattern += "(" + NSRegularExpression.escapedPattern(for: part.text) + ")?"
            case .kana:
                let hiragana = JapaneseReading.foldKatakana(part.text)
                let options = Set([part.text, hiragana]).map(NSRegularExpression.escapedPattern(for:)).sorted().joined(separator: "|")
                pattern += "(" + options + ")"
            case .digits:
                // A digit on its own may be kept or read out (3分の2 → さんぶんのに)
                pattern += "(" + NSRegularExpression.escapedPattern(for: part.text) + "|[ぁ-ゖー]+)"
            case .other:
                pattern += "(" + NSRegularExpression.escapedPattern(for: part.text) + ")"
            }
            pattern += "\\s*"
        }
        pattern += "$"

        let trimmed = reading.trimmingCharacters(in: .whitespacesAndNewlines)
        let string = trimmed as NSString
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: string.length))
        else { return nil }

        var pieces: [Piece] = []
        run = 0
        for (index, part) in split.enumerated() {
            let range = match.range(at: index + 1)
            let matched = range.location == NSNotFound ? "" : string.substring(with: range)
            if part.kind == .kanji {
                let kanjiCount = part.text.unicodeScalars.filter(JapaneseReading.isKanji).count
                let digitCount = part.text.filter(Self.isDigit).count
                // A kanji is read in at most ~5 kana (承る うけたまわ), a digit in about 4 (じゅう, ひゃく),
                // and a run in at least one kana per kanji (崎山 is never ま)
                let kana = matched.filter { JapaneseReading.isKana(String($0)) }.count
                guard kanjiCount > 0, matched.count <= kanjiCount * 6 + digitCount * 5,
                      kana > 0, digitCount > 0 || kana >= kanjiCount
                else { return nil }
            }
            let dictionary = part.kind == .kanji ? guide?[run] : nil
            if part.kind == .kanji { run += 1 }
            pieces.append(Piece(text: part.text, reading: matched, isKanji: part.kind == .kanji, dictionary: dictionary))
        }
        self.pieces = pieces
    }

    /// The reading of the characters `range` of the line (character offsets). A kanji run belongs to
    /// the range its first character is in, so cues cut inside a word still share out the whole reading.
    func reading(ofCharacters range: Range<Int>) -> String {
        var offset = 0
        var result = ""
        for piece in pieces {
            if range.contains(offset) { result += piece.reading }
            offset += piece.text.count
        }
        return result
    }

    /// The kanji runs the model read otherwise than the dictionary did in the same line, in order.
    var changedFromDictionary: [(text: String, reading: String)] {
        pieces.filter { $0.isKanji && $0.dictionary != nil && $0.dictionary != $0.reading }.map { ($0.text, $0.reading) }
    }

    /// The kanji runs and how the model read them, in order.
    var kanjiReadings: [(text: String, reading: String)] {
        pieces.filter(\.isKanji).map { ($0.text, $0.reading) }
    }

    private enum Kind: Equatable {
        case kanji, digits, kana, space, punctuation, other

        init(_ character: Character) {
            if character.unicodeScalars.contains(where: JapaneseReading.isKanji) {
                self = .kanji
            } else if AlignedReading.isDigit(character) {
                self = .digits
            } else if character.isWhitespace {
                self = .space
            } else if character.isPunctuation || character.isSymbol, character != "ー" {
                self = .punctuation
            } else if JapaneseReading.isKana(String(character)) {
                self = .kana
            } else {
                self = .other
            }
        }
    }

    private static func isDigit(_ character: Character) -> Bool {
        character.isASCII ? character.isNumber : ("０"..."９").contains(character)
    }

    private static func isNumberSeparator(_ character: Character) -> Bool {
        ",，.．".contains(character)
    }
}

// MARK: - Vocabulary

/// The `--vocabulary` file: one term per line, optionally with its reading after `=` (一輝=かずき).
/// The terms bias the recognizers and go to the LLM; a reading pins how the term is read, the way
/// jp-reader's 📌 pins fix a character's name: in `--reading`, in the check that keeps `--correct`
/// to homophones, and as a reading the LLM is told to keep.
struct Vocabulary: Equatable {
    var terms: [String] = []
    /// Term → reading in hiragana.
    var readings: [String: String] = [:]

    init(terms: [String] = [], readings: [String: String] = [:]) {
        self.terms = terms
        self.readings = readings
    }

    /// Parses the file's contents. Lines starting with # are comments. A reading that isn't kana is
    /// ignored (the term is still used); katakana readings are turned into hiragana.
    init(parsing contents: String) {
        for raw in contents.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let separator = line.firstIndex(where: { $0 == "=" || $0 == "＝" }) else {
                terms.append(line)
                continue
            }
            let term = line[..<separator].trimmingCharacters(in: .whitespaces)
            let reading = JapaneseReading.foldKatakana(line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces))
            guard !term.isEmpty else { continue }
            terms.append(term)
            if JapaneseReading.isKana(reading) { readings[term] = reading }
        }
    }
}
