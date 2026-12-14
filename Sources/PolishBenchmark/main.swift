import Darwin
import Foundation
import TypingCore
import VoiceTypingCore

// AI-mode polishing benchmark. Runs each case in Benchmarks/polish.tsv through
// the same phrase splitting the app uses, then through both the native
// (Polished) and Apple Intelligence (AI) polishers, with the real on-device
// model. Needs macOS 26 with Apple Intelligence turned on.
//
// Each AI result is graded:
//   correct   matches the expected text (case and punctuation ignored)
//   fallback  identical to what Polished mode types: no gain, but no harm
//   wrong     anything else: AI mode typed something the speaker didn't mean
//
// Usage:
//   swift run -c release PolishBenchmark [--cases=Benchmarks/polish.tsv]
//       [--category=NAME] [--verbose]
//
// Prints a per-category table and one machine-readable "RESULT" line.

@main
enum PolishBenchmark {
    static func main() async {
        guard #available(macOS 26.0, *) else {
            fputs("PolishBenchmark needs macOS 26.\n", stderr)
            exit(1)
        }
        do { try await run() } catch {
            fputs("PolishBenchmark failed: \(error)\n", stderr)
            exit(1)
        }
    }

    struct Case {
        let category: String
        let input: String
        let expected: [String]
    }

    enum Verdict: String { case correct, fallback, wrong }

    @available(macOS 26.0, *)
    static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let path = option("--cases", args) ?? "Benchmarks/polish.tsv"
        let onlyCategory = option("--category", args)
        let verbose = args.contains("--verbose")

        let availability = AppleIntelligence.availability(for: Locale(identifier: "en_US"))
        guard availability == .available else {
            fputs("Apple Intelligence is not available on this Mac (\(availability)).\n", stderr)
            exit(1)
        }

        let cases = try loadCases(path).filter { onlyCategory == nil || $0.category == onlyCategory }
        let locale = Locale(identifier: "en_US")
        let native = NativeSwiftTranscriptPolisher(locale: locale)
        let ai = AppleIntelligenceTranscriptPolisher(native: native, locale: locale)

        var tally: [String: [Verdict: Int]] = [:]
        var order: [String] = []
        var latencies: [Double] = []
        for testCase in cases {
            let nativeText = try await polish(testCase.input, with: native)
            let start = Date()
            let aiText = try await polish(testCase.input, with: ai)
            latencies.append(Date().timeIntervalSince(start))

            let verdict: Verdict
            if testCase.expected.contains(where: { normalized($0) == normalized(aiText) }) {
                verdict = .correct
            } else if normalized(aiText) == normalized(nativeText) {
                verdict = .fallback
            } else {
                verdict = .wrong
            }
            if tally[testCase.category] == nil { order.append(testCase.category) }
            tally[testCase.category, default: [:]][verdict, default: 0] += 1

            if verbose || verdict == .wrong {
                print("[\(verdict.rawValue.uppercased())] \(testCase.category): \(testCase.input)")
                print("    AI:       \(aiText)")
                if verdict != .correct { print("    expected: \(testCase.expected.joined(separator: " | "))") }
                if verbose && verdict != .correct { print("    Polished: \(nativeText)") }
            }
        }

        print("")
        print("category          correct  fallback  wrong")
        var totals: [Verdict: Int] = [:]
        for category in order {
            let row = tally[category] ?? [:]
            for (verdict, count) in row { totals[verdict, default: 0] += count }
            print(category.padding(toLength: 17, withPad: " ", startingAt: 0)
                  + String(format: " %7d  %8d  %5d", row[.correct] ?? 0, row[.fallback] ?? 0, row[.wrong] ?? 0))
        }
        let total = cases.count
        let correct = totals[.correct] ?? 0, fallback = totals[.fallback] ?? 0, wrong = totals[.wrong] ?? 0
        print("TOTAL            " + String(format: " %7d  %8d  %5d   (of %d)", correct, fallback, wrong, total))
        let sorted = latencies.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p90 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        print(String(format: "AI latency per case: median %.2fs, p90 %.2fs", median, p90))
        print("RESULT cases=\(total) correct=\(correct) fallback=\(fallback) wrong=\(wrong) "
              + String(format: "median_s=%.2f p90_s=%.2f", median, p90))
    }

    /// Runs the input through the app's own `PolishingCoordinator` in AI
    /// mode's type-on-release setup, as if it were one dictation.
    static func polish(_ input: String, with polisher: any TranscriptPolisher) async throws -> String {
        let output = CollectedText()
        let coordinator = PolishingCoordinator(engine: output, polisher: polisher, mode: .polished, typesOnFinish: true)
        await coordinator.begin()
        await coordinator.consume(input)
        await coordinator.finish()
        return output.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Case-, punctuation- and apostrophe-insensitive form; "12,000" == "12000".
    static func normalized(_ text: String) -> String {
        let noThousands = text.replacingOccurrences(of: "(?<=\\d),(?=\\d)", with: "", options: .regularExpression)
        // Line breaks count, so a list typed inline does not pass as a list.
        return noThousands.replacingOccurrences(of: "\n", with: " newline ").lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
    }

    static func loadCases(_ path: String) throws -> [Case] {
        try String(contentsOfFile: path, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { line in
                let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 3 else { throw BenchmarkError.badLine(String(line)) }
                let expected = fields[2].components(separatedBy: " | ")
                    .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\n", with: "\n") }
                return Case(category: fields[0], input: fields[1], expected: expected)
            }
    }

    static func option(_ name: String, _ args: [String]) -> String? {
        args.first(where: { $0.hasPrefix(name + "=") }).map { String($0.dropFirst(name.count + 1)) }
    }

    enum BenchmarkError: Error { case badLine(String) }
}

private final class CollectedText: TypingOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var collected = ""
    var text: String { lock.withLock { collected } }
    func append(_ text: String, completion: ((Result<TypingReport, TypingError>) -> Void)?) {
        lock.withLock { collected += text }
    }
    func stop() {}
    func drain() async {}
}
