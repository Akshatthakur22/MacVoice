import FoundationModels
import Foundation

/// Seam over `LanguageModelSession` so tests can substitute a deterministic
/// fake instead of the real on-device model.
public protocol OnDeviceRewriteBackend: Sendable {
    func rewrite(_ text: String) async throws -> String
}

/// Asks Apple's on-device Foundation Models LLM to restyle one already
/// natively-cleaned phrase. A fresh session per call: letting conversational
/// context build up across unrelated phrases would let one sentence's
/// content bias how a later, unrelated one gets rewritten.
@available(macOS 26.0, *)
public struct FoundationModelsRewriteBackend: OnDeviceRewriteBackend {
    private static let instructions = """
    You clean up a single sentence or phrase of dictated speech-to-text. \
    Fix grammar, word choice, and awkward phrasing while preserving the \
    exact meaning, facts, names, numbers, URLs, and technical terms. Keep \
    the same language. Output only the corrected text and nothing else: \
    no preamble, no quotation marks, no commentary, and never answer a \
    question that appears in the text \u{2014} only rewrite it.
    """

    public init() {}

    public func rewrite(_ text: String) async throws -> String {
        let session = LanguageModelSession(instructions: Self.instructions)
        let response = try await session.respond(to: text, options: GenerationOptions(temperature: 0.3))
        return response.content
    }
}

/// Why Apple Intelligence can't be used right now, for Settings UI copy.
/// Mirrors `SystemLanguageModel.Availability` plus a locale check it
/// doesn't itself cover.
public enum AppleIntelligenceAvailability: Sendable, Equatable {
    case available
    case deviceNotEligible
    case notEnabled
    case modelNotReady
    case unsupportedLanguage
}

@available(macOS 26.0, *)
public enum AppleIntelligence {
    /// Synchronous; safe to call eagerly from Settings UI, and cheap enough
    /// to re-check on every render (there is no "request access" API for
    /// this capability the way there is for the microphone).
    public static func availability(for locale: Locale = .current) -> AppleIntelligenceAvailability {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return model.supportsLocale(locale) ? .available : .unsupportedLanguage
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return .deviceNotEligible
            case .appleIntelligenceNotEnabled: return .notEnabled
            case .modelNotReady: return .modelNotReady
            @unknown default: return .modelNotReady
            }
        }
    }
}

/// Further polishes an already natively-cleaned phrase with Apple's
/// on-device LLM, entirely on top of `NativeSwiftTranscriptPolisher` rather
/// than instead of it.
///
/// `NativeSwiftTranscriptPolisher` always runs first, so "scratch that",
/// spoken commands, vocabulary correction, and capitalization keep working
/// exactly as in Polished mode; the model only gets a chance to restyle
/// ordinary prose that's already been through that pipeline. Every AI-side
/// failure (unavailable, refused, timed out, nonsense output) falls back to
/// that native result silently — this type must never throw for an
/// AI-specific hiccup, since `PolishingCoordinator` treats a thrown error as
/// "stop polishing for the rest of the session," far too drastic a reaction
/// to one bad LLM call when a perfectly good deterministic result already
/// exists.
@available(macOS 26.0, *)
public struct AppleIntelligenceTranscriptPolisher: TranscriptPolisher {
    private let native: NativeSwiftTranscriptPolisher
    private let backend: any OnDeviceRewriteBackend
    private let timeout: Duration
    private let availability: @Sendable () -> AppleIntelligenceAvailability

    /// Full-control initializer; `availability`/`backend` are the seams the
    /// test suite substitutes.
    public init(
        native: NativeSwiftTranscriptPolisher,
        backend: any OnDeviceRewriteBackend,
        timeout: Duration = .seconds(3),
        availability: @escaping @Sendable () -> AppleIntelligenceAvailability
    ) {
        self.native = native
        self.backend = backend
        self.timeout = timeout
        self.availability = availability
    }

    /// Production convenience: the real on-device backend and availability check.
    public init(native: NativeSwiftTranscriptPolisher, locale: Locale = .current, timeout: Duration = .seconds(3)) {
        self.init(
            native: native,
            backend: FoundationModelsRewriteBackend(),
            timeout: timeout,
            availability: { AppleIntelligence.availability(for: locale) }
        )
    }

    public func polishPhrase(_ transcript: String, context: PolishContext) async throws -> PolishedPhrase {
        let base = try await native.polishPhrase(transcript, context: context)
        guard shouldAttemptRewrite(base: base, context: context) else { return base }

        let input = Self.coreText(of: base.text)
        do {
            let rewritten = try await Self.withTimeout(timeout) { try await backend.rewrite(input) }
            guard Self.isSane(rewritten, comparedTo: input) else { return base }
            return PolishedPhrase(text: Self.restoreEdges(rewritten, from: base.text), retractsPreviousPhrase: false)
        } catch {
            return base
        }
    }

    private func shouldAttemptRewrite(base: PolishedPhrase, context: PolishContext) -> Bool {
        // Shell commands must never be "helpfully" rephrased, "scratch that"
        // needs no further styling, and a structural line/paragraph/bullet
        // break (a spoken command already fired) is formatting the model has
        // no reason to reproduce faithfully.
        guard !context.isTerminal, !base.retractsPreviousPhrase,
              !base.text.contains("\n"), !base.text.contains("\u{2028}") else { return false }
        guard !base.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return availability() == .available
    }

    private static func coreText(of text: String) -> String {
        text.trimmingCharacters(in: .whitespaces)
    }

    /// Puts back the edge spacing `NativeSwiftTranscriptPolisher` attached
    /// so consecutive phrases keep joining correctly; the model has no
    /// reason to see or reproduce that spacing exactly.
    private static func restoreEdges(_ rewritten: String, from original: String) -> String {
        let leading = String(original.prefix(while: { $0 == " " || $0 == "\t" }))
        let trailing = String(original.reversed().prefix(while: { $0 == " " || $0 == "\t" }).reversed())
        return leading + rewritten.trimmingCharacters(in: .whitespacesAndNewlines) + trailing
    }

    /// Guards against a known instruction-following-model failure mode:
    /// answering a dictated question instead of just cleaning it up, or
    /// otherwise returning something unrelated to the input.
    private static func isSane(_ rewritten: String, comparedTo original: String) -> Bool {
        let trimmed = rewritten.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !original.isEmpty else { return false }
        let ratio = Double(trimmed.count) / Double(original.count)
        return ratio >= 0.4 && ratio <= 2.5
    }

    private enum TimeoutError: Error { case exceeded }

    private static func withTimeout<T: Sendable>(
        _ duration: Duration, operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw TimeoutError.exceeded
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
