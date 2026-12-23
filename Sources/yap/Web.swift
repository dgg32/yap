import ArgumentParser
import Foundation
import Network

// MARK: - Web

/// `yap web`: live captions in the browser. It serves a page on localhost and runs the same capture as
/// `yap listen` with the settings chosen on the page, restarting it when they change.
struct Web: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show live captions in your browser, with settings you change on the page.",
        discussion: """
        Starts captioning right away with the saved settings (the first time: Japanese, Whisper, \
        corrections, readings and translation into Simplified Chinese with the LLM). Settings are \
        saved in ~/.config/yap/web.json. The page is only reachable from this Mac.
        """
    )

    @Option(name: .shortAndLong, help: "Port to serve the page on.")
    var port: Int = 8765

    @Flag(inversion: .prefixedNo, help: "Open the page in the default browser.")
    var open: Bool = true

    func validate() throws {
        guard (1...65535).contains(port) else { throw ValidationError("--port must be between 1 and 65535.") }
    }

    @MainActor func run() async throws {
        let session = CaptionSession(settings: WebSettings.load())
        let server = WebServer(port: port, session: session)
        try await server.start()
        session.start()

        let url = "http://localhost:\(port)"
        FileHandle.standardError.write(Data("yap web: captions at \(url) — press Ctrl+C to stop.\n".utf8))
        if open {
            let opener = Process()
            opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            opener.arguments = [url]
            try? opener.run()
        }

        // Ctrl+C: stop captioning before exiting, so the last line is finished
        signal(SIGINT, SIG_IGN)
        var interrupted = false
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler {
            MainActor.assumeIsolated {
                // Stopping can take long, such as while a model loads: a second Ctrl+C doesn't wait for it
                if interrupted { Foundation.exit(130) }
                interrupted = true
                _ = Task {
                    await session.stop()
                    Foundation.exit(0)
                }
            }
        }
        interrupt.resume()
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
    }
}

// MARK: - WebSettings

/// The settings chosen on the page, turned into `yap listen` arguments.
struct WebSettings: Codable, Equatable {
    var locale = "ja-JP"
    var engine = "whisper"
    /// Language to translate into, or "" for none.
    var translate = "zh-Hans"
    var translator = "llm"
    var correct = true
    var reading = true
    var llmModel = "gpt-6-luna"
    var reasoningEffort = "low"
    var whisperModel = "openai_whisper-large-v3-v20240930"
    var vad = "silero"
    var preview = true
    /// The vocabulary file's contents, one term per line.
    var vocabulary = ""
    /// An audio or video file to play instead of capturing system audio, or "".
    var input = ""
    var inputSpeed = 1.0
    /// How to capture system audio: "tap" or "screen".
    var capture = "tap"
    /// Whether the LLM keeps a summary and points out questions (`ConversationAssistant`), for Japanese.
    var assist = true
    /// Who the reader is (name, role), so the assistant can tell what is addressed to them, or "".
    var about = ""
    /// Background for the LLM on what will be said (`MeetingPrep`), or "".
    var prep = ""

    init() {}

