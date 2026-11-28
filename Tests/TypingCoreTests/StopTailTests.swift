import Foundation
import Testing
import TypingCore
@testable import VoiceTypingCore

/// The last word must not be clipped when the shortcut is released while the
/// speaker is still finishing it.
struct StopTailTests {
    private static func frame() -> PCMFrame {
        PCMFrame(samples: [Float](repeating: 0.1, count: 160), sampleRate: 16_000, channelCount: 1,
                 frameCount: 160, deliveryUptimeNanoseconds: 0)
    }

    @Test func audioJustAfterStopIsStillTranscribed() async throws {
        let capture = CountingAudioCapture()
        let recognizer = MockSpeechRecognizer()
        let session = VoiceTypingSession(audioCapture: capture, recognizer: recognizer,
                                         typingEngine: DiscardingTypingOutput(), captureTailSeconds: 0.3)
        try await session.start()
        capture.emit(Self.frame())

        let stopping = Task { await session.stop() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(capture.stopCount == 0, "the microphone stays open briefly after stop")
        capture.emit(Self.frame()) // the end of the last word
        await stopping.value

        #expect(capture.stopCount == 1)
        #expect(recognizer.consumedFrames.count == 2)
        #expect(await session.state == .idle)
    }

    @Test func noTailClosesTheMicrophoneAtOnce() async throws {
        let capture = CountingAudioCapture()
        let recognizer = MockSpeechRecognizer()
        let session = VoiceTypingSession(audioCapture: capture, recognizer: recognizer,
                                         typingEngine: DiscardingTypingOutput(), captureTailSeconds: 0)
        try await session.start()
        capture.emit(Self.frame())
        await session.stop()
        capture.emit(Self.frame())
        #expect(capture.stopCount == 1)
        #expect(recognizer.consumedFrames.count == 1)
    }

    @Test func failureClosesTheMicrophoneWithoutWaiting() async throws {
        let capture = CountingAudioCapture()
        let recognizer = MockSpeechRecognizer()
        let session = VoiceTypingSession(audioCapture: capture, recognizer: recognizer,
                                         typingEngine: DiscardingTypingOutput(), captureTailSeconds: 5)
        try await session.start()
        let began = Date()
        recognizer.fail(SpeechRecognizerError.inferenceFailed("test"))
        while capture.stopCount == 0, Date().timeIntervalSince(began) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(capture.stopCount == 1)
        #expect(Date().timeIntervalSince(began) < 2)
    }
}

private final class CountingAudioCapture: AudioCapturing, @unchecked Sendable {
    var onFrame: ((PCMFrame) -> Void)?
    var onError: ((AudioCaptureError) -> Void)?
    private let lock = NSLock()
    private var stops = 0
    var stopCount: Int { lock.withLock { stops } }
    func start() throws {}
    func stop() { lock.withLock { stops += 1 } }
    func emit(_ frame: PCMFrame) { onFrame?(frame) }
}

private final class DiscardingTypingOutput: TypingOutput, @unchecked Sendable {
    func append(_ text: String, completion: ((Result<TypingReport, TypingError>) -> Void)?) {}
    func stop() {}
    func drain() async {}
}
