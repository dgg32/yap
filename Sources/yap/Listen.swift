import ArgumentParser
@preconcurrency import AVFoundation
import CoreMedia
@preconcurrency import Noora
import ScreenCaptureKit
import Speech

private nonisolated(unsafe) var listenSignalWriteFD: Int32 = -1

// MARK: - Listen

struct Listen: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Transcribe live system audio in real time."
    )

    @Option(
        name: .shortAndLong,
        help: "(default: current)",
        transform: Locale.init(identifier:)
    ) var locale: Locale = .init(identifier: Locale.current.identifier)

    @Flag(
        help: "Replaces certain words and phrases with a redacted form."
    ) var censor: Bool = false

    @Flag(
        help: "Output format for the transcription."
    ) var outputFormat: OutputFormat = .txt

    @Option(
        name: .shortAndLong,
        help: "Maximum sentence length in characters for timed output formats."
    ) var maxLength: Int = 40

    @Flag(
        help: "Include word-level timestamps in JSON output."
    ) var wordTimestamps: Bool = false

    @Flag(
        inversion: .prefixedNo,
        help: "Favor responsiveness over accuracy. Use --no-fast for more accurate but slower results."
    ) var fast: Bool = true

    @Option(
        help: ArgumentHelp(
            "Path to a text file of names and terms to expect, one per line (lines starting with # are ignored).",
            discussion: "A term can carry its reading after =, as in 一輝=かずき: --reading then reads it that way, --correct accepts fixes to it by that sound, and the LLM is told to keep it."
        )
    ) var vocabulary: String?

    @Option(
        help: "Speech recognition engine: apple (on-device Speech framework) or whisper (WhisperKit, more accurate)."
    ) var engine: ListenEngine = .apple

    @Option(
        help: ArgumentHelp(
            "WhisperKit model variant used with --engine whisper. Downloaded on first use.",
            discussion: "Shortcuts: \(WhisperModelStore.shortcuts.keys.sorted().joined(separator: ", "))."
        )
    ) var whisperModel: String = "openai_whisper-large-v3-v20240930"

    @Option(
        help: "Hugging Face repository to download --whisper-model from. (default: argmaxinc/whisperkit-coreml, or the shortcut's repository)"
    ) var whisperRepo: String?

    @Option(
        help: "With --engine whisper, how to detect speech and pauses: silero (neural voice detection) or energy (loudness)."
    ) var vad: VoiceActivityDetector = .silero

    @Flag(
        inversion: .prefixedNo,
        help: "With --engine whisper, also run Apple's engine to stream words live and to fill in lines Whisper loses."
    ) var preview: Bool = true

    @Option(
        help: ArgumentHelp(
            "With --engine whisper, translate each final line into this language (e.g. en, zh-Hans, zh-Hant).",
            discussion: "By default uses Apple's on-device translation (see --translator). Install the languages first in System Settings > General > Language & Region > Translation Languages."
        )
    ) var translate: String?

    @Option(
        help: ArgumentHelp(
            "With --translate, which translator to use: apple (on-device) or llm (a chat model through OpenCode).",
            discussion: "llm reads OPENCODE_API_KEY, and optionally OPENCODE_MODEL (default gpt-6-luna), OPENCODE_BASE_URL and OPENCODE_REASONING_EFFORT, from the environment or a .env file in the current directory or ~/.config/yap/. Each line is sent with the previous few lines as context. Lines it fails on fall back to Apple's translation when its languages are installed."
        )
    ) var translator: TranslatorBackend = .apple

    @Flag(
        help: ArgumentHelp(
            "With --engine whisper and Japanese, have the LLM fix misheard words in each final line (e.g. 構成 → 更生).",
            discussion: "Uses the same OpenCode settings as --translator llm, and with --translate the same request translates the line too. Only corrections that read exactly the same as what Whisper heard (homophones in different kanji) are kept. In text output, a corrected line is printed in green under the original; in SRT, VTT and JSON it replaces it. YAP_DEBUG_FILTERS=1 logs every correction."
        )
    ) var correct: Bool = false

    @Flag(
        help: "With --engine whisper, show the hiragana reading of each final line that has kanji."
    ) var reading: Bool = false

    @Option(
        name: .customLong("no-filter"),
        help: ArgumentHelp(
            "With --engine whisper, turn off a check that drops final lines: \(WhisperFilter.Check.allCases.map(\.rawValue).joined(separator: ", ")). Repeatable.",
            discussion: "hallucination drops stock phrases Whisper invents on silence and lines of fillers; confidence, lines Whisper is very unsure of; compression and repetition, Whisper looping; vocabulary, the --vocabulary list read back; duplicate, a line repeating a recent one that isn't heard again on its own. With the preview, Apple's text fills in a dropped line. YAP_DEBUG_FILTERS=1 logs every line dropped and why.",
            valueName: "check"
        )
    ) var noFilter: [WhisperFilter.Check] = []

    @Option(
        help: ArgumentHelp(
            "Play an audio or video file through the live pipeline instead of capturing system audio.",
            discussion: "For trying changes on the same recording. Plays in real time unless --input-speed says otherwise. MKV and other formats AVFoundation can't read need ffmpeg."
        )
    ) var input: String?

    @Option(
        help: "With --input, how many times faster than real time to play the file."
    ) var inputSpeed: Double = 1

    @Flag(
        help: ArgumentHelp(
            "With --input and --engine whisper, run on the recording's own time instead of the clock, as fast as decoding allows.",
            discussion: "For comparing changes: the captions don't depend on how busy the Mac is, so two runs of the same build agree. Each Whisper decode counts as YAP_REPLAY_DECODE_COST seconds of audio (default 0.8, about a real decode). Apple's transcriber hears the whole recording first, so a line Whisper loses is filled in from Apple's final text, which live captioning doesn't always have yet. Latency can't be measured this way.",
            visibility: .hidden
        )
    ) var replay: Bool = false

    @Option(
        help: ArgumentHelp(
            "How to capture system audio: tap (Core Audio, audio only) or screen (ScreenCaptureKit).",
            discussion: "tap needs System Audio Recording permission and leaves streaming video alone. screen needs Screen Recording permission, and streaming services such as Prime Video and Netflix black out their picture while it runs."
        )
    ) var capture: AudioCapture = .tap

    @Flag(
        help: ArgumentHelp("Write captions as JSON events, one per line, for yap web.", visibility: .hidden)
    ) var eventStream: Bool = false

    @Option(
        help: ArgumentHelp("Path to a text file with background for the LLM, such as an agenda, for yap web.", visibility: .hidden)
    ) var context: String?

    func validate() throws {
        if eventStream, outputFormat != .txt {
            throw ValidationError("--event-stream can't be combined with --srt, --vtt or --json.")
        }
        if translate != nil, engine != .whisper {
            throw ValidationError("--translate requires --engine whisper.")
        }
        if correct, engine != .whisper {
            throw ValidationError("--correct requires --engine whisper.")
        }
        // The check that keeps corrections honest compares readings in hiragana, so it only works for Japanese
        if correct, locale.language.languageCode != .japanese {
            throw ValidationError("--correct only supports Japanese (-l ja-JP) for now.")
        }
        if translator != .apple, translate == nil {
            throw ValidationError("--translator requires --translate.")
        }
        if reading, engine != .whisper {
            throw ValidationError("--reading requires --engine whisper.")
        }
        if !noFilter.isEmpty, engine != .whisper {
            throw ValidationError("--no-filter requires --engine whisper.")
        }
        // Options of Apple's engine that Whisper has no counterpart for: rejected rather than ignored
        if engine == .whisper {
            let unsupported = [censor ? "--censor" : nil, wordTimestamps ? "--word-timestamps" : nil, fast ? nil : "--no-fast"]
                .compactMap(\.self)
            if !unsupported.isEmpty {
                throw ValidationError("\(unsupported.joined(separator: ", ")) only work\(unsupported.count == 1 ? "s" : "") with --engine apple.")
            }
        }
        if replay, input == nil || engine != .whisper {
            throw ValidationError("--replay requires --input and --engine whisper.")
        }
        if inputSpeed <= 0 {
            throw ValidationError("--input-speed must be greater than 0.")
        }
        // Before anything is set up, so a mistyped path isn't reported as some other problem
        if let input, !FileManager.default.fileExists(atPath: input) {
            throw ListenError.unreadableInput(input, reason: "No such file.")
        }
    }

    @MainActor mutating func run() async throws {
        let sink = makeCaptionSink(format: outputFormat, eventStream: eventStream, locale: locale)
        try await capture(into: sink, control: .commandLine)
    }

    /// Captures and transcribes until the audio ends or `control` stops it, sending the captions to `sink`.
    @MainActor func capture(into sink: CaptionSink, control: CaptureControl) async throws {
        var terms = Vocabulary()
        if let vocabulary {
            let contents: String
            do {
                contents = try String(contentsOfFile: vocabulary, encoding: .utf8)
            } catch {
                throw ListenError.unreadableVocabulary(vocabulary)
            }
            terms = Vocabulary(parsing: contents)
        }
        let contextualStrings = terms.terms

        if engine == .whisper {
            try await runWhisper(vocabulary: terms, sink: sink, control: control)
            return
        }

        try await reserveSpeechAssets(for: locale)

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: censor ? [.etiquetteReplacements] : [],
            reportingOptions: fast ? [.volatileResults, .fastResults] : [.volatileResults],
            attributeOptions: outputFormat.needsAudioTimeRange ? [.audioTimeRange] : []
        )
        let modules: [any SpeechModule] = [transcriber]

        try await installSpeechAssets(for: locale, modules: modules)

        let analyzer = SpeechAnalyzer(modules: modules)
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try await analyzer.setContext(context)
        }

        // Set up streaming input
        let (inputSequence, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)

        // Get target audio format from the analyzer
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: modules
        ) else {
            throw ListenError.noCompatibleAudioFormat
        }

        let source = try await makeAudioSource(input: input, speed: inputSpeed, capture: capture, format: targetFormat, notify: control.notify) {
            inputContinuation.yield(AnalyzerInput(buffer: $0))
        }

        // Load the model up front so the first words aren't delayed
        try await analyzer.prepareToAnalyze(in: targetFormat)

        let shutdown = once {
            await source.stop()
            inputContinuation.finish()
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        try await source.start(onEnd: shutdown)
        // Stop capturing however this ends, a thrown error included (nothing on a normal end, which has stopped already)
        defer { Task { await shutdown() } }

        // Start the analyzer with streaming input
        try await analyzer.start(inputSequence: inputSequence)

        control.started(shutdown)
        sink.handle(.listening)

        // Stream results as they arrive
        if outputFormat == .txt {
            var line = LineBuilder()
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                guard result.isFinal else {
                    sink.handle(line.showTentative(text))
                    continue
                }
                let event = line.appendFinal(text, endsLine: true)
                sink.handle(event)
                // This engine adds no notes, and the assistant waits for a line's before it reads the line
                if case let .line(id, _) = event { sink.handle(.notesDone(line: id)) }
            }
        } else {
            let includeWords = wordTimestamps
            for try await result in transcriber.results {
                guard result.isFinal else { continue }
                for chunk in result.text.splitAtTimeGaps(threshold: 1.5) {
                    let allWords = includeWords ? chunk.wordTimestamps() : nil
                    for sentence in chunk.sentences(maxLength: maxLength) {
                        guard let timeRange = sentence.audioTimeRange else { continue }
                        let text = String(sentence.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        let words = allWords?.filter {
                            $0.timeRange.start.seconds >= timeRange.start.seconds
                                && $0.timeRange.end.seconds <= timeRange.end.seconds
                        }
                        sink.handle(.cue(Cue(timeRange: timeRange, text: text, words: words?.map { Cue.Word(text: $0.text, timeRange: $0.timeRange) })))
                    }
                }
            }
        }
        sink.handle(.finished)
    }
}

