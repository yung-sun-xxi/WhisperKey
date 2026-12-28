import Foundation
import AudioEncoder
import FluidAudio
import TranscriptionProvider

/// The Parakeet checkpoint variant to transcribe with.
///
/// Raw values are stable strings so the selection can be persisted as-is.
public enum ParakeetModel: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Parakeet Ultra (moondream's post-training of v3). FluidAudio documents it as
    /// the recommended variant, but `AsrModelVersion.ultra` only exists from
    /// FluidAudio 0.17.3; at the pinned 0.12.0 this loads the v3 checkpoint — the
    /// model ultra is a post-training of — until the package pin advances. The whole
    /// mapping is `asrModelVersion` below.
    case ultra

    /// Parakeet TDT 0.6B v3 (`FluidInference/parakeet-tdt-0.6b-v3-coreml`).
    case v3

    /// The FluidAudio checkpoint this variant loads.
    var asrModelVersion: AsrModelVersion {
        switch self {
        case .ultra, .v3: return .v3
        }
    }
}

/// On-device speech-to-text: Parakeet TDT 0.6B through FluidAudio 0.12.0 (Core ML).
///
/// The engine model is downloaded from HuggingFace and Core ML-compiled on first use,
/// once per process per checkpoint, and reused across transcriptions. That one-time
/// download is the only network call this type makes. Audio and transcripts are never
/// logged and never leave the Mac.
///
/// `language:` is ignored: the model auto-detects among its 25 European languages per
/// transcription and the engine has no per-call language parameter. The argument exists
/// only to satisfy `TranscriptionProvider`.
public struct ParakeetProvider: TranscriptionProvider {

    private let transcribeWAV: @Sendable (Data) async throws -> String

    /// The real engine.
    public init(model: ParakeetModel = .ultra) {
        self.transcribeWAV = { data in
            try await ParakeetEngine.transcribe(model: model, wav: data)
        }
    }

    /// Test seam. The production path runs the same code from this seam down: the
    /// closure receives `EncodedAudio.data` byte-for-byte and returns the transcript.
    public init(transcribeWAV: @escaping @Sendable (Data) async throws -> String) {
        self.transcribeWAV = transcribeWAV
    }

    public func transcribe(audio: EncodedAudio, language: String?) async throws -> String {
        guard !audio.data.isEmpty else {
            throw TranscriptionError.clientError(status: 400, message: "Audio data is empty.")
        }
        do {
            let text = try await transcribeWAV(audio.data)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Exactly one trailing space on a non-empty transcript, so consecutive
            // dictations never run together at the caret. Empty stays empty so an
            // empty take pastes nothing at all.
            return text.isEmpty ? text : text + " "
        } catch let error as TranscriptionError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch {
            throw ParakeetErrorMapping.map(error)
        }
    }
}

