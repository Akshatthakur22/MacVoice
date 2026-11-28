// Records your own voice reading each benchmark sentence, one mono WAV per
// line, so the benchmark measures accuracy on your voice, microphone, and
// room instead of synthetic voices.
//
// Usage: swift scripts/record_voice.swift SENTENCES_FILE OUTPUT_DIR
// (scripts/record_my_voice.sh runs it for both benchmark corpora.)
//
// Audio stays on this Mac. Your terminal app needs microphone access
// (System Settings → Privacy & Security → Microphone).
@preconcurrency import AVFAudio
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    fputs("Usage: swift scripts/record_voice.swift SENTENCES_FILE OUTPUT_DIR\n", stderr)
    exit(2)
}
let sentences = try String(contentsOfFile: arguments[1], encoding: .utf8)
    .split(whereSeparator: \.isNewline).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
let outputDirectory = URL(fileURLWithPath: arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

let permission = DispatchSemaphore(value: 0)
var granted = false
AVAudioApplication.requestRecordPermission { granted = $0; permission.signal() }
permission.wait()
guard granted else {
    fputs("Microphone access was denied. Allow it for your terminal app in System Settings → Privacy & Security → Microphone.\n", stderr)
    exit(1)
}

/// Writes mono Float32 audio to a 16-bit WAV; touched from the audio thread.
final class Recording: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var peak: Float = 0
    private var failure: Error?

    func begin(_ file: AVAudioFile) { lock.withLock { self.file = file; peak = 0; failure = nil } }

    func write(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard let file else { return }
            if let samples = buffer.floatChannelData?[0] {
                for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[index])) }
            }
            do { try file.write(from: buffer) } catch { failure = error }
        }
    }

    func end() -> (peak: Float, failure: Error?) {
        lock.withLock {
            file = nil
            return (peak, failure)
        }
    }
}

let engine = AVAudioEngine()
let input = engine.inputNode
let inputFormat = input.outputFormat(forBus: 0)
guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
      let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate,
                                     channels: 1, interleaved: false) else {
    fputs("No usable microphone input.\n", stderr)
    exit(1)
}
let recording = Recording()
input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
    guard let channels = buffer.floatChannelData,
          let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength) else { return }
    mono.frameLength = buffer.frameLength
    let channelCount = Int(buffer.format.channelCount)
    for frame in 0..<Int(buffer.frameLength) {
        var sum: Float = 0
        for channel in 0..<channelCount { sum += channels[channel][frame] }
        mono.floatChannelData![0][frame] = sum / Float(channelCount)
    }
    recording.write(mono)
}
try engine.start()

print("Microphone: \(Int(inputFormat.sampleRate)) Hz, \(inputFormat.channelCount) channel(s)")
print("For each sentence: press Enter, read it at your normal pace, then press Enter again.")
print("Type r then Enter to redo the last sentence, or q then Enter to quit.\n")

var index = 0
while index < sentences.count {
    let name = String(format: "%02d.wav", index + 1)
    print("[\(index + 1)/\(sentences.count)] \(sentences[index])")
    print("  Enter = start", terminator: ": ")
    let command = readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
    if command == "q" { break }
    if command == "r", index > 0 { index -= 1; print(""); continue }

    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: monoFormat.sampleRate,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
    ]
    let url = outputDirectory.appendingPathComponent(name)
    let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    recording.begin(file)
    print("  ● recording… Enter = stop", terminator: ": ")
    _ = readLine()
    let (peak, failure) = recording.end()
    if let failure {
        print("  Could not save \(name): \(failure.localizedDescription). Recording it again.\n")
        continue
    }
    if peak < 0.02 {
        print("  Almost silent (peak \(String(format: "%.3f", peak))). Check the input device and recording it again.\n")
        continue
    }
    print("  saved \(name)\n")
    index += 1
}
engine.stop()
input.removeTap(onBus: 0)
print("Recorded \(index) of \(sentences.count) sentences into \(outputDirectory.path)")
