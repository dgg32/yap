import ArgumentParser
import Foundation

// MARK: - ReadingCheck

/// `yap reading`: reads lines of Japanese the way `--reading` does, to measure and compare readings
/// without audio. Not listed in the help; it's for development (see README, "Checking readings").
///
/// Each line of the file is either `text` or `text<TAB>expected reading`. Expected lines are scored and
/// the wrong ones listed; the rest are printed as `text<TAB>reading`, for diffing a corpus before and
/// after a change, as jp-reader does with its novel and news corpora. A file in the format of
/// `Tests/readings.txt` is read for its `--- original` sections only.
struct ReadingCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reading",
        abstract: "Print or score the hiragana readings of lines of Japanese (development aid).",
        shouldDisplay: false
    )

    @Argument(help: "A file of lines: `text`, or `text<TAB>expected reading` to score.")
    var file: String

    @Flag(help: "Have the LLM read the lines, as with --reading and --translator llm or --correct. Costs one request per line.")
    var llm = false

    @Option(help: "A vocabulary file, as for yap listen; its readings (一輝=かずき) are pinned.")
    var vocabulary: String?

    @MainActor mutating func run() async throws {
        let contents = try String(contentsOfFile: file, encoding: .utf8)
        let terms = try vocabulary.map { Vocabulary(parsing: try String(contentsOfFile: $0, encoding: .utf8)) } ?? Vocabulary()
        let lines = Self.lines(in: contents)
        let config = llm ? try LLMTranslator.Config.load() : nil

        // A passage is read in order, as one session; scored cases are unrelated, so each starts fresh
        func translator() -> LLMTranslator? {
            config.map { LLMTranslator(config: $0, source: Locale(identifier: "ja-JP"), target: nil, readings: true, vocabulary: terms) }
        }
        let session = translator()
        var scored = 0, right = 0, fellBack = 0
        for line in lines {
            var reading = JapaneseReading.hiragana(line.text, pins: terms.readings)
            if let llm = line.expected == nil ? session : translator() {
                do {
                    if let aligned = try await llm.process(line.text).reading {
                        reading = aligned.reading
                    } else {
                        fellBack += 1
                    }
                } catch {
                    FileHandle.standardError.write(Data("\(line.text): \(error.localizedDescription)\n".utf8))
                    fellBack += 1
                }
            }
            guard let expected = line.expected else {
                print("\(line.text)\t\(reading)")
                continue
            }
            scored += 1
            if Self.normalized(reading) == Self.normalized(expected) {
                right += 1
            } else {
                print("✗ \(line.text)\n    got      \(reading)\n    expected \(expected)")
            }
        }
        if scored > 0 {
            print("\(right)/\(scored) right (\(llm ? "LLM" : "dictionary")\(llm && fellBack > 0 ? ", \(fellBack) fell back to the dictionary" : ""))")
        } else if llm, fellBack > 0 {
            FileHandle.standardError.write(Data("\(fellBack) of \(lines.count) lines fell back to the dictionary's reading.\n".utf8))
        }
        if llm, let session, !session.sessionReadings.isEmpty {
            FileHandle.standardError.write(Data("Readings remembered: \(session.sessionReadings.map { "\($0.text)=\($0.reading)" }.joined(separator: "、"))\n".utf8))
        }
    }

    /// The lines to read, with their expected reading if given.
    static func lines(in contents: String) -> [(text: String, expected: String?)] {
        let all = contents.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let isCorpus = all.contains { $0.hasPrefix("===") }
        var inOriginal = !isCorpus
        var result: [(String, String?)] = []
        for line in all where !line.isEmpty && !line.hasPrefix("#") {
            if isCorpus, line.hasPrefix("===") || line.hasPrefix("---") {
                inOriginal = line.hasPrefix("---") && line.dropFirst(3).trimmingCharacters(in: .whitespaces) == "original"
                continue
            }
            guard inOriginal else { continue }
            let parts = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            result.append((parts[0], parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil))
        }
        return result
    }

    /// Readings compared as hiragana letters and digits, without punctuation or spaces.
    static func normalized(_ reading: String) -> String {
        String(JapaneseReading.foldKatakana(reading).filter { $0.isLetter || $0.isNumber })
    }
}