// MARK: - CaptureControl

/// How a capture is driven from outside: what stops it, where its notices go, and the environment its
/// LLM settings come from. The command line stops on Ctrl+C and writes notices to stderr; `yap web`
/// stops when the page asks and shows the notices on the page.
struct CaptureControl {
    /// Called once audio capture has started, with the function that stops it. The captions for the
    /// audio already captured are still finished after that.
    var started: @MainActor (@escaping @Sendable () async -> Void) -> Void
    /// Something worth knowing that isn't a caption, such as a feature falling back or going missing.
    var notify: @Sendable (String) -> Void
    var environment: [String: String] = ProcessInfo.processInfo.environment

    static let standardError: @Sendable (String) -> Void = { message in
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }

    @MainActor static let commandLine = CaptureControl(started: onInterrupt, notify: standardError)
}

// MARK: - Shared live capture helpers

enum ListenEngine: String, ExpressibleByArgument, CaseIterable {
    case apple
    case whisper
}

/// Checks that the Speech framework supports `locale` and reserves its assets.
func reserveSpeechAssets(for locale: Locale) async throws {
    guard SpeechTranscriber.isAvailable else {
        throw Transcribe.Error.speechTranscriberNotAvailable
    }

    let supportedLocales = await SpeechTranscriber.supportedLocales
    guard supportedLocales.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) else {
        throw Transcribe.Error.unsupportedLocale
    }

    for locale in await AssetInventory.reservedLocales {
        await AssetInventory.release(reservedLocale: locale)
    }
    try await AssetInventory.reserve(locale: locale)
}

