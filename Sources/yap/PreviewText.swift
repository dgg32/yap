import CoreMedia
import Foundation
import Speech

// MARK: - PreviewText

/// The text of Apple's transcriber in `ApplePreview`, and where Whisper's final lines cut it. A value
/// with no transcriber, so it can be tested on results made up in a test.
struct PreviewText {
    /// Final results not yet fully covered by Whisper lines. Each has a time for every word.
    private(set) var finals: [AttributedString] = []
    /// The latest volatile result: one time range for its whole text.
    private(set) var volatile = AttributedString()
    /// Characters at the start of `volatile` that final Whisper text already replaced.
    private(set) var volatileConsumed = 0
    private var volatileStart = 0.0
    /// The last `settle` waited (see `mayWait`).
    private var waited = false

    /// Final results at least this many seconds apart are separate utterances. Measured on two VIVANT
    /// clips: those without punctuation between them were 0.48 s apart or more, all of them separate.
    private static let pauseBetweenFinals = 0.3

    /// Takes in a result from Apple's transcriber.
    mutating func update(_ text: AttributedString, isFinal: Bool) {
        if isFinal {
            finals.append(text)
            volatile = AttributedString()
            volatileConsumed = 0
        } else {
            // A volatile result with a new start time follows a final result and starts fresh
            let start = text.runs.compactMap(\.audioTimeRange).first?.start.seconds ?? 0
            if start != volatileStart { volatileConsumed = 0 }
            volatileStart = start
            volatile = text
        }
    }

    /// Recognized text for audio between `start` and `end` seconds, as far as Apple has heard it: words of
    /// final results by their own times, and the volatile result whole if its time range overlaps.
    func text(from start: Double, to end: Double) -> String {
        var text = finals.map { Self.words(in: $0, from: start, to: end) }.joined()
        let ranges = volatile.runs.compactMap(\.audioTimeRange)
        if let first = ranges.first, let last = ranges.last,
           first.start.seconds < end, last.end.seconds > start {
            text += String(volatile.characters).dropFirst(volatileConsumed)
        }
        return text
    }

    /// Recognized text for audio after `time` seconds.
    func text(after time: Double) -> String {
        let text = finals.map { Self.words(in: $0, after: time) }.joined()
            + String(volatile.characters).dropFirst(volatileConsumed)
        return String(text.drop { Self.isPunctuation($0) })
    }