    init(from decoder: Decoder) throws {
        // Fill in what an older settings file, or the page, leaves out
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = WebSettings()
        locale = try c.decodeIfPresent(String.self, forKey: .locale) ?? d.locale
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? d.engine
        translate = try c.decodeIfPresent(String.self, forKey: .translate) ?? d.translate
        translator = try c.decodeIfPresent(String.self, forKey: .translator) ?? d.translator
        correct = try c.decodeIfPresent(Bool.self, forKey: .correct) ?? d.correct
        reading = try c.decodeIfPresent(Bool.self, forKey: .reading) ?? d.reading
        llmModel = try c.decodeIfPresent(String.self, forKey: .llmModel) ?? d.llmModel
        reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort) ?? d.reasoningEffort
        whisperModel = try c.decodeIfPresent(String.self, forKey: .whisperModel) ?? d.whisperModel
        vad = try c.decodeIfPresent(String.self, forKey: .vad) ?? d.vad
        preview = try c.decodeIfPresent(Bool.self, forKey: .preview) ?? d.preview
        vocabulary = try c.decodeIfPresent(String.self, forKey: .vocabulary) ?? d.vocabulary
        input = try c.decodeIfPresent(String.self, forKey: .input) ?? d.input
        inputSpeed = try c.decodeIfPresent(Double.self, forKey: .inputSpeed) ?? d.inputSpeed
        capture = try c.decodeIfPresent(String.self, forKey: .capture) ?? d.capture
        // Settings saved before there was an assistant: on only if the lines went to the LLM already
        assist = try c.decodeIfPresent(Bool.self, forKey: .assist) ?? captionsUseLLM
        about = try c.decodeIfPresent(String.self, forKey: .about) ?? d.about
        prep = try c.decodeIfPresent(String.self, forKey: .prep) ?? d.prep
    }

    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/yap")
    static let file = directory.appendingPathComponent("web.json")
    static let vocabularyFile = directory.appendingPathComponent("web-vocabulary.txt")

    static func load() -> WebSettings {
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode(WebSettings.self, from: data) else { return WebSettings() }
        return settings
    }

    static let prepFile = directory.appendingPathComponent("web-prep.txt")

    func save() throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.file, options: .atomic)
    }

    var isJapanese: Bool { Locale(identifier: locale).language.languageCode == .japanese }
    /// Whether the assistant runs. It works with either engine.
    var assists: Bool { assist && isJapanese }
    var captionsUseLLM: Bool { engine == "whisper" && ((!translate.isEmpty && translator == "llm") || (correct && isJapanese)) }

    /// Arguments for `yap listen`, leaving out what the chosen engine and language don't support.
    func listenArguments() throws -> [String] {
        var args = ["-l", locale, "--engine", engine]
        if engine == "whisper" {
            // A cleared field means the default, not a model without a name
            let model = whisperModel.trimmingCharacters(in: .whitespaces)
            args += ["--whisper-model", model.isEmpty ? WebSettings().whisperModel : model, "--vad", vad]
            if !preview { args.append("--no-preview") }
            if !translate.isEmpty { args += ["--translate", translate, "--translator", translator] }
            if correct, isJapanese { args.append("--correct") }
            if reading, isJapanese { args.append("--reading") }
            if captionsUseLLM, !prep.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                try prep.write(to: Self.prepFile, atomically: true, encoding: .utf8)
                args += ["--context", Self.prepFile.path]
            }
        }
        if !vocabulary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try vocabulary.write(to: Self.vocabularyFile, atomically: true, encoding: .utf8)
            args += ["--vocabulary", Self.vocabularyFile.path]
        }
        let input = input.trimmingCharacters(in: .whitespaces)
        if !input.isEmpty {
            args += ["--input", (input as NSString).expandingTildeInPath]
            if inputSpeed != 1 { args += ["--input-speed", String(inputSpeed)] }
        } else if capture != AudioCapture.tap.rawValue {
            args += ["--capture", capture]
        }
        return args
    }

    /// Environment overrides for the LLM settings, which captioning reads from the environment.
    var environment: [String: String] {
        var env: [String: String] = [:]
        let model = llmModel.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty { env["OPENCODE_MODEL"] = model }
        if !reasoningEffort.isEmpty { env["OPENCODE_REASONING_EFFORT"] = reasoningEffort }
        return env
    }
}

// MARK: - CaptionSession

/// Runs captioning with the page's settings and relays its events to the connected pages. Each run is
/// a session; a page that connects is sent the current session's events so far.
@MainActor
final class CaptionSession {
    /// One run of captioning.
    private final class Run {
        let id: String
        var task: Task<Void, Never>?
        /// Stops capturing audio; set once capture has started.
        var stop: (@Sendable () async -> Void)?
        var done = false

        init(id: String) {
            self.id = id
        }
    }

    private(set) var settings: WebSettings
    private var run: Run?
    private var assistant: ConversationAssistant?
    /// The assistant's latest summary and questions, as JSON. Each one replaces the one before.
    private var assist: String?
    private var sessionID = ""
    private var sessionStarted = Date.now
    /// The current session's events, as JSON, except the transient `live` ones.
    private var history: [String] = []
    private var live: String?
    private var logs: [String] = []
    private var state: [String: Any] = ["type": "state", "state": "stopped"]
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    /// Start, stop and restart requests, one after another.
    private var queue: Task<Void, Never>?

    init(settings: WebSettings) {
        self.settings = settings
    }

    var isRunning: Bool { run != nil }

    func start() { enqueue { $0.launch() } }

    func stop() async {
        enqueue { await $0.terminate() }
        await queue?.value
    }

    func requestStop() { enqueue { await $0.terminate() } }

    func apply(_ settings: WebSettings) {
        enqueue { session in
            await session.terminate()
            session.settings = settings
            session.launch()
        }
    }

    private func enqueue(_ work: @escaping @MainActor (CaptionSession) async -> Void) {
        let previous = queue
        queue = Task { [self] in
            await previous?.value
            await work(self)
        }
    }

    // MARK: Clients