/// Downloads the Speech framework assets for `modules` if they aren't installed yet.
func installSpeechAssets(for locale: Locale, modules: [any SpeechModule]) async throws {
    let installedLocales = await SpeechTranscriber.installedLocales
    if !installedLocales.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
        let piped = isatty(STDOUT_FILENO) == 0
        struct DevNull: StandardPipelining { func write(content _: String) {} }
        let noora = if piped {
            Noora(standardPipelines: .init(output: DevNull()))
        } else {
            Noora()
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            try await noora.progressBarStep(
                message: "Downloading required assets…"
            ) { @Sendable progressCallback in
                struct ReportProgress: @unchecked Sendable {
                    let callAsFunction: (Double) -> Void
                }
                let reportProgress = ReportProgress(callAsFunction: progressCallback)
                try await withThrowingDiscardingTaskGroup { group in
                    group.addTask {
                        while !Task.isCancelled, !request.progress.isFinished {
                            reportProgress.callAsFunction(request.progress.fractionCompleted)
                            try await Task.sleep(for: .seconds(0.1))
                        }
                    }
                    try await request.downloadAndInstall()
                    group.cancelAll()
                }
            }
        }
    }
}

/// Creates a ScreenCaptureKit stream that delivers system audio to `delegate`.
/// Requires Screen Recording permission for the terminal app. Streaming services black out
/// protected video while it runs, since it records the display.
func makeSystemAudioStream(format: AVAudioFormat, delegate: AudioStreamDelegate) async throws -> SCStream {
    let content: SCShareableContent
    do {
        content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    } catch {
        throw ListenError.screenRecordingPermissionDenied
    }
    guard let display = content.displays.first else {
        throw ListenError.screenRecordingPermissionDenied
    }

    let filter = SCContentFilter(display: display, excludingWindows: [])
    let streamConfig = SCStreamConfiguration()
    streamConfig.capturesAudio = true
    streamConfig.sampleRate = Int(format.sampleRate)
    streamConfig.channelCount = Int(format.channelCount)
    streamConfig.excludesCurrentProcessAudio = true
    // Minimal video settings since we only need audio
    streamConfig.width = 2
    streamConfig.height = 2
    streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: 1)

    let stream = SCStream(filter: filter, configuration: streamConfig, delegate: nil)
    try stream.addStreamOutput(delegate, type: .audio, sampleHandlerQueue: delegate.queue)
    return stream
}

