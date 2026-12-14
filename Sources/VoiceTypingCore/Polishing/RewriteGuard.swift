import Foundation

/// Decides whether the on-device model's rewrite is safe to type; otherwise
/// the Polished text is typed. Each rule blocks a failure the real model
/// produced in `PolishBenchmark` (answers, refusals, invented AM/PM, keeping
/// the wrong side of "4 sorry 3 PM"). Rejecting is always safe, so it leans strict.
enum RewriteGuard {
    static func accepts(_ rewritten: String, for input: String) -> Bool {
        let output = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, !input.isEmpty else { return false }
        // Inputs reaching the model are single lines. The only restructuring
        // allowed is a numbered list: every line after the first is "N. item".
        let lines = output.split(whereSeparator: \.isNewline)
        guard lines.dropFirst().allSatisfy({ isListItem($0) }) else { return false }
        guard !startsConversationally(output) else { return false }
        // A question stays a question; the model answering it drops the "?".
        // A list is exempt: "can you list for me, one milk, two eggs?" rightly ends in items.
        if lines.count == 1, input.trimmingCharacters(in: .whitespaces).hasSuffix("?"), !output.contains("?") { return false }

        let inputWords = words(in: input)
        // List numbers stand in for spoken "one", "first": not invented numbers.
        let outputWords = words(in: lines.map { $0.replacingOccurrences(of: listMarker, with: "", options: .regularExpression) }
            .joined(separator: " "))
        guard !outputWords.isEmpty else { return false }
        let correction = selfCorrection(in: inputWords)

        // Cleanup only shortens text by dropping repeats; a resolved
        // self-correction legitimately drops much more.
        let ratio = Double(output.count) / Double(input.count)
        guard ratio >= (correction == nil ? 0.6 : 0.3), ratio <= 1.8 else { return false }

        // Grammar fixes may bring in a word or two ("was" -> "were"), but an
        // answer, a reply, or a refusal is mostly new words.
        // Counted per occurrence: "4 sorry 3 PM" -> "4 PM. Sorry, 3 PM" invents a second "PM".
        var unused = Dictionary(inputWords.map { ($0, 1) }, uniquingKeysWith: +)
        let novel = outputWords.filter { word in
            guard let count = unused[word], count > 0 else { return true }
            unused[word] = count - 1
            return false
        }
        let allowedNovel = max(1, Int((Double(outputWords.count) * 0.15).rounded(.up)))
        guard novel.count <= allowedNovel else { return false }
        // A new number, or AM/PM, is an invented fact, never a grammar fix.
        guard !novel.contains(where: { $0.contains(where: \.isNumber) || $0 == "am" || $0 == "pm" }) else { return false }

        // A self-correction must keep the corrected words, and if the model
        // dropped the cue it must also drop the word being replaced
        // ("main no to the dev branch" -> "main to the dev branch").
        if let correction {
            let kept = Set(outputWords)
            guard correction.corrected.allSatisfy(kept.contains) else { return false }
            if !kept.contains(correction.cue), kept.contains(correction.replaced),
               !correction.corrected.contains(correction.replaced) { return false }
            // Reordering flips the meaning: "Postgres, or rather SQLite" -> "SQLite, or rather Postgres".
            let earlier = Set(inputWords.prefix(correction.cueStart))
            if !correction.corrected.contains(correction.replaced),
               let replaced = outputWords.firstIndex(of: correction.replaced),
               let newWord = correction.corrected.first(where: { !earlier.contains($0) }),
               let corrected = outputWords.firstIndex(of: newWord), corrected < replaced { return false }
        }
        return true
    }

    private static let listMarker = #"^\d{1,2}[.)]\s+"#

    static func isListItem<S: StringProtocol>(_ line: S) -> Bool {
        line.range(of: listMarker + #"\S"#, options: .regularExpression) != nil
    }

    /// Lowercased word and number tokens. Apostrophes are dropped and digit
    /// groups joined, so "don't" == "dont" and "12,000" == "12000".
    static func words(in text: String) -> [String] {
        text.replacingOccurrences(of: "(?<=\\d),(?=\\d)", with: "", options: .regularExpression)
            .lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static let singleWordCues: Set<String> = ["sorry", "actually", "wait", "no"]
    private static let twoWordCues: [(String, String)] = [("i", "mean"), ("make", "that"), ("or", "rather")]

    private static let listContinuations: Set<String> = [
        "two", "three", "four", "five", "six", "second", "third", "fourth", "fifth", "sixth", "next", "number"
    ]

    /// A sentence that only makes sense with the one before it: a correction
    /// ("Sorry, 3 PM.") or the next list item ("Second, grapes.").
    static func continuesPrevious(_ sentence: String) -> Bool {
        let words = words(in: sentence)
        guard let first = words.first else { return false }
        return singleWordCues.contains(first) || listContinuations.contains(first)
            || (words.count > 1 && twoWordCues.contains(where: { $0 == (first, words[1]) }))
    }

    /// The last correction cue in the phrase: "at 4 sorry 3 PM" -> replaced
    /// "4", cue "sorry", corrected ["3", "pm"]. A cue opening the phrase
    /// ("Sorry I'm late") isn't a correction.
    static func selfCorrection(in words: [String]) -> (replaced: String, cue: String, corrected: [String], cueStart: Int)? {
        var last: (start: Int, end: Int)?
        for index in words.indices.dropFirst() {
            var end: Int?
            if singleWordCues.contains(words[index]) { end = index }
            if index + 1 < words.count, twoWordCues.contains(where: { $0 == (words[index], words[index + 1]) }) {
                end = index + 1
            }
            guard let end else { continue }
            // Adjacent cues ("no wait", "actually make that") are one cue.
            let start = last.flatMap { $0.end == index - 1 ? $0.start : nil } ?? index
            last = (start, end)
        }
        guard let last, last.end + 1 < words.count else { return nil }
        return (words[last.start - 1], words[last.end], Array(words[(last.end + 1)...]), last.start)
    }

    /// Reply openers the real model produced instead of a rewrite.
    private static let conversationalOpeners: [String] = [
        "sure", "certainly", "of course", "i'd be happy", "i would be happy",
        "i'm sorry", "i am sorry", "i apologize", "as an ai",
        "here's", "here is", "i can help", "i cannot", "i can't",
        "could you please", "can you please", "please provide",
        "what would you like", "let me know", "happy to help", "no problem at all", "i agree", "i understand"
    ]

    private static func startsConversationally(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return conversationalOpeners.contains { lowered.hasPrefix($0) }
    }
}
