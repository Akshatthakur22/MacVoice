import Foundation
import Testing
@testable import VoiceTypingCore
import TypingCore

// @Suite can't carry a type-level @available (the macro rejects it), so the
// macOS 26 gate goes on each member instead; Swift Testing skips a @Test
// whose own availability isn't met on the running OS.
@Suite("AppleIntelligencePolishingTests")
struct AppleIntelligencePolishingTests {
    private let en = Locale(identifier: "en_US")

    @available(macOS 26.0, *)
    private func makePolisher(
        backend: FakeBackend, availability: AppleIntelligenceAvailability = .available
    ) -> AppleIntelligenceTranscriptPolisher {
        AppleIntelligenceTranscriptPolisher(
            native: NativeSwiftTranscriptPolisher(locale: en),
            backend: backend,
            timeout: .milliseconds(200),
            availability: { availability }
        )
    }

    @available(macOS 26.0, *)
    @Test func phrasesGetNativeCleanupOnlyAndNeverCallBackend() async throws {
        let backend = FakeBackend(.succeeds("unused"))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("um i think so", context: PolishContext())
        #expect(result.text == "I think so")
        #expect(backend.callCount == 0)
    }

    @available(macOS 26.0, *)
    @Test func dictationRewriteIsUsedWithEdgesPreserved() async {
        let backend = FakeBackend(.succeeds("I have a meeting at 3 PM."))
        let polisher = makePolisher(backend: backend)
        let result = await polisher.rewriteDictation(" I have a meeting at 4. Sorry, 3 PM.", context: PolishContext())
        #expect(result == " I have a meeting at 3 PM.")
        #expect(backend.callCount == 1)
    }

    @available(macOS 26.0, *)
    @Test func terminalLineBreaksAndUnavailableNeverCallBackend() async {
        let backend = FakeBackend(.succeeds("unused"))
        #expect(await makePolisher(backend: backend).rewriteDictation("ls -la", context: PolishContext(isTerminal: true)) == nil)
        #expect(await makePolisher(backend: backend).rewriteDictation("First item\nSecond item", context: PolishContext()) == nil)
        for availability: AppleIntelligenceAvailability in [.deviceNotEligible, .notEnabled, .modelNotReady, .unsupportedLanguage] {
            #expect(await makePolisher(backend: backend, availability: availability).rewriteDictation("I think so", context: PolishContext()) == nil)
        }
        #expect(backend.callCount == 0)
    }

    @available(macOS 26.0, *)
    @Test func backendFailuresKeepPolishedText() async {
        for behavior: FakeBackend.Behavior in [
            .throwsError, .neverResponds, .succeeds("   "), .succeeds(String(repeating: "x", count: 500)),
            .succeeds("Sure, I'd be happy to meet tomorrow. What time would you like to meet?")
        ] {
            let polisher = makePolisher(backend: FakeBackend(behavior))
            #expect(await polisher.rewriteDictation("So I was thinking maybe we could meet tomorrow", context: PolishContext()) == nil)
        }
    }

    @available(macOS 26.0, *)
    @Test func typesOnceOnReleaseAfterScratchThat() async {
        let output = RecordingOutput()
        let polisher = makePolisher(backend: FakeBackend(.succeeds("Goodbye, everyone.")))
        let coordinator = PolishingCoordinator(engine: output, polisher: polisher, mode: .polished, typesOnFinish: true)
        await coordinator.begin()
        await coordinator.consume("Hello there. Scratch that. Goodbye everyone")
        #expect(output.appended.isEmpty)
        await coordinator.finish()
        #expect(output.appended == [" Goodbye, everyone."])
    }

    @Test func chunksKeepCorrectionsWithWhatTheyCorrect() {
        let long = "We tested the new onboarding flow with twelve people this week and most of them finished it."
        #expect(PolishingCoordinator.chunks(of: long + " Ship it Friday.", minimum: 50) == [long, " Ship it Friday."])
        #expect(PolishingCoordinator.chunks(of: long + " Sorry, ship it Monday.", minimum: 50) == [long + " Sorry, ship it Monday."])
        #expect(PolishingCoordinator.chunks(of: "Short one. Short two.", minimum: 50) == ["Short one. Short two."])
    }

    @available(macOS 26.0, *)
    @Test func finishedChunksAreRewrittenBeforeRelease() async {
        let backend = FakeBackend(.echoes)
        let coordinator = PolishingCoordinator(
            engine: RecordingOutput(), polisher: makePolisher(backend: backend), mode: .polished, typesOnFinish: true)
        await coordinator.begin()
        await coordinator.consume(String(repeating: "We reviewed the quarterly numbers together today. ", count: 4)
                                  + "Then we planned the launch. ")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(backend.callCount == 1) // the finished chunk, while still "speaking"
        await coordinator.finish()
        #expect(backend.callCount == 2) // only the last chunk waited for release
    }

