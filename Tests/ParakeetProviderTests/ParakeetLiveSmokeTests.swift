import XCTest
@testable import ParakeetProvider
import AudioEncoder

/// Live smoke test: the real FluidAudio engine end to end — lazy model download on a
/// fresh Mac, Core ML compile, transcription — proving Parakeet works on this machine.
/// Gated behind `WHISPERKEY_PARAKEET_INTEGRATION=1`; see docs/parakeet-provider.md.
final class ParakeetLiveSmokeTests: XCTestCase {

    func testRealEngineTranscribesGeneratedToneEndToEnd() async throws {
        guard ProcessInfo.processInfo.environment["WHISPERKEY_PARAKEET_INTEGRATION"] == "1" else {
            throw XCTSkip(
                "Live Parakeet smoke test — set WHISPERKEY_PARAKEET_INTEGRATION=1 to run it. "
                    + "The first run downloads and Core ML-compiles the model.")
        }

        let wav = Self.makeToneWAV(duration: 2.0, sampleRate: 16_000, frequency: 440)
        // Default `.ultra`; at FluidAudio 0.12.0 it resolves to the v3 checkpoint.
        let provider = ParakeetProvider()

        let text = try await provider.transcribe(
            audio: EncodedAudio(data: wav, mimeType: "audio/wav", fileExtension: "wav"),
            language: nil
        )

        XCTAssertEqual(text, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A ~2 s 16-bit mono PCM WAV (440 Hz sine at 16 kHz) in the container
    /// `AudioEncoder` produces at the recorder's sample rate.
    private static func makeToneWAV(duration: Double, sampleRate: Int, frequency: Double) -> Data {
        let sampleCount = Int(duration * Double(sampleRate))
        var pcm = Data(capacity: sampleCount * 2)
        for index in 0..<sampleCount {
            let phase = 2.0 * Double.pi * frequency * Double(index) / Double(sampleRate)
            var sample = Int16((sin(phase) * 0.5 * Double(Int16.max)).rounded()).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }

        var wav = Data()
        func append(_ string: String) {
            wav.append(contentsOf: string.utf8)
        }
        func appendLE(_ value: UInt32) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }
        func appendLE(_ value: UInt16) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }

        append("RIFF")
        appendLE(UInt32(36 + pcm.count))
        append("WAVE")
        append("fmt ")
        appendLE(UInt32(16))                // PCM fmt chunk size
        appendLE(UInt16(1))                 // audioFormat = PCM
        appendLE(UInt16(1))                 // mono
        appendLE(UInt32(sampleRate))
        appendLE(UInt32(sampleRate * 2))    // byte rate (mono, 16-bit)
        appendLE(UInt16(2))                 // block align
        appendLE(UInt16(16))                // bits per sample
        append("data")
        appendLE(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }
}
