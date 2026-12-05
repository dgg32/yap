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
            "line 1 今日は晴れ。",
            "note 1 reading きょうははれ。 +ruby",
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
}
