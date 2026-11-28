import AppKit
import Foundation

/// Rewrites near-misses of the user's custom words to their exact spelling:
/// "Kubernets" → "Kubernetes", "graph QL" → "GraphQL", "post-gray" → "Postgres".
///
/// Apple's SpeechTranscriber (the default engine) ignores contextual strings,
/// so this is what makes the custom word list affect what gets typed.
///
/// Guards, so ordinary speech is not rewritten:
/// - Spacing, hyphen, and case differences always count as a match
///   ("Mac voice" → "MacVoice"), except a single real word that only differs
///   in case ("slack" stays lowercase even when "Slack" is listed).
/// - A spelling difference is fixed only when the heard word is not a real
///   word in the dictionary ("oath" is never turned into "OAuth"), and only
///   within a small edit distance that shrinks for shorter terms.
/// - Terms shorter than five letters ("API", "PR") need an exact match.
public struct VocabularyCorrector: Sendable {
    private struct Term: Sendable {
        let text: String
        let key: String
        let tokenCount: Int
    }

    private let terms: [Term]
    private let maxSpan: Int
    private let isDictionaryWord: @Sendable (String) -> Bool

    /// - Parameter isDictionaryWord: Whether a lowercased single word is an
    ///   ordinary word in the dictation language. Defaults to the system
    ///   spell checker.
    public init(words: [String], locale: Locale = .current, isDictionaryWord: (@Sendable (String) -> Bool)? = nil) {
        var seen = Set<String>()
        terms = words.compactMap { word -> Term? in
            let key = Self.key(word)
            guard !key.isEmpty, seen.insert(key).inserted else { return nil }
            return Term(text: word, key: key, tokenCount: max(1, word.split(whereSeparator: \.isWhitespace).count))
        }
        maxSpan = max(3, (terms.map(\.tokenCount).max() ?? 1) + 1)
        self.isDictionaryWord = isDictionaryWord ?? SystemDictionary.checker(for: locale)
    }

    public var isEmpty: Bool { terms.isEmpty }

    public func correct(_ text: String) -> String {
        guard !terms.isEmpty else { return text }
        let tokens = Self.tokens(in: text)
        guard !tokens.isEmpty else { return text }

        var result = ""
        var cursor = text.startIndex
        var index = 0
        while index < tokens.count {
            guard let match = bestMatch(startingAt: index, tokens: tokens, in: text) else {
                index += 1
                continue
            }
            let first = tokens[index], last = tokens[index + match.length - 1]
            result += text[cursor..<first.lowerBound] + match.term.text
            cursor = last.upperBound
            index += match.length
        }
        result += text[cursor...]
        return result
    }

    private func bestMatch(startingAt start: Int, tokens: [Range<String.Index>], in text: String) -> (term: Term, length: Int)? {
        var best: (term: Term, length: Int, distance: Double)?
        var keys: [String] = []
        var hyphenated = true
        for length in 1...maxSpan where start + length <= tokens.count {
            let token = tokens[start + length - 1]
            if length > 1 {
                // Words in one span may be separated only by spaces or hyphens,
                // never by sentence punctuation or an apostrophe.
                let gap = text[tokens[start + length - 2].upperBound..<token.lowerBound]
                guard gap.allSatisfy({ $0 == " " || $0 == "-" || $0 == "\t" }) else { break }
                if gap != "-" { hyphenated = false }
            }
            keys.append(Self.key(text[token]))

            for term in terms {
                guard let distance = acceptedDistance(keys: keys, hyphenated: hyphenated, term: term),
                      best.map({ distance < $0.distance }) ?? true else { continue }
                best = (term, length, distance)
            }
        }
        guard let best, text[tokens[start].lowerBound..<tokens[start + best.length - 1].upperBound] != best.term.text else {
            return nil
        }
        return (best.term, best.length)
    }

    /// The match distance of the words `keys` to `term`, or nil when they must
    /// not be rewritten to it.
    private func acceptedDistance(keys: [String], hyphenated: Bool, term: Term) -> Double? {
        let spanKey = keys.joined()
        if spanKey == term.key {
            // A real word that only differs in case keeps the speaker's case.
            if keys.count == 1, term.tokenCount == 1, isDictionaryWord(spanKey) { return nil }
            return 0
        }
        guard let distance = fuzzyDistance(spanKey, term) else { return nil }
        // Never turn one of the user's other terms into this one.
        if terms.contains(where: { $0.key == spanKey }) { return nil }
        if keys.count == 1 {
            return isDictionaryWord(spanKey) ? nil : distance
        }
        // Several ordinary words ("then flight") are only merged into a term
        // when the recognizer hyphenated them as one word ("post-gray").
        if !hyphenated, keys.allSatisfy(isDictionaryWord) { return nil }
        // Each word must earn its place, so a neighbor is not swallowed
        // ("the Kubernets" matches as "the" + "Kubernetes"). Compare raw
        // edit counts: a normalized distance shrinks as a span grows.
        let edits = ProgressiveTranscriptAssembler.editDistance(spanKey, term.key)
        for shorter in [keys.dropFirst().joined(), keys.dropLast().joined()]
        where ProgressiveTranscriptAssembler.editDistance(shorter, term.key) <= edits {
            return nil
        }
        return distance
    }

    /// Spelling distance within the tolerance for the term's length. Terms
    /// shorter than five letters need an exact match.
    private func fuzzyDistance(_ spanKey: String, _ term: Term) -> Double? {
        let allowed: Double
        switch term.key.count {
        case ..<5: return nil
        case 5..<8: allowed = 0.2
        default: allowed = 0.34
        }
        guard !spanKey.isEmpty else { return nil }
        // Cheap length check before the edit distance.
        let lengthGap = abs(spanKey.count - term.key.count)
        guard Double(lengthGap) / Double(max(spanKey.count, term.key.count)) <= allowed else { return nil }
        let distance = ProgressiveTranscriptAssembler.normalizedDistance(spanKey, term.key)
        return distance <= allowed ? distance : nil
    }

    static func key<S: StringProtocol>(_ text: S) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    private static let tokenRegex = try! NSRegularExpression(pattern: #"[\p{L}\p{N}]+"#)

    private static func tokens(in text: String) -> [Range<String.Index>] {
        tokenRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text)
        }
    }
}

/// Cached, thread-safe lookups against the macOS spell checker.
private enum SystemDictionary {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Bool] = [:]

    static func checker(for locale: Locale) -> @Sendable (String) -> Bool {
        let language = locale.language.languageCode?.identifier ?? "en"
        return { word in
            let cacheKey = language + ":" + word
            if let known = lock.withLock({ cache[cacheKey] }) { return known }
            let valid = lock.withLock {
                let checker = NSSpellChecker.shared
                let misspelled = checker.checkSpelling(
                    of: word, startingAt: 0, language: language, wrap: false,
                    inSpellDocumentWithTag: 0, wordCount: nil)
                return misspelled.location == NSNotFound
            }
            lock.withLock { cache[cacheKey] = valid }
            return valid
        }
    }
}
