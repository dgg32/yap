@preconcurrency import AVFoundation
import ScreenCaptureKit

// MARK: - LiveAudioSource

/// Where `yap listen` gets its audio: system audio, or a recording played back as if it were playing now.
protocol LiveAudioSource: AnyObject, Sendable {
    /// Serial queue that delivers the audio buffers.
    var queue: DispatchQueue { get }
    /// Starts delivering audio. `onEnd` runs once a recording has been played to the end.
    func start(onEnd: @escaping @Sendable () async -> Void) async throws
    func stop() async
}

/// The file at `input` played at `speed` times real time, or system audio captured as `capture` says
/// when `input` is nil. `notify` reports capture trouble that isn't an error.
func makeAudioSource(
    input: String?,
    speed: Double,
    capture: AudioCapture,
    format: AVAudioFormat,
    notify: @escaping @Sendable (String) -> Void,
    onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
) async throws -> LiveAudioSource {
    if let input {
        try await FileAudioSource(path: input, format: format, speed: speed, onBuffer: onBuffer)
    } else {
        switch capture {
        case .tap: try ProcessTapAudioSource(format: format, notify: notify, onBuffer: onBuffer)
        case .screen: try await SystemAudioSource(format: format, onBuffer: onBuffer)
        }
    }
}

/// Wraps `shutdown` so it runs only the first time, whether a recording ended or Ctrl+C was pressed.
func once(_ shutdown: @escaping @Sendable () async -> Void) -> @Sendable () async -> Void {
    let lock = NSLock()
    nonisolated(unsafe) var done = false
    return {
        let first = lock.withLock {
            defer { done = true }
            return !done
        }
        if first { await shutdown() }
    }
}

// MARK: - SystemAudioSource

/// System audio captured with ScreenCaptureKit (`--capture screen`).
final class SystemAudioSource: LiveAudioSource, @unchecked Sendable {
    private let delegate: AudioStreamDelegate
    private let stream: SCStream

    var queue: DispatchQueue { delegate.queue }

    init(format: AVAudioFormat, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws {
        delegate = AudioStreamDelegate(targetFormat: format, onBuffer: onBuffer)
        stream = try await makeSystemAudioStream(format: format, delegate: delegate)
    }

    func start(onEnd _: @escaping @Sendable () async -> Void) async throws {
        do {
            try await stream.startCapture()
        } catch {
            throw ListenError.screenRecordingPermissionDenied
        }
        delegate.startSilencePadding()
    }

    func stop() async {
        try? await stream.stopCapture()
        delegate.stopSilencePadding()
    }
}

// MARK: - FileAudioSource

/// An audio or video file played into the live pipeline in real time (or faster), so changes can be
/// tried on the same recording again and again.
///
/// The file is decoded as it plays, about a second ahead, rather than all at once, so a long recording
/// isn't held in memory (BUG.md R11). A file AVFoundation can't decode all the way through, or can't
/// open at all (MKV), is first converted with ffmpeg to a temporary 16 kHz WAV, as `yap transcribe` does.
final class FileAudioSource: LiveAudioSource, @unchecked Sendable {
    let queue = DispatchQueue(label: "yap.listen.file", autoreleaseFrequency: .workItem)
    private let format: AVAudioFormat
    private let speed: Double
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private let file: TranscriptionAudioFile
    /// Mono Float32 at the target sample rate: what's decoded, before conversion to `format`.
    private let floatFormat: AVAudioFormat
    private let decoder: AVAudioConverter
    private let fileBuffer: AVAudioPCMBuffer
    private let decodedBuffer: AVAudioPCMBuffer
    private let converter: AVAudioConverter?
    /// Decoded samples not delivered yet, from `pendingStart`.
    private var pending: [Float] = []
    private var pendingStart = 0
    private var endOfFile = false
    private var timer: DispatchSourceTimer?

    init(path: String, format: AVAudioFormat, speed: Double, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) async throws {
        guard FileManager.default.fileExists(atPath: path) else {
            throw ListenError.unreadableInput(path, reason: "No such file.")
        }
        guard let floatFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: format.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw ListenError.noCompatibleAudioFormat
        }
        let file = try await TranscriptionAudioFile.prepare(URL(filePath: path))
        let source = file.audioFile.processingFormat
        guard let decoder = AVAudioConverter(from: source, to: floatFormat),
              let fileBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 16384),
              let decodedBuffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
            file.removeTemporaryFile()
            throw ListenError.noCompatibleAudioFormat
        }
        decoder.downmix = true
        self.format = format
        self.speed = speed
        self.onBuffer = onBuffer
        self.file = file
        self.floatFormat = floatFormat
        self.decoder = decoder
        self.fileBuffer = fileBuffer
        self.decodedBuffer = decodedBuffer
        converter = floatFormat == format ? nil : AVAudioConverter(from: floatFormat, to: format)
    }

    deinit {
        file.removeTemporaryFile()
    }

    func start(onEnd: @escaping @Sendable () async -> Void) async throws {
        let startTime = DispatchTime.now()
        let sampleRate = format.sampleRate
        let chunk = Int(sampleRate * 0.02)
        var position = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.02)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime.uptimeNanoseconds) / 1e9
            let due = Int(elapsed * speed * sampleRate)
            while position < due, let buffer = nextBuffer(count: min(chunk, due - position)) {
                position += Int(buffer.frameLength)
                onBuffer(buffer)
            }
            if endOfFile, pendingStart >= pending.count {
                self.timer?.cancel()
                self.timer = nil
                file.removeTemporaryFile()
                Task { await onEnd() }
            }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() async {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    /// For `--replay`, which pulls the audio itself instead of playing it with `start`: the next `count`
    /// samples, or nil at the end of the file. Use it on `queue`, or before and instead of `start`.
    func read(count: Int) -> AVAudioPCMBuffer? {
        nextBuffer(count: count)
    }

    /// The next `count` samples (fewer at the end of the file) in `format`, or nil once all are delivered.
    private func nextBuffer(count: Int) -> AVAudioPCMBuffer? {
        while pending.count - pendingStart < count, !endOfFile {
            decodeMore()
        }
        let count = min(count, pending.count - pendingStart)
        guard count > 0,
              let floats = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: AVAudioFrameCount(count)),
              let channel = floats.floatChannelData?[0] else { return nil }
        floats.frameLength = AVAudioFrameCount(count)
        pending.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + pendingStart, count: count) }
        pendingStart += count
        guard let converter else { return floats }

        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        var error: NSError?
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let source = floats
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return source
        }
        return error == nil ? converted : nil
    }

    /// Decodes up to a second more of the file into `pending`.
    private func decodeMore() {
        // Let go of what's been delivered
        if pendingStart > 0 {
            pending.removeFirst(pendingStart)
            pendingStart = 0
        }
        decodedBuffer.frameLength = 0
        let audioFile = file.audioFile
        nonisolated(unsafe) let input = fileBuffer
        var error: NSError?
        let status = decoder.convert(to: decodedBuffer, error: &error) { _, inputStatus in
            // `prepare` checked that the whole file decodes, so a read error here is the end of it
            // A pool per read, as in `TranscriptionAudioFile`: the timer's queue doesn't drain one
            autoreleasepool {
                do { try audioFile.read(into: input) } catch { input.frameLength = 0 }
            }
            guard input.frameLength > 0 else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            inputStatus.pointee = .haveData
            return input
        }
        if let channel = decodedBuffer.floatChannelData?[0] {
            pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(decodedBuffer.frameLength)))
        }
        if error != nil || status != .haveData { endOfFile = true }
    }
}
