import CoreMedia
import Testing
@testable import yap

/// Records the events the caption engine emits, in place of a terminal or subtitle file.
@MainActor
final class RecordingSink: CaptionSink {
    var wantsLiveText = true
    private(set) var events: [String] = []

    func handle(_ event: CaptionEvent) {
        switch event {
        case .listening: events.append("listening")
        case let .live(final, tentative): events.append("live \(final)|\(tentative)")
        case let .line(id, text): events.append("line \(id) \(text)")
        case let .note(line, kind, text, ruby): events.append("note \(line) \(kind.rawValue) \(text)\(ruby == nil ? "" : " +ruby")")
        case let .notesDone(line): events.append("notesDone \(line)")
        case let .cue(cue): events.append(String(format: "cue %.1f-%.1f %@", cue.timeRange.start.seconds, cue.timeRange.end.seconds, cue.text))
        case let .translatorActive(active): events.append("translatorActive \(active)")
        case .finished: events.append("finished")
        }
    }
}

@Suite struct LineBuilderTests {
    @Test func linesGrowUntilEndedAndCountUp() {
        var line = LineBuilder()
        #expect(line.endLine() == nil)
        guard case .live("Hello", "") = line.appendFinal("Hello", endsLine: false) else { Issue.record(); return }
        guard case .live("Hello", "wor") = line.showTentative("wor") else { Issue.record(); return }
        // English pieces are joined with a space, and ending the line drops the tentative text
        guard case .line(1, "Hello world.") = line.appendFinal("world.", endsLine: true) else { Issue.record(); return }
        #expect(line.tentative.isEmpty)
        guard case .line(2, "次。") = line.appendFinal("次。", endsLine: true) else { Issue.record(); return }
    }

    /// C9: a space before a word after any non-Japanese letter or punctuation. Japanese pieces (each
    /// ends at a pause or a change of speaker) get one unless punctuation marks the break already.
    @Test(arguments: [
        ("Hello", "world", "Hello world"), ("Well…", "Hello", "Well… Hello"), ("Café", "au lait", "Café au lait"),
        ("2024", "was", "2024 was"), ("はい。", "OK", "はい。OK"), ("OK", "です", "OK です"), ("やばすぎ", "大丈夫", "やばすぎ 大丈夫"),
        ("えっと…", "もう", "えっと…もう"), ("はい", "「次」", "はい「次」"), ("100%", "クビ", "100%クビ"), ("そう ", "ね", "そう ね"),
        ("Hello ", "world", "Hello world"), ("(", "Hello", "(Hello"),
    ])
    func piecesAreJoinedWithASpaceWhereNothingMarksTheBreak(_ first: String, _ second: String, _ joined: String) {
        var line = LineBuilder()
        _ = line.appendFinal(first, endsLine: false)
        guard case .live(let text, _) = line.appendFinal(second, endsLine: false) else { Issue.record(); return }
        #expect(text == joined)
    }

    @Test func clearingTentativeReportsOnlyAChange() {
        var line = LineBuilder()
        #expect(line.clearTentative() == nil)
        _ = line.showTentative("あ")
        guard case .live("", "") = line.clearTentative() else { Issue.record(); return }
        #expect(line.clearTentative() == nil)
    }
}

