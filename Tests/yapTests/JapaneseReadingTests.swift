import Foundation
import Testing
@testable import yap

@Suite struct JapaneseReadingTests {
    @Test func kanjiBecomeHiragana() {
        #expect(JapaneseReading.hiragana("原因は東京の本社です。") == "げんいんはとうきょうのほんしゃです。")
    }

    @Test func kanaLettersAndDigitsAreKept() {
        #expect(JapaneseReading.hiragana("OK、じゃあ3時にダメージを確認。") == "OK、じゃあ3じにダメージをかくにん。")
    }

    @Test func onlyTextWithKanjiHasAReading() {
        #expect(JapaneseReading.hasKanji("人々"))
        #expect(!JapaneseReading.hasKanji("クビにならないみたいです"))
    }

    // MARK: Pinned readings

    @Test func pinnedReadingWinsOverTheDictionary() {
        #expect(JapaneseReading.hiragana("一輝が来た") == "いっきがきた")
        #expect(JapaneseReading.hiragana("一輝が来た", pins: ["一輝": "かずき"]) == "かずきがきた")
    }

    @Test func longestPinWins() {
        let pins = ["円": "まどか", "円卓": "えんたく"]
        #expect(JapaneseReading.hiragana("円は円卓に着いた", pins: pins) == "まどかはえんたくについた")
    }

    // MARK: Aligned readings

    @Test func readingLinesUpWithKanjiRuns() throws {
        let aligned = try #require(AlignedReading(text: "派遣の方が来た。", reading: "はけんのかたがきた。"))
        #expect(aligned.kanjiReadings.map(\.text) == ["派遣", "方", "来"])
        #expect(aligned.kanjiReadings.map(\.reading) == ["はけん", "かた", "き"])
        #expect(aligned.text == "派遣の方が来た。")
    }

    @Test func digitsNextToKanjiAreReadWithThem() throws {
        let aligned = try #require(AlignedReading(text: "2月1日に3,000円", reading: "にがつついたちにさんぜんえん"))
        #expect(aligned.kanjiReadings.map(\.text) == ["2月1日", "3,000円"])
        // Digits may also be kept as written
        #expect(AlignedReading(text: "2月1日に", reading: "2がつ1にちに") != nil)
        // and a digit on its own may be read out
        #expect(AlignedReading(text: "3分の2", reading: "さんぶんのに")?.reading == "さんぶんのに")
    }

    @Test func punctuationAndSpacesMayBeDroppedAndKatakanaFolded() {
        #expect(AlignedReading(text: "OK、ダメージを確認。", reading: "OKだめーじをかくにん") != nil)
        #expect(AlignedReading(text: "OK、ダメージを確認。", reading: "ok、ダメージを かくにん。") != nil)
    }

    @Test func readingThatChangesTheLineIsRefused() {
        // A kana word changed (the model "corrected" while reading)
        #expect(AlignedReading(text: "行くよ", reading: "いくね") == nil)
        // Latin text changed
        #expect(AlignedReading(text: "OKです", reading: "おーけーです") == nil)
        // Kanji left unread, or read in katakana or romaji
        #expect(AlignedReading(text: "東京", reading: "東京") == nil)
        #expect(AlignedReading(text: "東京", reading: "トウキョウ") == nil)
        #expect(AlignedReading(text: "東京", reading: "tokyo") == nil)
        // Text added after the last kana (kana padded onto a kanji run's own reading can't be told
        // apart from a long reading; only the length bound limits it)
        #expect(AlignedReading(text: "東京へ", reading: "とうきょうへです") == nil)
        // Far too long for one kanji
        #expect(AlignedReading(text: "円", reading: "えんえんえんえんえんえんえん") == nil)
    }

    @Test func ambiguousSplitFollowsTheDictionary() throws {
        let checked = try #require(AlignedReading.checked("てらわきやさきやまがきけば", of: "寺脇や崎山が聞けば"))
        #expect(checked.kanjiReadings.map(\.reading) == ["てらわき", "さきやま", "き"])
        #expect(checked.changedFromDictionary.isEmpty)
        // Where the model differs, the run takes as little as fits
        let name = try #require(AlignedReading.checked("まどかはちいさくたんそくした", of: "円は小さく嘆息した"))
        #expect(name.changedFromDictionary.map(\.reading) == ["まどか"])
        // Fewer kana than kanji is no reading
        #expect(AlignedReading(text: "崎山さん", reading: "まさん") == nil)
        #expect(AlignedReading(text: "一九五〇年", reading: "せんきゅうひゃくごじゅうねん") != nil)
    }