/// Owns the FluidAudio engine for one checkpoint: lazy `downloadAndLoad` +
/// `initialize` once per process, then reused across transcriptions. Also the
/// temp-file staging every transcription goes through.
actor ParakeetEngine {

    private static let registry = EngineRegistry()

    private let version: AsrModelVersion
    private var manager: AsrManager?

    init(model: ParakeetModel) {
        self.version = model.asrModelVersion
    }

    /// Production entry: one engine per checkpoint per process, created on first use.
    /// Two variants that resolve to the same checkpoint share one engine.
    static func transcribe(model: ParakeetModel, wav data: Data) async throws -> String {
        let engine = await registry.engine(for: model)
        return try await engine.transcribeWAV(data)
    }

    /// The real engine, loaded lazily. A failed load leaves the engine unloaded so
    /// the next call can retry.
    private func loadOnce() async throws -> AsrManager {
        if let manager {
            return manager
        }
        let models = try await AsrModels.downloadAndLoad(version: version)
        let fresh = AsrManager(config: .default)
        try await fresh.initialize(models: models)
        manager = fresh
        return fresh
    }

    func transcribeWAV(_ data: Data) async throws -> String {
        let asr = try await loadOnce()
        return try await transcribeWAV(data) { url in
            let result = try await asr.transcribe(url, source: .system)
            return result.text
        }
    }

    /// The staging path below the seam, engine-agnostic and directly testable: the
    /// bytes go to a unique temp `.wav`, `transcriber` runs on it, the file is deleted
    /// afterwards on success and on failure, and the trimmed transcript is returned.
    func transcribeWAV(
        _ data: Data,
        using transcriber: (URL) async throws -> String
    ) async throws -> String {
        let text = try await WAVStaging.withTemporaryFile(data: data, transcriber)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One engine per checkpoint, created on first use and kept for the process lifetime.
private actor EngineRegistry {
    private var engines: [AsrModelVersion: ParakeetEngine] = [:]

    func engine(for model: ParakeetModel) -> ParakeetEngine {
        let version = model.asrModelVersion
        if let existing = engines[version] {
            return existing
        }
        let created = ParakeetEngine(model: model)
        engines[version] = created
        return created
    }
}

/// Stages WAV bytes as a unique temp file for the duration of one call.
enum WAVStaging {

    /// Writes `data` byte-for-byte to a unique `.wav` in `directory`, runs `body` on
    /// the file URL, then deletes the file — on success and on failure.
    static func withTemporaryFile<T>(
        data: Data,
        directory: URL = FileManager.default.temporaryDirectory,
        _ body: (URL) async throws -> T
    ) async throws -> T {
        let url = directory.appendingPathComponent("whisperkey-parakeet-\(UUID().uuidString).wav")
        try data.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await body(url)
    }
}

/// Maps FluidAudio/URL-loading failures onto the app-wide `TranscriptionError`,
/// closest case first. See docs/parakeet-provider.md for the full table.
enum ParakeetErrorMapping {

    static func map(_ error: Error) -> TranscriptionError {
        if let transcription = error as? TranscriptionError {
            return transcription
        }
        if let urlError = error as? URLError {
            return urlError.code == .timedOut ? .timedOut : .network
        }

        switch error {
        case let asrError as ASRError:
            return map(asrError)
        case let downloadError as DownloadUtils.HuggingFaceDownloadError:
            return map(downloadError)
        case let modelsError as AsrModelsError:
            return map(modelsError)
        default:
            break
        }

        let nsError = error as NSError
        switch nsError.domain {
        case NSURLErrorDomain:
            return nsError.code == URLError.timedOut.rawValue ? .timedOut : .network
        case "HTTP":
            return mapHTTPStatus(nsError.code, message: nil)
        default:
            // CocoaError on the model cache or temp staging, AVFoundation decode
            // failures, and anything unrecognised are local engine failures with no
            // closer case.
            return .unknown
        }
    }

    /// Shared by every status-carrying failure, however it arrives.
    static func mapHTTPStatus(_ status: Int, message: String?) -> TranscriptionError {
        switch status {
        case 401:
            return .unauthorized(message: message)
        case 402, 403, 509:
            // HuggingFace answers 403 when the download quota or repo policy blocks
            // the fetch.
            return .quotaExceeded(message: message)
        case 429, 503:
            return .rateLimit(message: message)
        case 400..<500:
            return .clientError(status: status, message: message)
        default:
            return .serverError(status: status, message: message)
        }
    }

    private static func map(_ error: ASRError) -> TranscriptionError {
        switch error {
        case .invalidAudioData:
            // Audio the engine rejects as invalid (e.g. shorter than 1 s at 16 kHz).
            return .clientError(status: 400, message: error.localizedDescription)
        case .streamingConversionFailed(let underlying):
            return map(underlying)
        case .fileAccessFailed(_, let underlying):
            return map(underlying)
        default:
            return .unknown
        }
    }

    private static func map(_ error: DownloadUtils.HuggingFaceDownloadError) -> TranscriptionError {
        switch error {
        case .rateLimited(_, let message):
            return .rateLimit(message: message)
        case .downloadFailed(_, let underlying):
            let nsError = underlying as NSError
            if nsError.domain == "HTTP" {
                return mapHTTPStatus(nsError.code, message: nil)
            }
            return map(underlying)
        case .invalidResponse, .modelNotFound:
            return .unknown
        }
    }

    private static func map(_ error: AsrModelsError) -> TranscriptionError {
        switch error {
        case .downloadFailed:
            // A download failure reported without the transport error beneath it.
            return .network
        case .modelNotFound, .loadingFailed, .modelCompilationFailed:
            return .unknown
        }
    }
}
