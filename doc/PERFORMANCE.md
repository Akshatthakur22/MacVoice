# Performance status

## Measured in this repository

No end-to-end microphone-to-destination performance measurements have been
collected. A single English TextEdit dictation was previously reported by the
user. The local transcript-polisher measurements are recorded separately below;
speech recognition and destination insertion latency remain unmeasured here.

The package and app executable compile successfully with the selected macOS
26.6.2 Command Line Tools SDK. Compilation time is not a model performance
measurement.

## Measurement plan

Benchmark the same pre-recorded PCM clips through each provider at real-time
frame intervals. Record provider startup and model/asset setup separately;
first hypothesis and first confirmed-text times; final-result delay after
end-of-speech and stop; audio frame overruns; process CPU and peak RSS; WER/CER
and punctuation on English, Hindi, and Hinglish clips; and TypingCore submission
timing separately from destination text readback.

Run cold and warm sessions, repeat at least three times, and note machine/OS,
locale, input format, microphone, model/asset versions, and destination app.
There is no speech-recognition benchmark runner or destination readback harness yet.
Do not interpret vendor numbers in `MODEL.md` as local measurements.

The Swift Testing suite (`swift test`) covers stable-prefix extraction,
combining-sequence boundaries, rejection of confirmed-text revisions, the
session lifecycle with a deterministic mock recognizer, transcript assembly,
and the Polished-mode rules.

## Transcript polisher

Polished mode runs `NativeSwiftTranscriptPolisher` in-process: regular
expressions and word lists only, with no model or worker process. Cleanup cost is
negligible next to recognition and typing; it does not measure destination
typing latency.

AI mode runs that same native pass per phrase, types nothing while listening,
and has Apple Intelligence's on-device model (`FoundationModels`) rewrite the
dictation in chunks of a few sentences. Finished chunks are rewritten in the
background during speech, so on release only the last chunk waits.
Measured on an M-series Mac, macOS 26.7, `VoiceTypingBenchmark --mode=ai`
(Indian-English voice, release right after speech):

| Release → text typed | Polished | AI |
|---|---|---|
| One sentence | 0.42s | 0.78–0.83s |
| ~1 minute of speech | 0.51s | 1.51–1.54s |

Rewrite quality is measured by `PolishBenchmark` (Benchmarks/polish.tsv)
against the real model; see that file's header for the categories.