    /// Hides the preview words for audio between `start` and `end`, which Whisper turned into `whisperText`.
    /// Returns the preview's text for that audio (`heard`), and the same text as `fallback` when
    /// Whisper's text is missing most of it.
    ///
    /// Final Apple results have per-character times, so they're cut by time. Volatile results carry a
    /// single time range for the whole text, so the cut is estimated from where `end` falls in that
    /// range, then moved to where Whisper's last letters appear in Apple's text, and to punctuation.
    ///
    /// With `mayWait`, a fallback that would end where Apple's live text ends, mid-sentence, while Apple
    /// is still hearing speech, isn't made yet (`waits`) and nothing changes: the caller tries again
    /// later, from the same `start`, when Apple has heard the rest (BUG.md L9).
    mutating func settle(_ whisperText: String, from start: Double, to end: Double,
                         mayWait: Bool = false) -> (heard: String, fallback: String?, waits: Bool) {
        var waits = false
        // Final results Whisper's text has now covered, unless the fallback waits
        defer { if !waits { finals.removeAll { Self.words(in: $0, after: end).isEmpty } } }
        do {
            func letters(_ text: String) -> Int { text.filter { !Self.isPunctuation($0) }.count }

            // Apple's final results for this audio
            let finalPieces = finals.map { final in
                let after = Self.words(in: final, after: end)
                return (this: String(Self.words(in: final, after: start).dropLast(after.count)), after: after)
            }
            let finalsText = finalPieces.map(\.this).joined()
            // A final result that goes on past `end` without punctuation at the cut is cut mid-sentence.
            // Live, Apple's text at the end of a commit is usually still volatile; in --replay it's all
            // final (BUG.md R15).
            func runsOn(_ this: String, _ after: String) -> Bool {
                guard let last = this.last, let next = after.first else { return false }
                return !Self.isPunctuation(last) && !Self.isPunctuation(next)
            }
            // The cut can also fall between two final results of one sentence (「みま」「せん」, BUG.md R16).
            // Apple often leaves out the punctuation between two utterances too, but then there's a pause.
            let finalRunsOn = finalPieces.contains { runsOn($0.this, $0.after) }
                || zip(finalPieces.indices, finalPieces.indices.dropFirst()).contains { first, second in
                    guard finalPieces[first].after.isEmpty, finalPieces[second].this.isEmpty,
                          runsOn(finalPieces[first].this, finalPieces[second].after),
                          let ended = finals[first].runs.compactMap(\.audioTimeRange).last?.end.seconds,
                          let resumed = finals[second].runs.compactMap(\.audioTimeRange).first?.start.seconds
                    else { return false }
                    return resumed - ended < Self.pauseBetweenFinals
                }

            // Apple's volatile text for this audio, by time estimate
            let characters = Array(volatile.characters)
            // Apple can revise a volatile result to be shorter than what was already consumed
            volatileConsumed = min(volatileConsumed, characters.count)
            let ranges = volatile.runs.compactMap(\.audioTimeRange)
            var estimatedCut = volatileConsumed
            let rangeEnd = ranges.last?.end.seconds
            if let rangeStart = ranges.first?.start.seconds, let rangeEnd, rangeStart < end {
                estimatedCut = rangeEnd <= end
                    ? characters.count
                    : max(volatileConsumed, Self.cutIndex(in: characters, at: (end - rangeStart) / (rangeEnd - rangeStart)))
            }
            let previewText = finalsText + String(characters[volatileConsumed..<estimatedCut])
            let heard = previewText.trimmingCharacters(in: .whitespacesAndNewlines)

            // Even two characters (はい, そう) are a complete reply, but filler alone (ん, っ) is not
            let previewLetters = letters(previewText)
            let previewContent = previewText.filter { !Self.isPunctuation($0) }
            // A short Whisper line in the wrong script ("Mira, Diego" for 未来永劫) while Apple heard Japanese
            // is a mishearing. Longer non-Japanese lines are kept: in a meeting someone may really speak English.
            // Apple must have heard more than a short reply, or an English "OK" would become Apple's 「はい」.
            let wrongScript = Self.hasJapanese(previewText) && !Self.hasJapanese(whisperText)
                && letters(whisperText) <= 12 && previewLetters >= 4
            let fallsBack = previewLetters >= 2 && !previewContent.allSatisfy(WhisperFilter.fillerCharacters.contains)
                && (letters(whisperText) * 2 < previewLetters || wrongScript)

            // A fallback becomes a line of its own, so it shouldn't end mid-sentence, with the rest
            // following as another line (「いくら辰巳さ」 before Whisper's 「いくら辰巳さんが止めたって行くよ」;
            // 「は本」「当にサンクチュアリ」「なのか」 when no speech was detected under music). It's
            // unfinished where the time estimate falls inside Apple's text away from punctuation, or at
            // the end of Apple's text while Apple is still hearing speech. With `mayWait` it waits for
            // the rest (BUG.md L9).
            let atMark = estimatedCut > volatileConsumed
                && (Self.isPunctuation(characters[estimatedCut - 1])
                    || estimatedCut < characters.count && Self.isPunctuation(characters[estimatedCut]))
            let unfinished = estimatedCut > volatileConsumed && !atMark
                && (estimatedCut < characters.count || (rangeEnd ?? 0) >= end - 0.5)

            if fallsBack {
                if mayWait, unfinished || finalRunsOn, end - start < 8 {
                    waits = true
                    waited = true
                    return (heard, nil, true)
                }
                waited = false
                volatileConsumed = estimatedCut
                return (heard, heard, false)
            }

            // After a wait, Whisper's line may start well into what Apple heard: Whisper had nothing for
            // the audio before it. Apple's words there go in front of Whisper's line.
            var missingStart = ""
            if waited {
                let head = String(whisperText.filter { !Self.isPunctuation($0) }.prefix(3))
                if head.count == 3, let match = previewText.range(of: head) {
                    let before = String(previewText[..<match.lowerBound])
                    if letters(before) >= 2 { missingStart = before.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            }
            waited = false

            if letters(whisperText) == 0, unfinished {
                // Whisper heard nothing to replace these words, and they run on: leave them live
            } else if estimatedCut == characters.count || estimatedCut == volatileConsumed {
                volatileConsumed = estimatedCut
            } else {
                // Start from the time estimate. Counting Whisper's letters into Apple's text drifts when
                // the two spell the same words differently (黄金聖闘士, おうごんせいとうし); measured on four
                // drama clips (scripts/settle_replay.py), the time estimate misses by 1.06 letters on
                // average against 2.06 for counting.
                var index = estimatedCut
                // Better: where Whisper's last few letters also appear in Apple's text nearby (0.82)
                let tail = Array(whisperText.filter { !Self.isPunctuation($0) }.suffix(3))
                let lowest = max(volatileConsumed + tail.count, index - 8)
                let highest = min(characters.count, index + 8)
                let candidates = lowest <= highest ? Array(lowest...highest) : []
                if tail.count == 3 {
                    if let match = candidates
                        .filter({ Array(characters[($0 - tail.count)..<$0]) == tail })
                        .min(by: { abs($0 - index) < abs($1 - index) }) {
                        index = match
                    } else if volatileConsumed == 0, finalsText.filter({ !Self.isPunctuation($0) }).hasSuffix(String(tail)) {
                        // Whisper's line ends where Apple's final text does, so the live words are the next
                        // utterance, which this audio only reaches into. Hiding its start lost 「すみま」 and
                        // left 「せん」 as a line (BUG.md R17).
                        return (heard, missingStart.isEmpty ? nil : missingStart + whisperText, false)
                    }
                }
                // Then to punctuation close by, where Apple marks the pause that ended Whisper's sentence
                let nearby = max(volatileConsumed, index - 3)..<min(characters.count, index + 3)
                if let punctuation = nearby
                    .filter({ Self.isPunctuation(characters[$0]) && !characters[$0].isWhitespace })
                    .min(by: { abs($0 + 1 - index) < abs($1 + 1 - index) }) {
                    index = punctuation + 1
                }
                while index < characters.count, Self.isPunctuation(characters[index]) {
                    index += 1
                }
                volatileConsumed = index
            }
            // Whisper's line with Apple's words it was missing at the start, as one line
            return (heard, missingStart.isEmpty ? nil : missingStart + whisperText, false)
        }
    }

    /// Index after which `fraction` of `characters` lies, moved to nearby punctuation where pauses usually fall.
    private static func cutIndex(in characters: [Character], at fraction: Double) -> Int {
        let estimate = Int((Double(characters.count) * fraction).rounded())
        let window = max(0, estimate - 8)..<min(characters.count, estimate + 8)
        let snapped = window
            .filter { isPunctuation(characters[$0]) && !characters[$0].isWhitespace }
            .map { $0 + 1 }
            .min { abs($0 - estimate) < abs($1 - estimate) }
        return min(snapped ?? estimate, characters.count)
    }

    /// True when `text` contains Japanese: CJK punctuation, kana (including half-width) or kanji.
    static func hasJapanese(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            switch $0.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x3FFFD:
                true
            default:
                false
            }
        }
    }

    private static func isPunctuation(_ character: Character) -> Bool {
        character.isPunctuation || character.isWhitespace || character.isSymbol
    }

    private static func words(in text: AttributedString, from start: Double, to end: Double) -> String {
        var result = ""
        for run in text.runs {
            guard let range = run.audioTimeRange else { continue }
            let middle = (range.start.seconds + range.end.seconds) / 2
            if middle > start, middle < end { result += String(text[run.range].characters) }
        }
        return result
    }

    private static func words(in text: AttributedString, after time: Double) -> String {
        var result = ""
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let range = run.audioTimeRange {
                // Keep words that are mostly after the cut
                if (range.start.seconds + range.end.seconds) / 2 > time { result += piece }
            } else if !result.isEmpty {
                // Untimed text (like punctuation) follows the word before it
                result += piece
            }
        }
        return result
    }
}
