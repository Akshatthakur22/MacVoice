import Foundation
import TypingCore

public enum VoiceTypingState: Equatable, Sendable {
    case idle
    case starting
    case listening
    case stopping
    case failed(String)
}

public enum VoiceTypingSessionError: Error, LocalizedError {
    case invalidState(VoiceTypingState)
    case audioBufferOverrun
    case polishingBacklog

    public var errorDescription: String? {
        switch self {
        case .invalidState(let state): return "Cannot start voice typing while in state \(state)."
        case .audioBufferOverrun: return "Audio processing fell behind microphone capture; the session was stopped to avoid silently dropping speech."
        case .polishingBacklog: return "Text cleanup fell behind speech; dictation stopped after typing everything recognized so far."
        }
    }
}

/// Connects microphone frames, a replaceable recognizer, stable transcript
/// deltas, and the existing append-only TypingCore API.
public actor VoiceTypingSession {
    public private(set) var state: VoiceTypingState = .idle
    public var onStateChange: ((VoiceTypingState) -> Void)?
    public var onWarning: ((String) -> Void)?

    private enum CleanupResult {
        case stopped
        case failed(String)
    }

    private let audioCapture: any AudioCapturing
    private let recognizer: any SpeechRecognizer
    private let typingOutput: any TypingOutput
    private let polishingMode: PolishingMode
    private let polishingCoordinator: PolishingCoordinator
    private let typesOnFinish: Bool
    /// Verbatim mode skips the polisher (it is meant to send the recognizer's
    /// words essentially unchanged), so without this, custom vocabulary had no
    /// way to take effect: Apple's SpeechTranscriber ignores the recognizer's
    /// contextual-strings hint (see `AppleSpeechAnalyzerRecognizer`), and the
    /// polisher that would otherwise fix a near-miss never runs. Corrects only
    /// the delta just confirmed, so a custom term split across two deltas by
    /// the live word-by-word stream can still be missed; Polished mode, which
    /// corrects whole phrases, does not have that gap.
    private let vocabularyCorrector: VocabularyCorrector
    private var reconciler = TranscriptReconciler()
    private var audioContinuation: AsyncStream<PCMFrame>.Continuation?
    private var updateContinuation: AsyncStream<SpeechRecognitionUpdate>.Continuation?
    private var audioTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var recognizerStartTask: Task<Void, Error>?
    private var cleanupTask: Task<Void, Never>?
    private var cleanupGeneration: UInt64 = 0
    private var cleanupResult: CleanupResult?
    private var generation: UInt64 = 0
    private let captureTailSeconds: Double

    /// - Parameter captureTailSeconds: How long the microphone keeps recording
    ///   after `stop()`. People release the shortcut while still finishing the
    ///   last syllable; closing the microphone at once clipped the last word.
    /// - Parameter typesOnFinish: Type nothing while listening; type the
    ///   whole dictation once, after the polisher's whole-dictation rewrite, on stop.
    public init(audioCapture: any AudioCapturing, recognizer: any SpeechRecognizer, typingEngine: any TypingOutput,
                polisher: any TranscriptPolisher = PassthroughTranscriptPolisher(),
                polishingMode: PolishingMode = .verbatim,
                typesOnFinish: Bool = false,
                captureTailSeconds: Double = 0.3,
                vocabularyCorrector: VocabularyCorrector = VocabularyCorrector(words: [])) {
        self.captureTailSeconds = max(0, captureTailSeconds)
        self.audioCapture = audioCapture
        self.recognizer = recognizer
        self.typingOutput = typingEngine
        self.polishingMode = polishingMode
        self.typesOnFinish = typesOnFinish && polishingMode == .polished
        self.polishingCoordinator = PolishingCoordinator(
            engine: typingEngine, polisher: polisher, mode: polishingMode, typesOnFinish: self.typesOnFinish)
        self.vocabularyCorrector = vocabularyCorrector
    }

    public func setStateChangeHandler(_ handler: ((VoiceTypingState) -> Void)?) {
        onStateChange = handler
    }

    public func setWarningHandler(_ handler: ((String) -> Void)?) { onWarning = handler }

    /// Starts recognition before capture. The host must request microphone
    /// permission first. Concurrent stop cancels and joins recognizer startup.
    public func start() async throws {
        guard state == .idle, cleanupTask == nil else {
            throw VoiceTypingSessionError.invalidState(state)
        }
        generation &+= 1
        let ticket = generation
        setState(.starting)
        reconciler.reset()

        // Microphone frames waiting for the recognizer. Generous so a brief
        // stall (speech daemon busy, CPU contention) never ends dictation.
        let (audioStream, audioStreamContinuation) = AsyncStream<PCMFrame>.makeStream(
            bufferingPolicy: .bufferingOldest(4_096)
        )
        let (updateStream, updateStreamContinuation) = AsyncStream<SpeechRecognitionUpdate>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        audioContinuation = audioStreamContinuation
        updateContinuation = updateStreamContinuation
        audioCapture.onError = { [weak self] error in
            Task { await self?.fail(error, sessionGeneration: ticket) }
        }
        audioCapture.onFrame = { [weak self] frame in
            guard case .dropped = audioStreamContinuation.yield(frame) else { return }
            Task { await self?.fail(VoiceTypingSessionError.audioBufferOverrun, sessionGeneration: ticket) }
        }

        do {
            // Open the microphone first. People start talking the moment they
            // press the shortcut; audio captured while the recognizer starts is
            // queued and transcribed instead of lost (losing it cut the first
            // syllable: "enhance" became "hence").
            try audioCapture.start()
        } catch {
            if cleanupTask == nil { await fail(error, sessionGeneration: ticket) } else { await waitForCleanup() }
            throw error
        }

        let insertion = await typingOutput.beginDictation()
        if polishingMode == .polished {
            await polishingCoordinator.begin(context: insertion)
            await polishingCoordinator.setErrorHandler { [weak self] error in
                Task { await self?.reportWarning(error.localizedDescription) }
            }
            await polishingCoordinator.setTypingFailureHandler { [weak self] error in
                Task { await self?.fail(error, sessionGeneration: ticket) }
            }
            await polishingCoordinator.setQueuePressureHandler { [weak self] in
                Task { await self?.fail(VoiceTypingSessionError.polishingBacklog, sessionGeneration: ticket) }
            }
        }

        updateTask = Task { [weak self] in
            for await update in updateStream {
                await self?.receive(update, sessionGeneration: ticket)
            }
        }
        recognizer.onUpdate = { updateStreamContinuation.yield($0) }
        recognizer.onError = { [weak self] error in
            Task { await self?.fail(error, sessionGeneration: ticket) }
        }

        let startup = Task { try await recognizer.start() }
        recognizerStartTask = startup
        do {
            try await startup.value
            if generation == ticket { recognizerStartTask = nil }
            guard generation == ticket, state == .starting, cleanupTask == nil else { return }
            // The recognizer is ready: feed it the queued audio, oldest first.
            audioTask = Task { [weak self] in
                for await frame in audioStream {
                    guard let self else { return }
                    do {
                        try await self.consume(frame)
                    } catch {
                        // Cleanup runs in another task so it can cancel/join this consumer.
                        Task { await self.fail(error, sessionGeneration: ticket) }
                        return
                    }
                }
            }
            setState(.listening)
        } catch {
            if generation == ticket { recognizerStartTask = nil }
            if cleanupTask == nil {
                await fail(error, sessionGeneration: ticket)
            } else {
                await waitForCleanup()
            }
            throw error
        }
    }

    /// Stops capture and drains delivered audio, final recognition updates,
    /// Polished work, and queued typing events before returning to Idle.
    public func stop() async {
        if cleanupTask != nil {
            await waitForCleanup()
            return
        }
        guard state == .listening || state == .starting else { return }
        let (task, cleanupID) = beginCleanup(result: .stopped)
        await task.value
        finishCleanup(cleanupID)
    }

    /// Joins any active cleanup before resetting a failed session to Idle.
    public func resetFailure() async {
        if cleanupTask != nil { await waitForCleanup() }
        guard isFailed, cleanupTask == nil else { return }
        reconciler.reset()
        setState(.idle)
    }

    private var isFailed: Bool {
        if case .failed = state { return true }
        return false
    }

    private func consume(_ frame: PCMFrame) async throws {
        try await recognizer.consume(frame)
    }

    private func receive(_ update: SpeechRecognitionUpdate, sessionGeneration: UInt64) async {
        guard generation == sessionGeneration else { return }
        do {
            let stableDelta: String
            do {
                stableDelta = try reconciler.consume(update)
            } catch TranscriptReconciliationError.confirmedTextWasRevised {
                // A transcript revision must never end dictation: continue
                // from the revised text instead.
                reconciler.resynchronize(to: update)
                return
            }
            if polishingMode == .polished {
                // A finished segment is typed now instead of waiting for the next one.
                await polishingCoordinator.consume(stableDelta, endsSegment: update.endsSegment)
                return
            }
            guard !stableDelta.isEmpty else { return }
            let text = vocabularyCorrector.isEmpty ? stableDelta : vocabularyCorrector.correct(stableDelta)
            typingOutput.append(text, completion: { [weak self] result in
                guard case .failure(let error) = result else { return }
                Task { await self?.fail(error, sessionGeneration: sessionGeneration) }
            })
        } catch {
            Task { await fail(error, sessionGeneration: sessionGeneration) }
        }
    }

    private func fail(_ error: Error, sessionGeneration: UInt64) async {
        guard generation == sessionGeneration,
              cleanupTask == nil,
              state != .idle,
              state != .stopping,
              !isFailed else { return }
        let (task, cleanupID) = beginCleanup(result: .failed(error.localizedDescription))
        await task.value
        finishCleanup(cleanupID)
    }

    /// Installs exactly one teardown task before suspending the actor. All
    /// stop/reset/failure callers join that task instead of repeating cleanup.
    private func beginCleanup(result: CleanupResult) -> (Task<Void, Never>, UInt64) {
        if let cleanupTask { return (cleanupTask, cleanupGeneration) }
        cleanupGeneration &+= 1
        let cleanupID = cleanupGeneration
        cleanupResult = result
        switch result {
        case .stopped: setState(.stopping)
        case .failed(let message): setState(.failed(message))
        }

        // A normal stop keeps recording briefly so the last word is complete;
        // a failure closes the microphone at once.
        let captureTail: Double
        switch result {
        case .stopped: captureTail = captureTailSeconds
        case .failed: captureTail = 0
        }
        let capture = audioCapture
        let audioInput = audioContinuation
        if captureTail == 0 {
            capture.stop()
            audioInput?.finish()
        }
        let startup = recognizerStartTask
        let audio = audioTask
        let updates = updateTask
        let updateStream = updateContinuation
        let recognizer = self.recognizer
        let coordinator = polishingCoordinator
        let typingOutput = self.typingOutput
        let shouldFinishPolishing = polishingMode == .polished
        let typesOnFinish = self.typesOnFinish
        let shouldCancelAudio: Bool
        switch result {
        case .stopped: shouldCancelAudio = false
        case .failed: shouldCancelAudio = true
        }

        let task = Task {
            if captureTail > 0 {
                try? await Task.sleep(nanoseconds: UInt64(captureTail * 1_000_000_000))
                capture.stop()
                audioInput?.finish()
            }
            startup?.cancel()
            if shouldCancelAudio { audio?.cancel() }
            if let startup { _ = try? await startup.value }
            await audio?.value
            await recognizer.stop()
            updateStream?.finish()
            await updates?.value
            if shouldFinishPolishing { await coordinator.finish(rewrite: !shouldCancelAudio) }
            // Text held for release has not been typed yet; cancelling it would lose the whole dictation.
            if shouldCancelAudio && !typesOnFinish { typingOutput.stop() }
            await typingOutput.drain()
        }
        cleanupTask = task
        return (task, cleanupID)
    }

    private func waitForCleanup() async {
        guard let task = cleanupTask else { return }
        let cleanupID = cleanupGeneration
        await task.value
        finishCleanup(cleanupID)
    }

    private func finishCleanup(_ cleanupID: UInt64) {
        guard cleanupGeneration == cleanupID, cleanupTask != nil else { return }
        let result = cleanupResult
        cleanupTask = nil
        cleanupResult = nil
        recognizerStartTask = nil
        clearStreams()
        reconciler.reset()
        switch result {
        case .stopped: setState(.idle)
        case .failed(let message): setState(.failed(message))
        case nil: break
        }
    }

    private func clearStreams() {
        audioContinuation = nil
        updateContinuation = nil
        audioTask = nil
        updateTask = nil
        audioCapture.onFrame = nil
        audioCapture.onError = nil
        recognizer.onUpdate = nil
        recognizer.onError = nil
    }

    private func setState(_ newState: VoiceTypingState) {
        state = newState
        onStateChange?(newState)
    }

    private func reportWarning(_ message: String) { onWarning?(message) }
}