    @available(macOS 26.0, *)
    @Test func failedSessionTypesPolishedTextWithoutRewrite() async {
        let output = RecordingOutput()
        let backend = FakeBackend(.succeeds("unused"))
        let coordinator = PolishingCoordinator(
            engine: output, polisher: makePolisher(backend: backend), mode: .polished, typesOnFinish: true)
        await coordinator.begin()
        await coordinator.consume("um i think so")
        await coordinator.finish(rewrite: false)
        #expect(output.appended == ["I think so"])
        #expect(backend.callCount == 0)
    }
}

private final class RecordingOutput: TypingOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    var appended: [String] { lock.withLock { texts } }
    func append(_ text: String, completion: ((Result<TypingReport, TypingError>) -> Void)?) {
        lock.withLock { texts.append(text) }
    }
    func stop() {}
    func drain() async {}
}

// Each rejected rewrite was produced by the real on-device model.
@Suite("RewriteGuardTests")
struct RewriteGuardTests {
    @Test func acceptsResolvedSelfCorrections() {
        #expect(RewriteGuard.accepts("I have a meeting at 3 PM.", for: "I have a meeting at 4 sorry 3 PM"))
        #expect(RewriteGuard.accepts("The deadline is Thursday.", for: "The deadline is Friday, actually make that Thursday."))
        #expect(RewriteGuard.accepts("Send it to Sarah.", for: "Send it to John, no wait, to Sarah."))
        #expect(RewriteGuard.accepts("We need 6 units.", for: "We need 5 units, I mean 6 units."))
        #expect(RewriteGuard.accepts("Oh, I have a meeting at 3 PM.", for: "Oh I have a meeting at 4 sorry 3 PM"))
        #expect(RewriteGuard.accepts("Meet me on the fourth floor.", for: "Meet me on the third floor sorry fourth floor"))
        #expect(RewriteGuard.accepts("The price is 25 dollars.", for: "The price is 20 dollars sorry 25 dollars"))
    }

    @Test func acceptsOrdinaryCleanup() {
        #expect(RewriteGuard.accepts("We were going to the store.", for: "we was going to the store"))
        #expect(RewriteGuard.accepts("Sorry, I'm late to the meeting.", for: "Sorry I'm late to the meeting."))
        #expect(RewriteGuard.accepts("There is no way we finish this today.", for: "There is no way we finish this today."))
        #expect(RewriteGuard.accepts("Groceries:\n1. Milk\n2. Eggs", for: "Groceries one milk two eggs"))
        #expect(RewriteGuard.accepts("Can you make a list for me:\n1. Milk\n2. Eggs", for: "Can you make a list for me, one milk, two eggs?"))
    }

    @Test func rejectsKeepingTheWrongValue() {
        #expect(!RewriteGuard.accepts("I have a meeting at 4 PM.", for: "I have a meeting at 4 sorry 3 PM"))
        #expect(!RewriteGuard.accepts("My number is 555-1234.", for: "My number is 555 1234 sorry 555 1243"))
        #expect(!RewriteGuard.accepts("Push the changes to main to the dev branch.", for: "Push the changes to main no to the dev branch"))
        #expect(!RewriteGuard.accepts("Oh, I have a meeting at 4 PM. Sorry, 3 PM.", for: "Oh I have a meeting at 4 sorry 3 PM"))
        #expect(!RewriteGuard.accepts("Let's use SQLite, or rather Postgres, for the prototype.",
                                      for: "Let's use Postgres, or rather SQLite, for the prototype"))
    }

    @Test func rejectsAnswersRepliesAndInventedFacts() {
        #expect(!RewriteGuard.accepts("The capital of France is Paris.", for: "What's the capital of France?"))
        #expect(!RewriteGuard.accepts("25 times 4 is 100.", for: "what is 25 times 4"))
        #expect(!RewriteGuard.accepts("No problem at all. What is the report about?", for: "Sorry for the delay on the report."))
        #expect(!RewriteGuard.accepts("I cannot fulfill your request.", for: "I want the blue one no the red one"))
        #expect(!RewriteGuard.accepts("Meeting at 3 PM", for: "Meeting at 3"))
        #expect(!RewriteGuard.accepts("npm install\nnpm run build", for: "Run npm install and then npm run build"))
    }
}

private final class FakeBackend: OnDeviceRewriteBackend, @unchecked Sendable {
    enum Behavior {
        case succeeds(String)
        case throwsError
        case neverResponds
        case echoes
    }

    private let behavior: Behavior
    private let lock = NSLock()
    private var calls = 0
    var callCount: Int { lock.withLock { calls } }

    init(_ behavior: Behavior) { self.behavior = behavior }

    func rewrite(_ text: String) async throws -> String {
        lock.withLock { calls += 1 }
        switch behavior {
        case .succeeds(let value): return value
        case .throwsError: throw FakeBackendError.boom
        case .echoes: return text
        case .neverResponds:
            try await Task.sleep(for: .seconds(60))
            return text
        }
    }
}

private enum FakeBackendError: Error { case boom }
