import Foundation

// MARK: - DebugTiming

/// With `YAP_DEBUG_TIMING=1`, reports on stderr how long each final line took: from the end of its
/// speech, through waiting for the pause, to Whisper's decode (and its temperature fallbacks), to the
/// line being written. A summary follows at the end of the session.
@MainActor
final class DebugTiming {
    static let isEnabled = ProcessInfo.processInfo.environment["YAP_DEBUG_TIMING"] == "1"

    private let start = Date()
    private let sampleRate: Double
    /// Seconds of audio per second of wall time (`--input-speed`; 1 for live capture).
    private let speed: Double
    private var decodeStart = Date()
    private var decode = 0.0
    private var fallbacks = 0
    private var speculationsUsed = 0
    private var speculationsWasted = 0
    private var lines: [(latency: Double, wait: Double, decode: Double, fallbacks: Int)] = []

    init(sampleRate: Double, speed: Double) {
        self.sampleRate = sampleRate
        self.speed = speed
    }

    /// Wall time since the sample at `sample` was captured.
    private func age(of sample: Int) -> Double {
        Date().timeIntervalSince(start) - Double(sample) / sampleRate / speed
    }

    func decodeBegan() {
        decodeStart = Date()
    }

    /// `temperatures` are those of the decoded segments: each fallback raises it by 0.2.
    func decodeEnded(temperatures: [Float]) {
        decode = Date().timeIntervalSince(decodeStart)
        fallbacks = Int(((temperatures.max() ?? 0) / 0.2).rounded())
    }

    /// The line's transcription was made during its pause, so its decode didn't add to the wait.
    func speculationUsed() {
        decode = 0
        speculationsUsed += 1
    }

    func speculationWasted() {
        speculationsWasted += 1
    }

    /// Call after the line for speech ending at `speechEnd` (a sample index) has been written.
    func lineWritten(speechEnd: Int, audioLength: Int, reason: String) {
        let latency = age(of: speechEnd)
        let wait = max(0, latency - decode)
        lines.append((latency, wait, decode, fallbacks))
        FileHandle.standardError.write(Data(String(
            format: "[timing] %-6@ %5.1f s of audio · waited %.2f s · decode %.2f s%@ · line %.2f s after speech ended\n",
            reason, Double(audioLength) / sampleRate, wait, decode,
            fallbacks > 0 ? " (\(fallbacks) fallback\(fallbacks == 1 ? "" : "s"))" : "", latency
        ).utf8))
    }

    func summary() {
        guard !lines.isEmpty else { return }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }
        let withFallback = lines.filter { $0.fallbacks > 0 }
        FileHandle.standardError.write(Data(String(
            format: "[timing] %d lines · median %.2f s after speech ended (wait %.2f s, decode %.2f s) · worst %.2f s · %d with fallbacks, %.1f s of decoding in them · speculative decodes %d used, %d wasted\n",
            lines.count, median(lines.map(\.latency)), median(lines.map(\.wait)), median(lines.map(\.decode)),
            lines.map(\.latency).max() ?? 0, withFallback.count, withFallback.map(\.decode).reduce(0, +), speculationsUsed, speculationsWasted
        ).utf8))
    }
}

// MARK: - DebugFilters

/// With `YAP_DEBUG_FILTERS=1`, reports on stderr each final Whisper line that was dropped and why,
/// each final decode that heard no words, and each time Apple's transcriber supplied the text
/// instead. Tentative and discarded speculative decodes aren't reported: they never became lines.
enum DebugFilters {
    static let isEnabled = ProcessInfo.processInfo.environment["YAP_DEBUG_FILTERS"] == "1"

    static func dropped(_ text: String, reason: String) {
        report([dropNote(text, reason: reason)])
    }

    static func dropNote(_ text: String, reason: String) -> String {
        "dropped (\(reason)): \(text)"
    }

    /// Prints notes collected during a decode, once the decode is used for a line.
    static func report(_ notes: [String]) {
        guard isEnabled else { return }
        for note in notes {
            FileHandle.standardError.write(Data("[filter] \(note)\n".utf8))
        }
    }

