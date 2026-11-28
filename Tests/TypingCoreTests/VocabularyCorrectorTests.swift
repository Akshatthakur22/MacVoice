import Foundation
import Testing
@testable import VoiceTypingCore

struct VocabularyCorrectorTests {
    private static let words = ["Kubernetes", "MacVoice", "Redis", "Postgres", "GraphQL", "OAuth",
                                "TestFlight", "Slack", "API", "PR"]
    private static let dictionary: Set<String> = [
        "the", "a", "and", "in", "from", "into", "with", "cluster", "types", "we", "store", "tokens",
        "oath", "author", "posters", "graphical", "slack", "reds", "mac", "voice", "graph", "test",
        "flight", "post", "gray", "endpoint", "me", "some", "cut", "api", "pr", "action",
        "then", "write", "check", "tonight", "now", "to", "deploy", "next", "is", "nodes", "s", "merged"
    ]
    private let corrector = VocabularyCorrector(words: Self.words) { Self.dictionary.contains($0) }

    @Test func fixesNearMissesOfCustomWords() {
        let cases: [(String, String)] = [
            ("The API returns JSON from the Kubernets cluster.", "The API returns JSON from the Kubernetes cluster."),
            ("from the Cubernates cluster", "from the Kubernetes cluster"),
            ("Mac voice types directly", "MacVoice types directly"),
            ("We store the tokens in redis and post-gray.", "We store the tokens in Redis and Postgres."),
            ("The graph QL endpoint", "The GraphQL endpoint"),
            ("The graph UL endpoint", "The GraphQL endpoint"),
            ("with Test Flight tonight", "with TestFlight tonight"),
            ("Kubernets's nodes", "Kubernetes's nodes"),
        ]
        for (input, expected) in cases {
            #expect(corrector.correct(input) == expected)
        }
    }

    @Test func leavesOrdinaryWordsAlone() {
        let unchanged = [
            "The graphical endpoint needs oath before launch.",
            "We store the tokens in ReDs and posters.",
            "Cut me some slack.",
            "with TestFly tonight", // 4 edits from TestFlight: beyond tolerance
            "Action merged the PR.",
            "Write a test, then flight check.",
            "Mac. Voice is next.", // sentence punctuation splits a span
            "",
        ]
        for text in unchanged {
            #expect(corrector.correct(text) == text)
        }
    }

    @Test func shortTermsNeedAnExactMatch() {
        let corrector = VocabularyCorrector(words: ["API", "SDK"]) { _ in false }
        #expect(corrector.correct("call the a p i") == "call the API")
        #expect(corrector.correct("call the APA") == "call the APA")
        #expect(corrector.correct("the sdk docs") == "the SDK docs")
    }

    @Test func systemSpellCheckerKeepsRealWords() {
        let corrector = VocabularyCorrector(words: ["OAuth", "Postgres", "Kubernetes"], locale: Locale(identifier: "en_US"))
        #expect(corrector.correct("an oath and some posters") == "an oath and some posters")
        #expect(corrector.correct("the Kubernets cluster") == "the Kubernetes cluster")
    }

    @Test func polisherAppliesVocabulary() {
        let polisher = NativeSwiftTranscriptPolisher(locale: Locale(identifier: "en_US"), vocabulary: ["Kubernetes"])
        #expect(polisher.polishText("deploy to kubernets now") == "Deploy to Kubernetes now")
    }
}