@MainActor
@Suite struct CaptionAssemblerTests {
    @Test func lineEndsAtSentenceAndGetsItsReading() async {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .lines, sink: sink)
        assembler.showsReading = true
        assembler.start()
        assembler.add("今日は", start: 0, end: 1)
        await assembler.commit(upTo: 1, endsLine: false)
        assembler.add("晴れ。", start: 1, end: 2)
        await assembler.commit(upTo: 2, endsLine: false)
        await assembler.finish()
        #expect(sink.events == [
            "listening",
            "live 今日は|",
            "line 1 今日は 晴れ。",
            "note 1 reading きょうは はれ。 +ruby",
            "notesDone 1",
            "finished",
        ])
    }

    @Test func pauseEndsAnOpenLineAndKanaNeedsNoReading() async {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .lines, sink: sink)
        assembler.showsReading = true
        assembler.add("はい", start: 0, end: 1)
        await assembler.commit(upTo: 1, endsLine: false)
        await assembler.commit(upTo: 2, endsLine: true)
        await assembler.finish()
        #expect(sink.events == ["live はい|", "line 1 はい", "notesDone 1", "finished"])
    }

    @Test func whisperTentativeIsShownOnlyWhenTheSinkWantsIt() {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .lines, sink: sink)
        assembler.whisperTentative = "えっと"
        assembler.render()
        sink.wantsLiveText = false
        assembler.whisperTentative = "えっとね"
        assembler.render()
        #expect(sink.events == ["live |えっと"])
    }

    @Test func cuesAreSplitAndTimed() async {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .cues(maxLength: 20), sink: sink)
        assembler.add("私たちはその誘いに乗ったふりをして、この十二宮に戻ってきたのだ。", start: 0, end: 6)
        await assembler.commit(upTo: 6, endsLine: true)
        await assembler.finish()
        let cues = sink.events.filter { $0.hasPrefix("cue") }
        #expect(cues.count == 2)
        #expect(cues.first?.hasPrefix("cue 0.0-") == true)
        #expect(cues.first?.hasSuffix("私たちはその誘いに乗ったふりをして、") == true)
        #expect(sink.events.last == "finished")
        // Cues carry no live text or lines
        #expect(!sink.events.contains { $0.hasPrefix("live") || $0.hasPrefix("line") })
    }
}

@Suite struct WebSettingsTests {
    @Test func clearedWhisperModelMeansTheDefault() throws {
        var settings = WebSettings()
        settings.whisperModel = " "
        #expect(try Listen.parse(settings.listenArguments()).whisperModel == WebSettings().whisperModel)
    }

    /// `yap web` runs captioning with `Listen.parse` on these arguments, so they must stay valid options.
    @Test func defaultSettingsParseAsListenOptions() throws {
        let listen = try Listen.parse(WebSettings().listenArguments())
        #expect(listen.engine == .whisper)
        #expect(listen.translate == "zh-Hans")
        #expect(listen.translator == .llm)
        #expect(listen.correct && listen.reading && listen.preview)
        #expect(!listen.eventStream)
    }

    @Test func appleEngineLeavesOutWhisperOnlyOptions() throws {
        var settings = WebSettings()
        settings.engine = "apple"
        let listen = try Listen.parse(settings.listenArguments())
        #expect(listen.engine == .apple)
        #expect(listen.translate == nil && !listen.correct && !listen.reading)
    }

    @Test func correctionIsOnlyAskedForJapanese() throws {
        var settings = WebSettings()
        settings.locale = "en-US"
        let listen = try Listen.parse(settings.listenArguments())
        #expect(!listen.correct && !listen.reading)
    }

    @Test func captureMethodIsPassedOnUnlessAFileIsPlayed() throws {
        #expect(try Listen.parse(WebSettings().listenArguments()).capture == .tap)
        var settings = WebSettings()
        settings.capture = "screen"
        #expect(try Listen.parse(settings.listenArguments()).capture == .screen)
        settings.input = "/dev/null"
        #expect(!(try settings.listenArguments()).contains("--capture"))
    }

    /// A settings file saved before the capture setting existed still loads, with the tap.
    @Test func olderSettingsDefaultToTheTap() throws {
        let settings = try JSONDecoder().decode(WebSettings.self, from: Data(#"{"engine":"apple"}"#.utf8))
        #expect(settings.capture == "tap")
    }
}

/// Live text shows each word once while a commit is written: never both final and still tentative,
/// and never gone in between.
@MainActor
@Suite struct LiveTextTests {
    @Test func committedWordsLeaveTheTentativeTextAtOnce() async {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .lines, sink: sink)
        // Words in progress, then Whisper finishes them as two lines in one commit
        assembler.whisperTentative = "大きな金庫がその中に大金が入ってる"
        assembler.render()
        assembler.whisperTentative = ""
        assembler.add("大きな金庫が", start: 0, end: 1)
        assembler.add("その中に大金が入ってる", start: 1, end: 2)
        await assembler.commit(upTo: 2, endsLine: false)
        #expect(sink.events == [
            "live |大きな金庫がその中に大金が入ってる",
            "live 大きな金庫が|その中に大金が入ってる",
            "live 大きな金庫が その中に大金が入ってる|",
        ])
    }

    @Test func wordsAfterAnEndedLineStayWhileTheCommitIsWritten() async {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .lines, sink: sink)
        assembler.add("入ってる。", start: 0, end: 1)
        assembler.add("いつだって", start: 1, end: 2)
        await assembler.commit(upTo: 2, endsLine: false)
        #expect(sink.events == [
            "line 1 入ってる。",
            "notesDone 1",
            "live |いつだって",
            "live いつだって|",
        ])
    }
}

