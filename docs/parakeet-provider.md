# ParakeetProvider — on-device speech-to-text

中文版：[parakeet-provider.zh-CN.md](parakeet-provider.zh-CN.md)

`ParakeetProvider` is WhisperKey's local speech-to-text package target: Parakeet TDT
0.6B transcribed on-device through [FluidAudio](https://github.com/FluidInference/FluidAudio)
0.12.0 (Core ML, Apple Silicon, macOS 14+). It is wired into the app as the third
transcription provider, **"Parakeet (on-device)"** — see
[App integration](#app-integration). On-device means: no API key, no cost, and no
network at transcription time. Audio never leaves the Mac; the one-time model download
documented under [Model download: egress and cache](#model-download-egress-and-cache)
is the only exception.

## Contract

The target conforms to the existing provider protocol and nothing else:

```swift
public protocol TranscriptionProvider: Sendable {
    func transcribe(audio: EncodedAudio, language: String?) async throws -> String
}
```

- `ParakeetModel` — `.ultra`, `.v3`, default `.ultra`; `String` raw values for
  persistence. See [Model variants](#model-variants-and-languages).
- `ParakeetProvider(model:)` — the real engine.
- `ParakeetProvider(transcribeWAV:)` — the test seam. Both initializers install a
  `@Sendable (Data) async throws -> String` closure and the production path runs the
  same code below the seam as any injected fake sees above it: bytes go in unchanged,
  trimmed text comes out with exactly one trailing space — so consecutive dictations
   never run together at the caret. An empty result stays `""` and carries no space.
- `language:` is **ignored**. The model auto-detects among its 25 languages per
  transcription; there is no per-call language parameter in the engine. The argument is
  accepted so the provider conforms to `TranscriptionProvider`.
- Empty audio (`EncodedAudio.data` with zero bytes) fails fast as
  `clientError(status: 400, …)` without invoking the engine. An empty transcript is a
  valid result and returns `""`.
- Sendable: `ParakeetProvider` is a struct of `@Sendable` closures; the engine lives in
  an actor.

## App integration

The app-level contract for the third transcription provider:

- **Name**: "Parakeet (on-device)", `TranscriptionProviderID.parakeetLocal`
  (raw value `parakeetLocal`) in `SettingsStore`.
- **No API key**: `parakeetLocal.usesAPIKey` is `false` and the settings pane hides the
  API Key row entirely — there is no field to type into. `apiKey(for:)` answers `""`,
  and `setAPIKey(_:for:)` / `deleteAPIKey(for:)` are no-ops: **no Keychain item is ever
  written, read or deleted** for this provider.
- **Key validation**: `TranscriptionProviderID.validateAPIKey(_:)` answers
  `.unavailable(message: "Parakeet (on-device) needs no API key.")` immediately for the
  local case. There is nothing to validate and the network is not touched; the call
  exists only because every provider shares the one validation entry point.
- **Model picker**: "Ultra (recommended)" (`.ultra`) and "v3" (`.v3`), in that order.
  `.ultra` is the default. The selection persists as the raw value under the
  UserDefaults key `WhisperKey.settings.parakeetModel`, mirroring the per-provider
  model settings of OpenAI and Groq.
- **Provider construction**: `SettingsStore.makeTranscriptionProvider()` returns
  `ParakeetProvider(model: parakeetModel)` unconditionally — unlike the keyed
  providers there is no "no key yet" state, so it never answers `nil` for this case.
- **Language**: the Language setting is passed through to
  `transcribe(audio:language:)` and ignored there (per-transcription auto-detection),
  as described above.
- **Cost = free**: `TranscriptionCostEstimator` answers
  `TranscriptionCostEstimate(amount: 0, currency: "USD")` for providerID
  `parakeetLocal`, explicitly — on-device transcription is free. History entries and
  usage counters record it like any other transcription, keyed by `parakeetLocal` and
  the model raw value (`ultra` / `v3`), and the usage-reset window lists those keys
  alongside the OpenAI and Groq ones.
- **Egress**: nothing is sent anywhere at transcription time. The only network call in
  the whole path is the one-time model download on first use
  ([Model download: egress and cache](#model-download-egress-and-cache)).

## FluidAudio 0.12.0 API used (as compiled)

```swift
import FluidAudio

// Once per process per checkpoint — lazy, on first transcription:
let models = try await AsrModels.downloadAndLoad(version: .v3)
let asr = AsrManager(config: .default)
try await asr.initialize(models: models)

// Per transcription — the WAV bytes are staged to a unique temp .wav first:
let result = try await asr.transcribe(tempWAVURL, source: .system)   // ASRResult
let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
```

Signatures exactly as compiled against the pinned package:

| Symbol | Signature |
| --- | --- |
| `AsrModels.downloadAndLoad` | `static func downloadAndLoad(to: URL? = nil, configuration: MLModelConfiguration? = nil, version: AsrModelVersion = .v3) async throws -> AsrModels` |
| `AsrModelVersion` | `enum AsrModelVersion: Sendable { case v2; case v3 }` |
| `AsrManager` | `public final class AsrManager`, `init(config: ASRConfig = .default)` |
| `AsrManager.initialize` | `func initialize(models: AsrModels) async throws` |
| `AsrManager.transcribe` (file) | `func transcribe(_ url: URL, source: AudioSource = .system) async throws -> ASRResult` |
| `AudioSource` | `enum AudioSource: Sendable { case microphone; case system }` |
| `ASRResult` | `struct ASRResult: Codable, Sendable` with `text: String` |
| `AsrManager.cleanup` | `func cleanup()` (synchronous) |

Facts of 0.12.0 that shape this target:

- There is no `AudioProcessor` type. File decoding and resampling live inside
  `AsrManager.transcribe(_:source:)` (via `AudioConverter`), so the staged temp file is
  handed to that overload directly instead of being loaded into `[Float]` samples.
- `AsrModelVersion` has `.v2` and `.v3` only (see below).
- `AsrManager` is a reference type and not `Sendable`; the wrapper actor owns one
  instance per checkpoint, created once per process and reused across transcriptions.
  `cleanup()` is deliberately never called, so the loaded models stay resident for reuse.

## Model variants and languages

| `ParakeetModel` | Checkpoint at FluidAudio 0.12.0 | HuggingFace repo |
| --- | --- | --- |
| `.ultra` (default) | `AsrModelVersion.v3` | `FluidInference/parakeet-tdt-0.6b-v3-coreml` |
| `.v3` | `AsrModelVersion.v3` | `FluidInference/parakeet-tdt-0.6b-v3-coreml` |

`AsrModelVersion.ultra` — moondream's post-trained v3, int8 encoder (595 MB),
recommended by the FluidAudio docs — exists only from FluidAudio 0.17.3. The pin is
exactly 0.12.0, where the enum offers `.v2`/`.v3`, so `.ultra` loads the v3 checkpoint
(the model ultra is a post-training of) until the pin advances past 0.17.3. The whole
mapping is the single switch in `ParakeetModel.asrModelVersion`; flipping the pin flips
that switch and nothing else. When both variants are requested in one process they share
one engine, because they resolve to the same checkpoint.

Languages: 25 European languages — bg, hr, cs, da, nl, en, et, fi, fr, de, el, hu, it,
lv, lt, mt, pl, pt, ro, sk, sl, sv, **ru**, **uk**. The model auto-detects per
transcription. Performance is roughly 110× real-time factor on M4 Pro-class hardware for
batch transcription.

## Model download: egress and cache

The first `AsrModels.downloadAndLoad()` per checkpoint downloads the Core ML model from
HuggingFace (`FluidInference/parakeet-tdt-0.6b-v3-coreml`) and Core ML-compiles it
(cold compilation ~20–30 s). **That one-time download is the only network call this
target makes** — after it, transcription is fully offline. Audio and transcripts never
leave the Mac and are never logged.

The model is cached at:

```
~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3-coreml/
    Preprocessor.mlmodelc/
    Encoder.mlmodelc/
    Decoder.mlmodelc/
    JointDecision.mlmodelc/
    parakeet_vocab.json
```

about 480 MB on disk (the encoder alone is 445 MB, 6-bit LUT weights). Deleting that
folder forces a fresh download.

## Audio handling

Input is `EncodedAudio` as produced by `AudioEncoder`: 16-bit PCM WAV
(`audio/wav`, `.wav`). Each transcription writes `EncodedAudio.data` byte-for-byte to a
unique temp `.wav` in `FileManager.temporaryDirectory`, transcribes it, and deletes it —
on success and on failure. The temp file exists only for the duration of one call.

## Error mapping

Local engine failures map onto `TranscriptionError` as follows
(`TranscriptionError` is the app-wide error type; the closest case wins):

| Failure | `TranscriptionError` |
| --- | --- |
| Empty `EncodedAudio.data` (engine not invoked) | `clientError(status: 400, message: "Audio data is empty.")` |
| `URLError(.timedOut)` during the model download | `timedOut` |
| Any other `URLError` (offline, DNS, TLS, connection lost, …) | `network` |
| HuggingFace HTTP 429 / 503 (`HuggingFaceDownloadError.rateLimited`) | `rateLimit(message:)` |
| HuggingFace HTTP 402 / 403 / 509 (quota or repo policy) | `quotaExceeded(message:)` |
| HuggingFace HTTP 401 | `unauthorized(message:)` |
| HuggingFace HTTP 404 and other 4xx | `clientError(status:message:)` |
| HuggingFace HTTP 5xx (other than 503) | `serverError(status:message:)` |
| `AsrModelsError.downloadFailed` (download failure without a transport error) | `network` |
| `ASRError.invalidAudioData` — audio the engine rejects as invalid (e.g. shorter than 1 s at 16 kHz) | `clientError(status: 400, message: reason)` |
| Any other `ASRError`, `AsrModelsError` load/compile failures, `CocoaError` on the model cache or temp staging, invalid HuggingFace responses, anything unrecognised | `unknown` |
| A `TranscriptionError` arriving through the seam | rethrown unchanged |
| `CancellationError` | rethrown unchanged (cancellation is not a transcription failure) |

HTTP status mapping is shared by every status-carrying failure, whether it arrives as
`HuggingFaceDownloadError.downloadFailed(path:underlying:)` or as a bare
`NSError(domain: "HTTP", code:)`; wrapper errors are unwrapped recursively.

## Running the tests

Unit tests only (the live smoke skips):

```bash
scripts/verify.sh -t -- --filter ParakeetProviderTests
```

With the live smoke — the real engine end to end, including the one-time model download
on a fresh machine (several minutes the first time):

```bash
WHISPERKEY_PARAKEET_INTEGRATION=1 scripts/verify.sh -t -- --filter ParakeetProviderTests
```

The live smoke is gated: `XCTSkip` unless `WHISPERKEY_PARAKEET_INTEGRATION=1`. It feeds
the real engine a generated ~2 s 16-bit WAV tone and asserts the pipeline returns without
throwing — the "Parakeet works on this Mac" proof. Everything else runs hermetically
through the injected seam.

The full gate (package build, all package tests, app build):

```bash
scripts/verify.sh
```

## Licences

- FluidAudio 0.12.0: Apache-2.0 (`LICENSE` in the package).
- Parakeet model files (`FluidInference/parakeet-tdt-0.6b-v3-coreml`, derived from
  `nvidia/parakeet-tdt-0.6b-v3`): CC-BY-4.0. The model card's prose line claiming
  "Apache 2.0" is incorrect; the card metadata and the maintainers confirm CC BY 4.0
  covers every file in the repo.