    func addClient(_ connection: NWConnection) {
        clients[ObjectIdentifier(connection)] = connection
        var replay = [sessionEvent()] + logs.suffix(20) + history
        replay.append(json(state))
        if let assist { replay.append(assist) }
        if let live { replay.append(live) }
        send(replay, to: connection)
    }

    func removeClient(_ connection: NWConnection) {
        clients[ObjectIdentifier(connection)] = nil
    }

    func ping() {
        for connection in clients.values {
            connection.send(content: Data(": ping\n\n".utf8), completion: .idempotent)
        }
    }

    private func broadcast(_ event: String) {
        for connection in clients.values { send([event], to: connection) }
    }

    private func send(_ events: [String], to connection: NWConnection) {
        let text = events.map { "data: \($0)\n\n" }.joined()
        connection.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.removeClient(connection) } }
        })
    }

    private func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    private func sessionEvent() -> String {
        let settingsJSON = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))) ?? [:]
        let started = Int(sessionStarted.timeIntervalSince1970)
        return json(["type": "session", "id": sessionID, "started": started, "settings": settingsJSON])
    }

    private func setState(_ name: String, _ message: String? = nil) {
        // Words cut off by the stop never become a line, so a page that connects later shouldn't show them
        if name == "stopped" { live = nil }
        state = ["type": "state", "state": name]
        if let message { state["message"] = message }
        broadcast(json(state))
    }

    private func log(_ text: String) {
        let event = json(["type": "log", "text": text])
        logs.append(event)
        if logs.count > 100 { logs.removeFirst(logs.count - 100) }
        broadcast(event)
    }

    // MARK: Captioning

    private func launch() {
        guard run == nil else { return }
        sessionID = UUID().uuidString
        sessionStarted = .now
        history = []
        live = nil
        assistant?.cancel()
        assistant = nil
        assist = nil
        broadcast(sessionEvent())

        let arguments: [String]
        do {
            arguments = try settings.listenArguments()
        } catch {
            setState("stopped", "Couldn't save the vocabulary: \(error.localizedDescription)")
            return
        }
        // The same checks as on the command line, such as --correct needing Japanese
        let listen: Listen
        do {
            listen = try Listen.parse(arguments)
        } catch {
            setState("stopped", Listen.message(for: error))
            return
        }

        let id = sessionID
        let run = Run(id: id)
        let sink = CallbackSink { [weak self] event in self?.receive(event, session: id) }
        // Captured as a main-actor closure, not `self`: Swift 6.3 reports sending `self` into the
        // task below as a data race
        let log: @MainActor (String) -> Void = { [weak self] message in self?.log(message) }
        let control = CaptureControl(
            started: { [weak run] stop in run?.stop = stop },
            notify: { message in
                Task { @MainActor in log(message) }
            },
            environment: ProcessInfo.processInfo.environment.merging(settings.environment) { _, new in new }
        )
        startAssistant(environment: control.environment, session: id)
        run.task = Task { [weak self] in
            var failure: Error?
            do {
                try await listen.capture(into: sink, control: control)
            } catch {
                failure = error
            }
            run.done = true
            self?.ended(run, error: failure)
            // Sum up the last lines too, without holding up a restart
            if self?.sessionID == id { self?.assistant?.finish() }
        }
        self.run = run
        let input = settings.input.trimmingCharacters(in: .whitespaces)
        setState("starting", settings.engine == "whisper" ? "Loading Whisper…" : "Starting…")
        if !input.isEmpty { log("Playing \(input) instead of system audio.") }
    }

    private func startAssistant(environment: [String: String], session id: String) {
        guard settings.assists else { return }
        do {
            assistant = ConversationAssistant(
                config: try LLMTranslator.Config.load(environment: environment),
                language: settings.translate.isEmpty || settings.translate == "ja" ? "en" : settings.translate,
                about: settings.about, prep: settings.prep, vocabulary: Vocabulary(parsing: settings.vocabulary),
                notify: { [weak self] in self?.log($0) },
                update: { [weak self] state in
                    guard let self, id == sessionID, let json = state.json else { return }
                    assist = json
                    broadcast(json)
                }
            )
        } catch {
            log("The summary and question hints are off: they need OPENCODE_API_KEY in ~/.config/yap/.env.")
        }
    }

    private func terminate() async {
        guard let run else { return }
        self.run = nil
        await run.stop?()
        // Captioning finishes its last line after that; give it a moment, then cancel what's left
        // (an LLM request, say). Wait for it either way, so two captures never run at once.
        for (wait, cancels) in [(4.0, true), (2.0, false)] {
            let deadline = ContinuousClock.now + .seconds(wait)
            while !run.done, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !run.done else { break }
            if cancels {
                run.task?.cancel()
            } else {
                log("Waiting for captioning to stop…")
                await run.task?.value
            }
        }
        setState("stopped", "Stopped.")
    }

    /// Captioning ended on its own: the file was played to the end, or it failed.
    private func ended(_ run: Run, error: Error?) {
        // When the page stopped it, `terminate()` reports that
        guard self.run === run else { return }
        self.run = nil
        if let error {
            setState("stopped", error.localizedDescription)
        } else {
            setState("stopped", settings.input.isEmpty ? "Stopped." : "Finished playing the file.")
        }
    }

    private func receive(_ event: CaptionEvent, session id: String) {
        // Events of a session that's been replaced (it was stopping as the next one started)
        guard id == sessionID else { return }
        assistant?.handle(event)
        switch event {
        case .listening:
            // Not when it was stopped while it was still starting
            guard run?.id == id else { return }
            setState("listening", settings.input.isEmpty ? "Listening to system audio." : "Playing the file.")
        case .live:
            guard let json = EventStreamSink.json(for: event) else { return }
            live = json
            broadcast(json)
        default:
            guard let json = EventStreamSink.json(for: event) else { return }
            if case .line = event { live = nil }
            history.append(json)
            if history.count > 20000 { history.removeFirst(history.count - 20000) }
            broadcast(json)
        }
    }

    /// What the reader missed in the last two minutes, as JSON; nil if nothing was said yet.
    func catchUp() async throws -> Data? {
        guard let assistant else { throw WebError.noAssistant }
        guard let result = try await assistant.catchUp() else { return nil }
        return try JSONEncoder().encode(result)
    }

    /// Names and terms in `prep` for the vocabulary, as JSON.
    func terms(in prep: String) async throws -> Data {
        let environment = ProcessInfo.processInfo.environment.merging(settings.environment) { _, new in new }
        return try JSONEncoder().encode(await MeetingPrep.terms(in: prep, config: .load(environment: environment)))
    }

    /// Whether an OpenCode key is set, for the page to warn when the LLM settings can't work.
    var hasLLMKey: Bool { !(DotEnv.load()["OPENCODE_API_KEY"] ?? "").isEmpty }
}