/// Suppresses the ^C echo, prints the "Listening…" hint, and runs `shutdown` once on Ctrl+C.
func onInterrupt(_ shutdown: @escaping @Sendable () async -> Void) {
    var signalPipe: [Int32] = [0, 0]
    pipe(&signalPipe)
    let signalReadFD = signalPipe[0]
    listenSignalWriteFD = signalPipe[1]

    var originalTermios = termios()
    let hasTerminal = isatty(STDIN_FILENO) != 0
    if hasTerminal {
        tcgetattr(STDIN_FILENO, &originalTermios)
        var raw = originalTermios
        raw.c_lflag &= ~UInt(ECHOCTL)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }

    signal(SIGINT) { _ in
        _ = write(listenSignalWriteFD, "x", 1)
    }

    if isatty(STDERR_FILENO) != 0 {
        FileHandle.standardError.write(Data("Listening… Press Ctrl+C to stop.\n".utf8))
    }

    nonisolated(unsafe) var savedTermios = originalTermios
    Task.detached {
        var buf: UInt8 = 0
        _ = read(signalReadFD, &buf, 1)
        close(signalReadFD)
        close(listenSignalWriteFD)
        if hasTerminal {
            tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
        }
        await shutdown()
    }
}

/// Number of terminal rows `text` occupies once wrapped, counting East Asian wide characters as two columns.
func terminalRows(for text: String) -> Int {
    var size = winsize()
    let columns = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 80
    return max(1, (displayWidth(of: text) + columns - 1) / columns)
}

