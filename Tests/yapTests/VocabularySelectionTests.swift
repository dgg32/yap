import Testing
@testable import yap

@Suite struct VocabularySelectionTests {
    let selection = VocabularySelection(Vocabulary(parsing: """
    乃木=のぎ
    丸菱商事=まるびししょうじ
    テント
    別班=べっぱん
    原=はら
    アリ
    """))

    @Test func termWrittenTheSameIsChosen() {
        #expect(selection.terms(heardIn: "乃木さん、テントの件です") == ["乃木", "テント"])
    }

    /// Apple often hears the sound of a name but spells it otherwise; the sound is what counts.
    @Test func termHeardBySoundIsChosen() {
        #expect(selection.terms(heardIn: "野木さん") == ["乃木"])
        #expect(selection.terms(heardIn: "丸びし商事です") == ["丸菱商事"])
        #expect(selection.terms(heardIn: "べっぱんが動いた") == ["別班"])
        #expect(selection.terms(heardIn: "てんとだ") == ["テント"])
    }

    /// V4: two kana are matched only as a word of their own written in kanji or katakana.
    @Test func shortReadingIsNotFoundInsideOtherWords() {
        #expect(selection.terms(heardIn: "申し訳ありませんが").isEmpty)
        #expect(selection.terms(heardIn: "はらはらする").isEmpty)
        #expect(selection.terms(heardIn: "ハラさんが来た") == ["原"])
        #expect(selection.terms(heardIn: "アリさんが来た") == ["アリ"])
    }

    @Test func nothingHeardChoosesNothing() {
        #expect(selection.terms(heardIn: "").isEmpty)
        #expect(selection.terms(heardIn: "ありがとうございます").isEmpty)
    }

    /// A term's reading must be in the order of the list, whatever order it was heard in.
    @Test func termsKeepTheirListOrder() {
        #expect(selection.terms(heardIn: "テントと乃木") == ["乃木", "テント"])
    }
}
