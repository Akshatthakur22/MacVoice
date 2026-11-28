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
    @Test func successfulRewriteIsUsedWithEdgesPreserved() async throws {
        let backend = FakeBackend(.succeeds("I think we should ship it."))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase(" um i think we should ship it", context: PolishContext())
        #expect(result.text == " I think we should ship it.")
        #expect(backend.callCount == 1)
    }

    @available(macOS 26.0, *)
    @Test func terminalContextNeverCallsBackend() async throws {
        let backend = FakeBackend(.succeeds("ls -la"))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("ls -i dont", context: PolishContext(isTerminal: true))
        #expect(result.text == "ls -i dont")
        #expect(backend.callCount == 0)
    }

    @available(macOS 26.0, *)
    @Test func scratchThatNeverCallsBackend() async throws {
        let backend = FakeBackend(.succeeds("unused"))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("Scratch that.", context: PolishContext())
        #expect(result == PolishedPhrase(text: "", retractsPreviousPhrase: true))
        #expect(backend.callCount == 0)
    }

    @available(macOS 26.0, *)
    @Test func structuralLineBreakNeverCallsBackend() async throws {
        let backend = FakeBackend(.succeeds("unused"))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("First item new line second item", context: PolishContext())
        #expect(result.text.contains("\n"))
        #expect(backend.callCount == 0)
    }

    @available(macOS 26.0, *)
    @Test func unavailableUsesNativeOnlyAndNeverCallsBackend() async throws {
        for availability: AppleIntelligenceAvailability in [.deviceNotEligible, .notEnabled, .modelNotReady, .unsupportedLanguage] {
            let backend = FakeBackend(.succeeds("unused"))
            let polisher = makePolisher(backend: backend, availability: availability)
            let result = try await polisher.polishPhrase("um i think so", context: PolishContext())
            #expect(result.text == "I think so")
            #expect(backend.callCount == 0)
        }
    }

    @available(macOS 26.0, *)
    @Test func backendThrowingFallsBackToNativeSilently() async throws {
        let backend = FakeBackend(.throwsError)
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("um i think so", context: PolishContext())
        #expect(result.text == "I think so")
    }

    @available(macOS 26.0, *)
    @Test func backendTimingOutFallsBackToNativeSilently() async throws {
        let backend = FakeBackend(.neverResponds)
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("um i think so", context: PolishContext())
        #expect(result.text == "I think so")
    }

    @available(macOS 26.0, *)
    @Test func backendConversationalReplyFallsBackToNative() async throws {
        // Reproduces a real failure found testing against the actual on-device
        // model: "so yeah... maybe we could meet tomorrow" came back as "Sure,
        // I'd be happy to meet tomorrow. What time would you like to meet?" -
        // only ~1.2x the input's length, so length alone would have let it
        // through. The phrase check is what catches this one.
        let backend = FakeBackend(.succeeds("Sure, I'd be happy to meet tomorrow. What time would you like to meet?"))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase(
            "so yeah um i was thinking maybe we could like meet tomorrow", context: PolishContext())
        #expect(result.text == "So yeah I was thinking maybe we could like meet tomorrow")
    }

    @available(macOS 26.0, *)
    @Test func backendGarbageOutputFallsBackToNative() async throws {
        // Wildly different length from a short input looks like a hallucinated answer, not a rewrite.
        let backend = FakeBackend(.succeeds(String(repeating: "x", count: 500)))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("um i think so", context: PolishContext())
        #expect(result.text == "I think so")
    }

    @available(macOS 26.0, *)
    @Test func emptyBackendOutputFallsBackToNative() async throws {
        let backend = FakeBackend(.succeeds("   "))
        let polisher = makePolisher(backend: backend)
        let result = try await polisher.polishPhrase("um i think so", context: PolishContext())
        #expect(result.text == "I think so")
    }
}

private final class FakeBackend: OnDeviceRewriteBackend, @unchecked Sendable {
    enum Behavior {
        case succeeds(String)
        case throwsError
        case neverResponds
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
        case .neverResponds:
            try await Task.sleep(for: .seconds(60))
            return text
        }
    }
}

private enum FakeBackendError: Error { case boom }