// MARK: - WebServer

/// A small HTTP server on localhost: the page, an event stream, and the settings API.
@MainActor
final class WebServer {
    private let port: Int
    private let session: CaptionSession
    private var listener: NWListener?
    private var pinger: Timer?

    init(port: Int, session: CaptionSession) {
        self.port = port
        self.session = session
    }

    func start() async throws {
        let parameters = NWParameters.tcp
        // Only this Mac can reach the page: it can change settings and pick files to play
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { throw WebError.badPort(port) }
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return }
                HTTPConnection(connection: connection, server: self).start()
            }
        }
        let port = port
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed { resumed = true; continuation.resume() }
                case let .failed(error):
                    if !resumed {
                        resumed = true
                        continuation.resume(throwing: error == .posix(.EADDRINUSE) ? WebError.portInUse(port) : error)
                    }
                default:
                    break
                }
            }
            listener.start(queue: .main)
        }
        self.listener = listener
        pinger = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [session] _ in
            MainActor.assumeIsolated { session.ping() }
        }
    }

    // MARK: Routing

    func handle(_ request: HTTPRequest, on connection: HTTPConnection) {
        // Refuse requests addressed to another name (DNS rebinding) or sent by another site
        let allowedHosts = ["localhost:\(port)", "127.0.0.1:\(port)", "[::1]:\(port)"]
        guard let host = request.headers["host"], allowedHosts.contains(host) else {
            return connection.respond(status: "403 Forbidden", type: "text/plain", body: Data("Forbidden".utf8))
        }
        if let origin = request.headers["origin"], !allowedHosts.contains(where: { origin == "http://\($0)" }) {
            return connection.respond(status: "403 Forbidden", type: "text/plain", body: Data("Forbidden".utf8))
        }
        if request.method == "POST", !(request.headers["content-type"] ?? "").hasPrefix("application/json") {
            return connection.respond(status: "415 Unsupported Media Type", type: "text/plain", body: Data("JSON only".utf8))
        }

        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            connection.respond(status: "200 OK", type: "text/html; charset=utf-8", body: Data(webPage.utf8))
        case ("GET", "/events"):
            connection.startEventStream(session: session)
        case ("GET", "/api/settings"):
            respondSettings(on: connection)
        case ("POST", "/api/settings"):
            do {
                let settings = try JSONDecoder().decode(WebSettings.self, from: request.body)
                try settings.save()
                session.apply(settings)
                respondSettings(on: connection, settings: settings)
            } catch {
                connection.respond(status: "400 Bad Request", type: "text/plain", body: Data(error.localizedDescription.utf8))
            }
        case ("POST", "/api/catchup"):
            respond(on: connection) { [session] in try await session.catchUp() ?? Data("null".utf8) }
        case ("POST", "/api/terms"):
            guard let prep = try? JSONDecoder().decode([String: String].self, from: request.body)["prep"] else {
                return connection.respond(status: "400 Bad Request", type: "text/plain", body: Data("No prep".utf8))
            }
            respond(on: connection) { [session] in try await session.terms(in: prep) }
        case ("POST", "/api/start"):
            session.start()
            connection.respond(status: "204 No Content", type: "text/plain", body: Data())
        case ("POST", "/api/stop"):
            session.requestStop()
            connection.respond(status: "204 No Content", type: "text/plain", body: Data())
        default:
            connection.respond(status: "404 Not Found", type: "text/plain", body: Data("Not found".utf8))
        }
    }

    /// Answers with the JSON `work` comes up with, once it has: it asks the LLM, which takes seconds.
    private func respond(on connection: HTTPConnection, with work: @escaping @MainActor () async throws -> Data) {
        Task {
            do {
                connection.respond(status: "200 OK", type: "application/json", body: try await work())
            } catch {
                connection.respond(status: "502 Bad Gateway", type: "text/plain; charset=utf-8", body: Data(error.localizedDescription.utf8))
            }
        }
    }

    private func respondSettings(on connection: HTTPConnection, settings: WebSettings? = nil) {
        let settings = settings ?? session.settings
        let object: [String: Any] = [
            "settings": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))) ?? [:],
            "hasLLMKey": session.hasLLMKey,
            "defaults": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(WebSettings()))) ?? [:],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        connection.respond(status: "200 OK", type: "application/json", body: data)
    }
}

