import Foundation

/// Builds an append-only confirmed transcript from segment-based recognizer
/// results (SpeechTranscriber style): volatile results describe the current
/// segment and may change, and a final result closes the segment.
///
/// Completed words from volatile results are committed early so Verbatim mode
/// can type live. Committed text never ends in whitespace, so when the final
/// result adds punctuation to the last committed word ("world" → "world.") it
/// can still be appended. Every update's `confirmedTranscript` is guaranteed to
/// extend the previous one, which is the contract `TranscriptReconciler` enforces.
public struct ProgressiveTranscriptAssembler: Sendable {
    public private(set) var confirmedText = ""
    private var segmentBase = ""
    private var segmentCommitted = ""
    /// When false, only final results are committed. Polished mode uses this:
    /// it types whole sentences anyway, and waiting keeps the recognizer's
    /// punctuation exact instead of losing it on words already typed.
    public let commitsVolatileWords: Bool
    /// How many consecutive volatile results must agree on a word before it
    /// is committed. 1 commits a word as soon as the next one starts; 2 waits
    /// one more result, so a word the recognizer revises immediately
    /// ("pierl" → "peer") is never typed. Default 1: on the benchmark voices
    /// 2 did not change accuracy and delayed the first word by up to 0.2 s.
    /// Worth re-measuring on real recordings.
    public let volatileAgreement: Int
    /// The complete-word text of the most recent volatile results, newest last.
    private var recentStable: [String] = []

    public init(commitsVolatileWords: Bool = true, volatileAgreement: Int = 1) {
        self.commitsVolatileWords = commitsVolatileWords
        self.volatileAgreement = max(1, volatileAgreement)
    }

    public mutating func reset() {
        confirmedText = ""
        segmentBase = ""
        segmentCommitted = ""
        recentStable = []
    }

    /// Consumes one recognizer result and returns the cumulative update.
    public mutating func receive(text: String, isFinal: Bool) -> SpeechRecognitionUpdate {
        if isFinal {
            let full = Self.reconcileFinalText(
                currentConfirmed: confirmedText,
                segmentBase: segmentBase,
                finalText: text
            )
            confirmedText = full
            segmentBase = full
            segmentCommitted = ""
            recentStable = []
            return SpeechRecognitionUpdate(hypothesis: full, confirmedTranscript: full, isFinal: false, endsSegment: true)
        }

        // A word is complete once whitespace follows it. Commit through the end
        // of the last complete word, excluding the whitespace itself.
        if commitsVolatileWords, let lastSpace = text.lastIndex(where: \.isWhitespace) {
            let latest = String(text[..<lastSpace]).replacingOccurrences(
                of: "\\s+$", with: "", options: .regularExpression
            )
            recentStable.append(latest)
            if recentStable.count > volatileAgreement { recentStable.removeFirst() }
            let stable = recentStable.count < volatileAgreement
                ? ""
                : recentStable.dropLast().reduce(latest) { Self.agreedWords($0, $1) }
            if !stable.allSatisfy(\.isWhitespace),
               stable.hasPrefix(segmentCommitted),
               stable.count > segmentCommitted.count {
                let candidate = Self.join(segmentBase, stable)
                if candidate.hasPrefix(confirmedText) {
                    segmentCommitted = stable
                    confirmedText = candidate
                }
            }
        }
        return SpeechRecognitionUpdate(
            hypothesis: Self.join(segmentBase, text),
            confirmedTranscript: confirmedText,
            isFinal: false
        )
    }

    /// The longest run of whole words that both texts start with, without
    /// trailing whitespace. "the login bug" and "the login but" agree on
    /// "the login".
    static func agreedWords(_ a: String, _ b: String) -> String {
        let a = Array(a), b = Array(b)
        var common = 0
        while common < a.count, common < b.count, a[common] == b[common] { common += 1 }
        var end = common
        while end > 0 {
            let endsWordInA = end == a.count || a[end].isWhitespace
            let endsWordInB = end == b.count || b[end].isWhitespace
            if endsWordInA && endsWordInB { break }
            end -= 1
        }
        while end > 0, a[end - 1].isWhitespace { end -= 1 }
        return String(a[..<end])
    }

    /// The closing update for a stopped session; releases any withheld text.
    public var finalUpdate: SpeechRecognitionUpdate {
        SpeechRecognitionUpdate(hypothesis: confirmedText, confirmedTranscript: confirmedText, isFinal: true)
    }

    /// Joins a finished segment and the next segment's text with exactly one
    /// separating space when neither side already supplies whitespace.
    public static func join(_ base: String, _ text: String) -> String {
        guard let last = base.last, let first = text.first else { return base + text }
        if last.isWhitespace || first.isWhitespace || ",.;:!?)]}".contains(first) {
            return base + text
        }
        return base + " " + text
    }