    @Test func kanaInsideAReadingIsNotTakenForAParticle() throws {
        let text = "確認に少しお時間をいただけますか。", reading = "かくにんにすこしおじかんをいただけますか。"
        let expected = ["かくにん", "すこ", "じかん"]
        #expect(try #require(AlignedReading.checked(reading, of: text)).kanjiReadings.map(\.reading) == expected)
        #expect(try #require(AlignedReading.dictionary(of: text)).kanjiReadings.map(\.reading) == expected)
        // A run made of several words
        let long = try #require(AlignedReading.dictionary(of: "健康保険証の確認に行く"))
        #expect(long.kanjiReadings.map(\.reading) == ["けんこうほけんしょう", "かくにん", "い"])
    }

    @Test func cueGetsTheReadingOfItsCharacters() throws {
        let aligned = try #require(AlignedReading(text: "派遣の方が来た。", reading: "はけんのかたがきた。"))
        #expect(aligned.reading(ofCharacters: 0..<3) == "はけんの")
        #expect(aligned.reading(ofCharacters: 3..<8) == "かたがきた。")
        // A cut inside a kanji run gives the run's reading to the cue it starts in
        #expect(aligned.reading(ofCharacters: 0..<1) == "はけん")
        #expect(aligned.reading(ofCharacters: 1..<3) == "の")
    }

    // MARK: Vocabulary

    @Test func vocabularyReadsTermsAndPinnedReadings() {
        let vocabulary = Vocabulary(parsing: """
        # names
        聖闘士
        一輝=かずき
        円 ＝ マドカ
        城戸=Kido
        =かずき
        """)
        #expect(vocabulary.terms == ["聖闘士", "一輝", "円", "城戸"])
        #expect(vocabulary.readings == ["一輝": "かずき", "円": "まどか"])
    }
}

// MARK: - Corpus

/// jp-reader's lesson: diff readings over a whole corpus after every change, because it catches what
/// unit tests miss. This compares the dictionary readings of every original passage in
/// `Tests/readings.txt` with `Tests/reading_snapshot.txt`. When a change is intended, regenerate the
/// snapshot with `YAP_UPDATE_SNAPSHOT=1 swift test --filter CorpusReadingTests` and review its diff.
@Suite struct CorpusReadingTests {
    static let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    @Test func readingsMatchTheSnapshot() throws {
        let corpus = try String(contentsOf: Self.tests.appendingPathComponent("readings.txt"), encoding: .utf8)
        let lines = ReadingCheck.lines(in: corpus)
        #expect(lines.count >= 30)
        let current = lines.map { "\($0.text)\t\(JapaneseReading.hiragana($0.text))" }.joined(separator: "\n") + "\n"
        let snapshot = Self.tests.appendingPathComponent("reading_snapshot.txt")
        if ProcessInfo.processInfo.environment["YAP_UPDATE_SNAPSHOT"] == "1" {
            try current.write(to: snapshot, atomically: true, encoding: .utf8)
            return
        }
        let saved = try String(contentsOf: snapshot, encoding: .utf8)
        let changed = zip(saved.split(separator: "\n"), current.split(separator: "\n")).filter { $0 != $1 }
        // Show only around the first difference of each changed line: a passage can be a paragraph long
        func excerpt(_ old: Substring, _ new: Substring) -> String {
            let old = Array(old.split(separator: "\t").last ?? ""), new = Array(new.split(separator: "\t").last ?? "")
            let start = zip(old, new).prefix { $0 == $1 }.count
            let window = { (s: [Character]) in String(s[max(0, start - 15)..<min(s.count, start + 25)]) }
            return "- …\(window(old))…\n+ …\(window(new))…"
        }
        #expect(changed.isEmpty && saved == current, """
        \(changed.count) readings changed; if intended, run YAP_UPDATE_SNAPSHOT=1 swift test --filter CorpusReadingTests and review the diff:
        \(changed.prefix(10).map(excerpt).joined(separator: "\n"))
        """)
    }

    @Test func corpusFileIsReadForItsOriginalsOnly() {
        let lines = ReadingCheck.lines(in: """
        # comment
        === a
        --- original
        東京に行く
        --- yap listen --engine whisper
        東京に行く
        === b
        --- original
        2月1日\tにがつついたち
        """)
        #expect(lines.map(\.text) == ["東京に行く", "2月1日"])
        #expect(lines.map(\.expected) == [nil, "にがつついたち"])
    }

    @Test func goldenFileParses() throws {
        let golden = try String(contentsOf: Self.tests.appendingPathComponent("reading_golden.txt"), encoding: .utf8)
        let lines = ReadingCheck.lines(in: golden)
        #expect(lines.count >= 30)
        #expect(lines.allSatisfy { $0.expected.map(JapaneseReading.isKana) == true })
    }
}
