import Foundation
import TypingCore

/// Serializes phrase cleanup and TypingCore commits. Recognition can continue
/// while one phrase is being polished; phrases are committed in source order.
public actor PolishingCoordinator {
    private let engine: any TypingOutput
    private let polisher: any TranscriptPolisher
    private let mode: PolishingMode
    /// How many confirmed phrases may queue up behind the polisher before the
    /// rest of the session is typed verbatim rather than silently dropped.
    private let maxPendingPhrases: Int
    /// Hold all text until `finish()`, then type it in one go after
    /// `TranscriptPolisher.rewriteDictation` (AI mode).
    private let typesOnFinish: Bool
    private var buffer = PhraseBuffer()
    private var pending: [String] = []
    private var processing = false
    private var forceVerbatim = false
    private var insertion = InsertionContext.unknown
    /// Text state this dictation has produced, used to decide whether the next
    /// phrase starts a sentence and to restore after "scratch that".
    private struct TypedState {
        var lastCharacter: Character?
        var lastVisibleCharacter: Character?
        var hasTypedPhrase = false
        var text = ""
    }
    private var typed = TypedState()
    private var typedBeforeLastPhrase = TypedState()
    /// Background rewrites of finished chunks, keyed by chunk text, so on
    /// release only the last chunk still waits for the model.
    private var rewrites: [String: Task<String?, Never>] = [:]
    private var generation: UInt64 = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    public var onError: ((Error) -> Void)?
    public var onTypingFailure: ((Error) -> Void)?
    public var onQueuePressure: (() -> Void)?

    public init(engine: any TypingOutput, polisher: any TranscriptPolisher, mode: PolishingMode, maxPendingPhrases: Int = 16,
                typesOnFinish: Bool = false) {
        self.engine = engine
        self.polisher = polisher
        self.mode = mode
        self.maxPendingPhrases = maxPendingPhrases
        self.typesOnFinish = typesOnFinish
    }

    public func begin(context: InsertionContext = .unknown) {
        generation &+= 1
        buffer = PhraseBuffer()
        pending.removeAll()
        forceVerbatim = false
        insertion = context
        typed = TypedState()
        typedBeforeLastPhrase = TypedState()
        rewrites.values.forEach { $0.cancel() }
        rewrites.removeAll()
        if typesOnFinish { polisher.prewarm() }
    }
    public func setQueuePressureHandler(_ handler: (() -> Void)?) { onQueuePressure = handler }
    public func setErrorHandler(_ handler: ((Error) -> Void)?) { onError = handler }
    public func setTypingFailureHandler(_ handler: ((Error) -> Void)?) { onTypingFailure = handler }

    /// - Parameter endsSegment: The recognizer finalized a segment; type the
    ///   buffered text now rather than waiting for sentence punctuation that is
    ///   followed by more speech.
    public func consume(_ delta: String, endsSegment: Bool = false) {
        guard !delta.isEmpty || endsSegment else { return }
        if mode == .verbatim {
            engine.append(delta, completion: { [weak self] result in
                if case .failure(let error) = result { Task { await self?.onTypingFailure?(error) } }
            })
            return
        }
        var phrases = buffer.append(delta)
        if endsSegment, let tail = buffer.flush() { phrases.append(tail) }
        enqueue(phrases)
    }

    /// - Parameter rewrite: False after a failure: type what was recognized without the AI pass.
    public func finish(rewrite: Bool = true) async {
        if mode == .polished, let tail = buffer.flush() { enqueue([tail]) }
        await drain()
        guard typesOnFinish else { return }
        let ticket = generation
        var text = ""
        for (index, chunk) in Self.chunks(of: typed.text).enumerated() {
            guard rewrite, !forceVerbatim else { text += chunk; continue }
            let task = rewrites[chunk] ?? rewriteTask(chunk, isFirst: index == 0)
            var piece = await task.value ?? chunk
            // Text after a numbered list starts on its own line.
            if let lastLine = text.split(whereSeparator: \.isNewline).last, RewriteGuard.isListItem(lastLine),
               !piece.hasPrefix("\n") {
                piece = "\n" + piece.drop(while: { $0 == " " })
            }
            text += piece
        }
        guard ticket == generation, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        engine.append(text, completion: { [weak self] result in
            if case .failure(let error) = result { Task { await self?.onTypingFailure?(error) } }
        })
    }

    private func enqueue(_ phrases: [String]) {
        guard !phrases.isEmpty else { return }
        pending.append(contentsOf: phrases)
        if pending.count > maxPendingPhrases {
            // Preserve every confirmed phrase and order. Stop accepting more
            // audio; queued phrases use originals if inference is falling behind.
            forceVerbatim = true
            onQueuePressure?()
        }
        processNextIfNeeded()
    }

    private func processNextIfNeeded() {
        guard !processing, !pending.isEmpty else { completeDrainIfNeeded(); return }
        processing = true
        let phrase = pending.removeFirst()
        let ticket = generation
        Task { await process(phrase, ticket: ticket) }
    }

    private func process(_ phrase: String, ticket: UInt64) async {
        var result = PolishedPhrase(text: phrase)
        if !forceVerbatim {
            do { result = try await polisher.polishPhrase(phrase, context: polishContext()) }
            catch {
                forceVerbatim = true
                onError?(error)
            }
        }
        guard ticket == generation else { processing = false; processNextIfNeeded(); return }

        if result.retractsPreviousPhrase && typed.hasTypedPhrase {
            if !typesOnFinish { engine.retractLastAppend() }
            typed = typedBeforeLastPhrase
            typed.hasTypedPhrase = false // one level of "scratch that"
        }

        var output = result.text
        // After a spoken "new line", the next phrase must not start with a space.
        if let last = typed.lastCharacter, last == "\n" || last == "\u{2028}" {
            output = String(output.drop(while: { $0 == " " || $0 == "\t" }))
        }
        if !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            typedBeforeLastPhrase = typed
            typed.lastCharacter = output.last
            typed.lastVisibleCharacter = output.last(where: { $0 != " " && $0 != "\t" })
            typed.hasTypedPhrase = true
            typed.text += output
            if typesOnFinish {
                for (index, chunk) in Self.chunks(of: typed.text).dropLast().enumerated() where rewrites[chunk] == nil {
                    rewrites[chunk] = rewriteTask(chunk, isFirst: index == 0)
                }
            }
            if !typesOnFinish {
                engine.append(output, completion: { [weak self] result in
                    if case .failure(let error) = result { Task { await self?.onTypingFailure?(error) } }
                })
            }
        }
        processing = false
        processNextIfNeeded()
    }

    private func rewriteTask(_ chunk: String, isFirst: Bool) -> Task<String?, Never> {
        let polisher = self.polisher
        let context = PolishContext(startsSentence: !isFirst || !insertion.continuesSentence, isTerminal: insertion.isTerminal)
        return Task { await polisher.rewriteDictation(chunk, context: context) }
    }

    /// Groups sentences into chunks of at least `minimum` characters. A
    /// sentence continuing the previous one (a correction, the next list
    /// item) never starts a chunk, so it is rewritten together with it. Every chunk but the
    /// last is final: later text cannot change it.
    static func chunks(of text: String, minimum: Int = 120) -> [String] {
        var buffer = PhraseBuffer()
        var sentences = buffer.append(text)
        if let tail = buffer.flush() { sentences.append(tail) }
        var chunks: [String] = []
        var current = ""
        for sentence in sentences {
            if current.count >= minimum, !RewriteGuard.continuesPrevious(sentence) {
                chunks.append(current)
                current = ""
            }
            current += sentence
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private func polishContext() -> PolishContext {
        let startsSentence: Bool
        if let last = typed.lastVisibleCharacter {
            startsSentence = ".!?。！？।-\n\u{2028}".contains(last)
        } else {
            startsSentence = !insertion.continuesSentence
        }
        return PolishContext(startsSentence: startsSentence, isTerminal: insertion.isTerminal)
    }

    private func drain() async {
        if !processing && pending.isEmpty { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    private func completeDrainIfNeeded() {
        guard !processing, pending.isEmpty else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