    /// Reconciles a segment's final text with the words already committed from
    /// volatile results. The result always has `currentConfirmed` as a prefix.
    public static func reconcileFinalText(
        currentConfirmed: String,
        segmentBase: String,
        finalText: String
    ) -> String {
        let proposed = join(segmentBase, finalText)
        if proposed.hasPrefix(currentConfirmed) {
            return proposed
        }

        let committedPart = currentConfirmed.hasPrefix(segmentBase)
            ? currentConfirmed.dropFirst(segmentBase.count)
            : Substring(currentConfirmed)
        let committedWords = committedPart.split(whereSeparator: \.isWhitespace)
        let finalWords = finalText.split(whereSeparator: \.isWhitespace)
        let uncommitted = findUncommittedWords(committedWords: committedWords, finalWords: finalWords)

        // Carry over punctuation the final result attached to the last word we
        // already typed, but only when that word is still at the very end and
        // has no punctuation of its own.
        var punctuation = ""
        let lastMatchedIndex = finalWords.count - uncommitted.count - 1
        if !committedWords.isEmpty, lastMatchedIndex >= 0, lastMatchedIndex < finalWords.count,
           let lastCharacter = currentConfirmed.last,
           !lastCharacter.isWhitespace, !lastCharacter.isPunctuation {
            punctuation = extractTrailingPunctuation(from: finalWords[lastMatchedIndex])
        }

        var result = currentConfirmed + punctuation
        if !uncommitted.isEmpty {
            let needsSpace = !(result.last?.isWhitespace ?? true)
            result += (needsSpace ? " " : "") + uncommitted.joined(separator: " ")
        }
        return result
    }

    private static func extractTrailingPunctuation(from word: Substring) -> String {
        String(word.reversed().prefix(while: \.isPunctuation).reversed())
    }

    public static func findUncommittedWords(
        committedWords: [Substring],
        finalWords: [Substring]
    ) -> [Substring] {
        if committedWords.isEmpty { return finalWords }
        if finalWords.isEmpty { return [] }

        let committed = committedWords.map(alignmentKey)
        let final = finalWords.map(alignmentKey)

        // Fast path: the final result starts with the committed words.
        if final.count >= committed.count, final[..<committed.count].elementsEqual(committed) {
            return Array(finalWords[committed.count...])
        }

        // The recognizer revised words that were already typed ("two" → "to",
        // "post gray" → "Postgres"). Align the typed words to a prefix of the
        // final words by spelling similarity, then append only what follows.
        // Exact-match heuristics here typed the corrected word next to the
        // wrong one ("I want two to go") or skipped real words.
        let end = alignedPrefixEnd(committed: committed, final: final)
        return Array(finalWords[end...])
    }

    /// Lowercased letters and digits only, so "Post-gray," and "postgray" compare equal.
    private static func alignmentKey(_ word: Substring) -> String {
        String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// The number of final words that the committed words stand for, found by
    /// a word-level edit-distance alignment of all committed words against a
    /// prefix of the final words. Similar words substitute cheaply; two typed
    /// words may stand for one final word and vice versa ("post gray" ↔
    /// "Postgres"). Among equally good alignments the shortest prefix wins,
    /// so a doubtful match repeats a word rather than losing one.
    static func alignedPrefixEnd(committed: [String], final: [String]) -> Int {
        let n = committed.count, m = final.count
        // A dissimilar substitution costs slightly more than one insertion or
        // deletion, so an exact match one word later beats a forced pairing.
        let indel = 1.0, dissimilar = 1.1, notMerged = 2.0
        func substitution(_ a: String, _ b: String) -> Double {
            if a == b { return 0 }
            let d = normalizedDistance(a, b)
            return d <= 0.5 ? d : dissimilar
        }
        func merge(_ a: String, _ b: String) -> Double {
            let d = normalizedDistance(a, b)
            return d <= 0.4 ? d : notMerged
        }

        var cost = [[Double]](repeating: [Double](repeating: 0, count: m + 1), count: n + 1)
        for j in 0...m { cost[0][j] = Double(j) * indel }
        for i in 1...n {
            cost[i][0] = Double(i) * indel
            for j in 1...m {
                var best = cost[i - 1][j - 1] + substitution(committed[i - 1], final[j - 1])
                best = min(best, cost[i - 1][j] + indel)
                best = min(best, cost[i][j - 1] + indel)
                if i >= 2 {
                    best = min(best, cost[i - 2][j - 1] + merge(committed[i - 2] + committed[i - 1], final[j - 1]))
                }
                if j >= 2 {
                    best = min(best, cost[i - 1][j - 2] + merge(committed[i - 1], final[j - 2] + final[j - 1]))
                }
                cost[i][j] = best
            }
        }

        var end = 0
        for j in 1...m where cost[n][j] < cost[n][end] - 1e-9 { end = j }
        return end
    }

    /// Character edit distance divided by the longer length, in 0...1.
    static func normalizedDistance(_ a: String, _ b: String) -> Double {
        let longer = max(a.count, b.count)
        guard longer > 0 else { return 0 }
        return Double(editDistance(a, b)) / Double(longer)
    }

    /// Character-level Levenshtein distance.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty, !b.isEmpty else { return max(a.count, b.count) }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1,
                                 previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