/// Terminal columns `text` takes, counting East Asian wide characters as two.
func displayWidth(of text: String) -> Int {
    text.unicodeScalars.reduce(0) { $0 + displayWidth(of: $1) }
}

func displayWidth(of scalar: Unicode.Scalar) -> Int {
    let v = scalar.value
    if scalar.properties.generalCategory == .nonspacingMark || (0x200B...0x200F).contains(v)
        || (0xFE00...0xFE0F).contains(v) { return 0 }
    switch v {
    case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
         0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
         0xFFE0...0xFFE6, 0x1F000...0x1FAFF, 0x20000...0x3FFFD:
        return 2
    default:
        return 1
    }
}

// MARK: - AudioStreamDelegate

final class AudioStreamDelegate: NSObject, SCStreamOutput, @unchecked Sendable {
    // MARK: Lifecycle

    init(targetFormat: AVAudioFormat, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.targetFormat = targetFormat
        self.onBuffer = onBuffer
    }

    convenience init(targetFormat: AVAudioFormat, inputContinuation: AsyncStream<AnalyzerInput>.Continuation) {
        self.init(targetFormat: targetFormat) { inputContinuation.yield(AnalyzerInput(buffer: $0)) }
    }

    // MARK: Internal

    let targetFormat: AVAudioFormat
    let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    var converter: AVAudioConverter?
    /// Serial queue for sample buffers and silence padding.
    let queue = DispatchQueue(label: "yap.listen.audio")
    private var lastInputTime = DispatchTime.now()
    private var silenceTimer: DispatchSourceTimer?