/// Text and subtitle output build, translate and read the same lines (A5/R10).
@MainActor
@Suite struct SameUnitTests {
    /// Whisper lines: (text, start, end), each committed on its own without a long pause.
    static let whisperLines: [(String, Double, Double)] = [
        ("経済格差は広がるばかりで", 0, 2), ("労働者もヤクザも金がない。", 2.5, 4.5), ("この町に", 6, 7), ("大泥棒が降り立った。", 7.2, 9),
    ]

    func run(_ layout: CaptionAssembler.Layout) async -> [String] {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: layout, sink: sink)
        assembler.showsReading = true
        for (text, start, end) in Self.whisperLines {
            assembler.add(text, start: start, end: end)
            await assembler.commit(upTo: end, endsLine: false)
        }
        await assembler.finish()
        return sink.events
    }

    @Test func subtitleCuesAreCutFromTheSameLinesAsText() async {
        let lines = await run(.lines).filter { $0.hasPrefix("line") }
        #expect(lines == ["line 1 経済格差は広がるばかりで 労働者もヤクザも金がない。", "line 2 この町に 大泥棒が降り立った。"])
        // With room for whole lines, each line is one cue spanning its Whisper lines
        let cues = await run(.cues(maxLength: 40)).filter { $0.hasPrefix("cue") }
        #expect(cues == ["cue 0.0-4.5 経済格差は広がるばかりで 労働者もヤクザも金がない。", "cue 6.0-9.0 この町に 大泥棒が降り立った。"])
    }

    @Test func cueTimesFollowTheWhisperLines() async {
        let cues = await run(.cues(maxLength: 14)).filter { $0.hasPrefix("cue") }
        // Cut where the Whisper lines meet, so the first cue ends when the first line ends, and the
        // second starts when the second line starts, not during the pause between them
        #expect(cues.first == "cue 0.0-2.0 経済格差は広がるばかりで")
        #expect(cues.dropFirst().first == "cue 2.5-4.5 労働者もヤクザも金がない。")
    }

    /// W2: a line Whisper timed to start before the previous line ended starts where it ended.
    @Test func cuesOfTwoLinesDontOverlap() async {
        let sink = RecordingSink()
        let assembler = CaptionAssembler(layout: .cues(maxLength: 40), sink: sink)
        assembler.add("一つ目です。", start: 0, end: 2.2)
        await assembler.commit(upTo: 2, endsLine: false)
        assembler.add("二つ目です。", start: 2.0, end: 3.5)
        await assembler.commit(upTo: 3.5, endsLine: false)
        await assembler.finish()
        #expect(sink.events.filter { $0.hasPrefix("cue") } == ["cue 0.0-2.2 一つ目です。", "cue 2.2-3.5 二つ目です。"])
    }

    @Test func timelineBoundaries() {
        // "ab" heard 0–1 s, then a joining space, then "cd" heard 3–5 s
        let timeline = CueTimeline(spans: [(0..<2, 0, 1), (3..<5, 3, 5)])
        #expect(timeline.time(atCharacter: 1, startingCue: true) == 0.5)
        #expect(timeline.time(atCharacter: 2, startingCue: false) == 1)
        #expect(timeline.time(atCharacter: 2, startingCue: true) == 3)
        #expect(timeline.time(atCharacter: 3, startingCue: true) == 3)
        #expect(timeline.time(atCharacter: 4, startingCue: false) == 4)
        #expect(timeline.time(atCharacter: 9, startingCue: false) == 5)
    }

    /// H1: each word goes on one cue, never repeated; the cues after the last word have no translation
    @Test func shortTranslationIsNotRepeated() {
        #expect(shareOut("Yes.", over: ["はい", "そう"]) == ["Yes.", ""])
        #expect(shareOut("Go now", over: ["行", "け", "今"]) == ["Go", "now", ""])
        #expect(shareOut("Go now", over: ["行け", "今"]) == ["Go", "now"])
        let english = "If you bring back the head of Athena, I will free you from the world of death."
        #expect(shareOut(english, over: ["一二三", "一二三", "一二三"]).joined(separator: " ") == english)
        // A long word is never cut, even when it makes the pieces uneven
        #expect(shareOut("Unbelievable, really.", over: ["信じられない、", "本当に。"]) == ["Unbelievable,", "really."])
    }
}