enum WebError: Error, LocalizedError {
    case badPort(Int)
    case portInUse(Int)
    case noAssistant

    var errorDescription: String? {
        switch self {
        case let .badPort(port): "Can't listen on port \(port)."
        case let .portInUse(port): "Port \(port) is in use, perhaps by another yap web. Use --port to pick another."
        case .noAssistant: "The conversation isn't being followed. That needs OPENCODE_API_KEY in ~/.config/yap/.env."
        }
    }
}

// MARK: - HTTP

struct HTTPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
}

/// One HTTP/1.1 connection: reads a request, then either answers it and closes, or keeps it open
/// as a server-sent event stream.
@MainActor
final class HTTPConnection {
    private let connection: NWConnection
    private let server: WebServer
    private var buffer = Data()
    /// Keeps the connection alive until it closes.
    private var retainSelf: HTTPConnection?
    private var session: CaptionSession?
    /// A connection carries one request; what comes after its answer is ignored.
    private var answered = false

    init(connection: NWConnection, server: WebServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        retainSelf = self
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                MainActor.assumeIsolated { self?.closed() }
            default:
                break
            }
        }
        connection.start(queue: .main)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, !self.answered { self.buffer.append(data) }
                if !self.answered, let request = self.parse() {
                    self.server.handle(request, on: self)
                }
                if isComplete || error != nil {
                    self.connection.cancel()
                } else {
                    self.receive()
                }
            }
        }
    }

    private func parse() -> HTTPRequest? {
        guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 65536 { connection.cancel() }
            return nil
        }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else {
            connection.cancel()
            return nil
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0 else {
            respond(status: "400 Bad Request", type: "text/plain", body: Data())
            return nil
        }
        guard length <= 1_000_000 else {
            respond(status: "413 Payload Too Large", type: "text/plain", body: Data())
            return nil
        }
        guard buffer.count >= end.upperBound + length else { return nil }
        let body = buffer[end.upperBound..<end.upperBound + length]
        buffer = Data()
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return HTTPRequest(method: String(requestLine[0]), path: path, headers: headers, body: Data(body))
    }

    func respond(status: String, type: String, body: Data) {
        answered = true
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }

    func startEventStream(session: CaptionSession) {
        answered = true
        self.session = session
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\nretry: 1000\n\n"
        connection.send(content: Data(head.utf8), completion: .idempotent)
        session.addClient(connection)
    }

    private func closed() {
        session?.removeClient(connection)
        session = nil
        retainSelf = nil
    }
}