    /// ScreenCaptureKit stops delivering buffers while nothing is playing, which stalls the
    /// analyzer on the last utterance until new audio arrives. Feed silence during such gaps
    /// so short lines are transcribed and finalized promptly.
    func startSilencePadding(interval: Double = 0.1) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let gap = Double(DispatchTime.now().uptimeNanoseconds - lastInputTime.uptimeNanoseconds) / 1e9
            guard gap >= interval * 2 else { return }
            let frames = AVAudioFrameCount(targetFormat.sampleRate * interval)
            guard let silence = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frames) else { return }
            silence.frameLength = frames
            for buffer in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            onBuffer(silence)
            lastInputTime = lastInputTime + interval
        }
        silenceTimer = timer
        timer.resume()
    }

    /// Stops feeding silence; nothing more comes from the timer once this returns.
    /// Not to be called on `queue`.
    func stopSilencePadding() {
        queue.sync {
            silenceTimer?.cancel()
            silenceTimer = nil
        }
    }

    func stream(_: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }

        guard let formatDescription = sampleBuffer.formatDescription,
              let sourceStreamDescription = formatDescription.audioStreamBasicDescription else { return }

        guard let sourceFormat = AVAudioFormat(
            standardFormatWithSampleRate: sourceStreamDescription.mSampleRate,
            channels: sourceStreamDescription.mChannelsPerFrame
        ) else { return }

        do {
            try sampleBuffer.withAudioBufferList { audioBufferList, _ in
                guard let sourcePCMBuffer = AVAudioPCMBuffer(
                    pcmFormat: sourceFormat,
                    bufferListNoCopy: audioBufferList.unsafePointer
                ) else { return }
                deliver(sourcePCMBuffer)
            }
        } catch {
            // Skip malformed audio buffers
        }
    }

    /// Converts `sourcePCMBuffer` to the target format and passes it on. On `queue`.
    func deliver(_ sourcePCMBuffer: AVAudioPCMBuffer) {
        let sourceFormat = sourcePCMBuffer.format
        if converter == nil || converter?.inputFormat != sourceFormat {
            converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
            // Mix every channel in rather than keeping only the first
            converter?.downmix = true
        }
        guard let converter else { return }

        let frameCapacity = AVAudioFrameCount(
            ceil(Double(sourcePCMBuffer.frameLength) * targetFormat.sampleRate / sourceFormat.sampleRate)
        )
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity) else { return }

        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let sourceBuffer = sourcePCMBuffer
        converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        if error == nil, convertedBuffer.frameLength > 0 {
            onBuffer(convertedBuffer)
            lastInputTime = .now()
        }
    }
}

// MARK: - ListenError

enum ListenError: Swift.Error, LocalizedError {
    case screenRecordingPermissionDenied
    /// A Core Audio call for the process tap failed while trying to `step`.
    case audioCaptureFailed(String, status: OSStatus)
    case noCompatibleAudioFormat
    case unreadableVocabulary(String)
    case unreadableInput(String, reason: String)
    /// No `--whisper-model` of that name; `available` lists the repository's models when known.
    case unknownWhisperModel(String, repo: String, available: [String])

    // MARK: Internal

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionDenied:
            "Screen Recording permission is required. Grant it to your terminal app in System Settings > Privacy & Security > Screen Recording, then restart the terminal."
        case let .audioCaptureFailed(step, status):
            "Couldn't capture system audio: failed to \(step) (Core Audio error \(status)). "
                + "If macOS asked about recording system audio, allow your terminal app in System Settings > Privacy & Security > Screen & System Audio Recording and restart it. "
                + "--capture screen captures the sound with ScreenCaptureKit instead."
        case .noCompatibleAudioFormat:
            "No compatible audio format available for speech recognition."
        case let .unreadableVocabulary(path):
            "Could not read vocabulary file at \(path)."
        case let .unreadableInput(path, reason):
            "Could not read \(path). \(reason)"
        case let .unknownWhisperModel(model, repo, available):
            "No Whisper model \"\(model)\" in \(repo)."
                + (available.isEmpty ? "" : " Models there: \(available.joined(separator: ", ")).")
                + " Shortcuts: \(WhisperModelStore.shortcuts.keys.sorted().joined(separator: ", "))."
        }
    }
}