@MainActor
@Suite struct CueReadingTests {
    /// Each cue's reading is its share of the whole line's reading, as text output shows it.
    @Test func cueReadingsAreCutFromTheLineReading() async {
        let sink = ReadingSink()
        let assembler = CaptionAssembler(layout: .cues(maxLength: 14), sink: sink)
        assembler.showsReading = true
        assembler.add("経済格差は広がるばかりで労働者もヤクザも金がない。", start: 0, end: 4)
        await assembler.commit(upTo: 4, endsLine: true)
        await assembler.finish()
        let line = "経済格差は広がるばかりで労働者もヤクザも金がない。"
        #expect(sink.readings.joined() == JapaneseReading.hiragana(line))
        #expect(sink.readings.count > 1)
    }
}

@MainActor
final class ReadingSink: CaptionSink {
    var wantsLiveText: Bool { false }
    private(set) var readings: [String] = []

    func handle(_ event: CaptionEvent) {
        if case let .cue(cue) = event { readings.append(cue.reading ?? "") }
    }
}

/// R13: a very short cue is lengthened to a second, but never into the next cue.
@Suite struct ShortCueTests {
    func cue(_ start: Double, _ end: Double) -> Cue {
        Cue(timeRange: CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000),
                                   end: CMTime(seconds: end, preferredTimescale: 1000)), text: "はい")
    }

    @Test(arguments: [
        (0.0, 0.2, 5.0, 1.0),     // lengthened to a second
        (0.0, 0.2, 0.6, 0.6),     // up to the next cue's start
        (0.0, 0.2, 0.1, 0.2),     // never shortened, even if the next cue overlaps
        (0.0, 2.5, 2.6, 2.5),     // long enough already
    ])
    func shortCueIsLengthened(_ start: Double, _ end: Double, _ nextStart: Double, _ shownEnd: Double) {
        let range = SubtitleSink.displayedRange(of: cue(start, end), nextStart: nextStart)
        #expect(abs(range.end.seconds - shownEnd) < 0.001)
        #expect(range.start.seconds == start)
    }

    @Test func lastCueIsLengthenedToo() {
        #expect(abs(SubtitleSink.displayedRange(of: cue(3, 3.2), nextStart: nil).end.seconds - 4) < 0.001)
    }
}

/// R7: with a reading and a translation, a WebVTT cue keeps to two lines by putting the reading in ruby.
@Suite struct SubtitleReadingTests {
    let range = CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 1000))
    let ruby = [["今日", "きょう"], ["はいい"], ["天気", "てんき"], ["<だ>"]]

    @Test func vttPutsTheReadingInRuby() {
        let cue = OutputFormat.vtt.formatSegment(index: 1, timeRange: range, text: "今日はいい天気<だ>",
                                                 reading: "きょうはいいてんき<だ>", ruby: ruby, translation: "Nice weather today")
        #expect(cue.hasSuffix("\n<ruby>今日<rt>きょう</rt></ruby>はいい<ruby>天気<rt>てんき</rt></ruby>&lt;だ&gt;\nNice weather today"))
    }

    @Test func srtKeepsTheReadingOnItsOwnLine() {
        let cue = OutputFormat.srt.formatSegment(index: 1, timeRange: range, text: "今日はいい天気",
                                                 reading: "きょうはいいてんき", ruby: ruby, translation: "Nice weather today")
        #expect(cue.hasSuffix("\n今日はいい天気\nきょうはいいてんき\nNice weather today"))
    }

    @Test func vttWithoutRubyKeepsTheReadingLine() {
        let cue = OutputFormat.vtt.formatSegment(index: 1, timeRange: range, text: "今日", reading: "きょう")
        #expect(cue.hasSuffix("\n今日\nきょう"))
    }
}
