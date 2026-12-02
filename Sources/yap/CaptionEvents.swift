import Foundation

// MARK: - CaptionEvents

/// Machine-readable caption output for `yap listen --event-stream`, which `yap web` reads: one JSON
/// object per line on stdout instead of the terminal's redrawn text.
///
/// - `{"type":"status","state":"listening"}` once audio is being transcribed.
/// - `{"type":"live","final":"…","tentative":"…"}` whenever the line in progress changes: its final
///   text so far and the in-progress words after it.
/// - `{"type":"line","id":3,"text":"…"}` when a line ends. Ids count up from 1.
/// - `{"type":"note","line":3,"kind":"correction|reading|translation","text":"…"}` as a line's notes
///   arrive, after the line. A reading carries `ruby`: `[[text, reading]]` pieces, where the reading
///   is present only for kanji.
/// - `{"type":"notesDone","line":3}` once a line has all the notes it will get.
final class CaptionEvents: @unchecked Sendable {
    /// Set when `--event-stream` is on.
    nonisolated(unsafe) static var current: CaptionEvents?

    private let lock = NSLock()
    private var linesEnded = 0

    func status(_ state: String) {
        emit(["type": "status", "state": state])
    }

    func live(final: String, tentative: String) {
        emit(["type": "live", "final": final, "tentative": tentative])
    }

    /// Reports an ended line and returns its id.
    @discardableResult
    func lineEnded(_ text: String) -> Int {
        let id = lock.withLock {
            linesEnded += 1
            return linesEnded
        }
        emit(["type": "line", "id": id, "text": text])
        return id
    }

    func note(line: Int, kind: String, text: String, ruby: [[String]]? = nil) {
        var event: [String: Any] = ["type": "note", "line": line, "kind": kind, "text": text]
        if let ruby { event["ruby"] = ruby }
        emit(event)
    }

    func notesDone(line: Int) {
        emit(["type": "notesDone", "line": line])
    }

    private func emit(_ event: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        lock.withLock {
            FileHandle.standardOutput.write(data)
        }
    }
}

extension AlignedReading {
    /// The pieces as `[text, reading]` pairs for ruby, with the reading only on kanji runs.
    var ruby: [[String]] {
        var result: [[String]] = []
        for piece in pieces {
            if piece.isKanji {
                result.append([piece.text, piece.reading])
            } else if let last = result.last, last.count == 1 {
                // Text without a reading joins the text before it
                result[result.count - 1] = [last[0] + piece.text]
            } else {
                result.append([piece.text])
            }
        }
        return result
    }
}
