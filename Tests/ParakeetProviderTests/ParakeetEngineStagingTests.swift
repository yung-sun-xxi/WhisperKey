import XCTest
@testable import ParakeetProvider

private actor StagedProbe {
    struct Staged: Sendable {
        let url: URL
        let bytesOnDisk: Data?
    }

    private(set) var staged: [Staged] = []

    func record(_ url: URL) {
        staged.append(Staged(url: url, bytesOnDisk: try? Data(contentsOf: url)))
    }
}

private struct Boom: Error {}

/// The temp-file staging below the seam: the engine wrapper writes `EncodedAudio.data`
/// to a unique temp `.wav` and deletes it afterwards, on success and on failure. These
/// tests drive the wrapper's own staging path with an injected transcriber, so no model
/// is needed.
final class ParakeetEngineStagingTests: XCTestCase {

    func testTempFileIsStagedAndCleanedUpOnSuccess() async throws {
        let bytes = Data("RIFF-fake-wav-bytes".utf8)
        let probe = StagedProbe()
        let engine = ParakeetEngine(model: .v3)

        let result = try await engine.transcribeWAV(bytes) { url in
            await probe.record(url)
            return "  staged text  "
        }

        XCTAssertEqual(result, "staged text")
        let staged = await probe.staged
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(staged[0].bytesOnDisk, bytes, "the staged file must hold the input bytes unchanged")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: staged[0].url.path),
            "the temp file must be deleted after a successful transcription")
    }

    func testTempFileIsCleanedUpOnFailure() async throws {
        let bytes = Data("RIFF-fake-wav-bytes".utf8)
        let probe = StagedProbe()
        let engine = ParakeetEngine(model: .v3)

        do {
            _ = try await engine.transcribeWAV(bytes) { url in
                await probe.record(url)
                throw Boom()
            }
            XCTFail("expected the transcriber's error to propagate")
        } catch is Boom {
            // The engine error surfaces; cleanup must not swallow it.
        }

        let staged = await probe.staged
        XCTAssertEqual(staged.count, 1)
        XCTAssertEqual(staged[0].bytesOnDisk, bytes)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: staged[0].url.path),
            "the temp file must be deleted after a failed transcription")
    }

    func testEachCallStagesAUniqueWAVFile() async throws {
        let probe = StagedProbe()
        let engine = ParakeetEngine(model: .v3)

        for _ in 0..<2 {
            _ = try await engine.transcribeWAV(Data([1, 2, 3])) { url in
                await probe.record(url)
                return ""
            }
        }

        let staged = await probe.staged
        XCTAssertEqual(staged.count, 2)
        XCTAssertEqual(staged[0].url.pathExtension, "wav")
        XCTAssertEqual(staged[1].url.pathExtension, "wav")
        XCTAssertNotEqual(staged[0].url.path, staged[1].url.path, "each call must use a unique temp file")
    }
}