    static func replaced(_ whisperText: String, with previewText: String) {
        guard isEnabled else { return }
        let whisper = whisperText.isEmpty ? "nothing" : "「\(whisperText)」"
        FileHandle.standardError.write(Data("[filter] Apple's text used, Whisper had \(whisper): \(previewText)\n".utf8))
    }

    /// A line nearly the same as a recent one, kept because Whisper heard it again without the previous
    /// line as its prompt.
    static func keptRepeat(_ text: String, heardAgain: String) {
        guard isEnabled else { return }
        FileHandle.standardError.write(Data("[filter] kept a repeated line, heard again as 「\(heardAgain)」 without the previous line: \(text)\n".utf8))
    }

    /// A line the LLM corrected (--correct).
    static func corrected(_ heard: String, to corrected: String, otherHearing: String = "") {
        guard isEnabled else { return }
        let hint = otherHearing.isEmpty ? "" : " (Apple heard 「\(otherHearing)」)"
        FileHandle.standardError.write(Data("[filter] corrected: 「\(heard)」 → 「\(corrected)」\(hint)\n".utf8))
    }

    /// A correction thrown away because it doesn't sound like what was heard.
    static func correctionRejected(_ heard: String, _ corrected: String) {
        guard isEnabled else { return }
        FileHandle.standardError.write(Data("[filter] correction rejected (sounds different): 「\(heard)」 → 「\(corrected)」\n".utf8))
    }

    /// An LLM reading (--reading) thrown away because it doesn't fit the line; the dictionary's is shown.
    static func readingRejected(_ line: String, _ reading: String) {
        guard isEnabled else { return }
        FileHandle.standardError.write(Data("[filter] reading rejected (doesn't fit the line): 「\(line)」 → 「\(reading)」\n".utf8))
    }
}

// MARK: - DebugSettle

/// With `YAP_DEBUG_SETTLE=<file>`, records in that file, one JSON object per line and in order, each
/// result of Apple's transcriber (`apple`) and each time a Whisper line settled the preview text
/// (`settle`). With `YAP_DEBUG_SEGMENTS=<file>`, records each final Whisper line, with its confidence,
/// compression ratio and audio time, and the filter that dropped it, if any (`segment`). `scripts/settle_replay.py` scores the cuts against the times in Apple's final results
/// and replays the log with other ways of cutting.
enum DebugSettle {
    private static let lock = NSLock()
    private static let file = open("YAP_DEBUG_SETTLE")
    private static let segmentFile = open("YAP_DEBUG_SEGMENTS")

    private static func open(_ variable: String) -> FileHandle? {
        guard let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty,
              FileManager.default.createFile(atPath: path, contents: nil) else { return nil }
        return FileHandle(forWritingAtPath: path)
    }

    static var isEnabled: Bool { file != nil }

    static func segment(_ text: String, start: Double, end: Double, avgLogprob: Float, compressionRatio: Float, dropped: String?) {
        guard segmentFile != nil else { return }
        write([
            "type": "segment", "text": text, "start": start, "end": end, "avgLogprob": Double(avgLogprob),
            "compressionRatio": Double(compressionRatio), "dropped": dropped ?? NSNull(),
        ], to: segmentFile)
    }

    static func apple(_ text: AttributedString, isFinal: Bool) {
        guard isEnabled else { return }
        let runs = text.runs.map { run -> [Any] in
            let range = run.audioTimeRange
            return [String(text[run.range].characters), range?.start.seconds ?? -1, range?.end.seconds ?? -1]
        }
        write(["type": "apple", "final": isFinal, "runs": runs])
    }

    static func settle(_ record: [String: Any]) {
        guard isEnabled else { return }
        write(record.merging(["type": "settle"]) { old, _ in old })
    }

    private static func write(_ object: [String: Any], to file: FileHandle? = file) {
        guard let file else { return }
        // JSONSerialization raises an Objective-C exception, which `try?` can't catch, for an infinite
        // or NaN number, and Whisper can score a segment -inf: write those as null
        let object = object.mapValues { value -> Any in
            if let number = value as? Double, !number.isFinite { return NSNull() }
            return value
        }
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        lock.withLock { file.write(data) }
    }
}
