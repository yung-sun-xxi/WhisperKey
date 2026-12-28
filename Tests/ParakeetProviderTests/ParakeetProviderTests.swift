import XCTest
@testable import ParakeetProvider
import AudioEncoder
import TranscriptionProvider

private actor Probe {
    private(set) var received: [Data] = []

    func record(_ data: Data) {
        received.append(data)
    }
}

private struct Boom: Error {}

final class ParakeetProviderTests: XCTestCase {

    private func makeAudio(_ data: Data) -> EncodedAudio {
        EncodedAudio(data: data, mimeType: "audio/wav", fileExtension: "wav")
    }

    // MARK: - Seam fidelity

    func testWAVBytesReachTheEngineUnchanged() async throws {
        let bytes = Data((0..<512).map { UInt8($0 % 251) })
        let probe = Probe()
        let provider = ParakeetProvider(transcribeWAV: { data in
            await probe.record(data)
            return "text"
        })

        let result = try await provider.transcribe(audio: makeAudio(bytes), language: nil)

        XCTAssertEqual(result, "text ")
        let received = await probe.received
        XCTAssertEqual(received, [bytes])
    }

    func testTranscriptIsTrimmedWithExactlyOneTrailingSpace() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ in " \n\t hello world \t\n " })

        let result = try await provider.transcribe(audio: makeAudio(Data([1])), language: nil)

        XCTAssertEqual(result, "hello world ")
    }

    func testANonEmptyTranscriptAlwaysEndsWithExactlyOneSpace() async throws {
        for produced in ["word", "word.", "word  \n", "two words "] {
            let provider = ParakeetProvider(transcribeWAV: { _ in produced })

            let result = try await provider.transcribe(audio: makeAudio(Data([1])), language: nil)

            XCTAssertTrue(result.hasSuffix(" "), "expected a trailing space for \(produced.debugDescription), got \(result.debugDescription)")
            XCTAssertFalse(result.hasSuffix("  "), "expected exactly one trailing space for \(produced.debugDescription)")
            XCTAssertEqual(result, produced.trimmingCharacters(in: .whitespacesAndNewlines) + " ")
        }
    }

    func testEmptyTranscriptIsReturnedAsEmptyString() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ in "" })

        let result = try await provider.transcribe(audio: makeAudio(Data([1])), language: nil)

        XCTAssertEqual(result, "")
    }

    func testWhitespaceTranscriptIsReturnedAsEmptyString() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ in " \n\t " })

        let result = try await provider.transcribe(audio: makeAudio(Data([1])), language: nil)

        XCTAssertEqual(result, "")
    }

    func testEmptyAudioFailsFastWithoutInvokingTheEngine() async throws {
        let probe = Probe()
        let provider = ParakeetProvider(transcribeWAV: { data in
            await probe.record(data)
            return "text"
        })

        do {
            _ = try await provider.transcribe(audio: makeAudio(Data()), language: nil)
            XCTFail("expected empty audio to throw")
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, .clientError(status: 400, message: "Audio data is empty."))
        }

        let received = await probe.received
        XCTAssertEqual(received, [])
    }

    func testLanguageArgumentIsIgnored() async throws {
        let bytes = Data([0x52, 0x49, 0x46, 0x46])
        let probe = Probe()
        let provider = ParakeetProvider(transcribeWAV: { data in
            await probe.record(data)
            return "same"
        })
        let audio = makeAudio(bytes)

        let languages: [String?] = [nil, "ru", "uk", "not-a-language"]
        for language in languages {
            let result = try await provider.transcribe(audio: audio, language: language)
            XCTAssertEqual(result, "same ")
        }

        let received = await probe.received
        XCTAssertEqual(received, [bytes, bytes, bytes, bytes])
    }

    // MARK: - Error mapping

    func testTimedOutErrorMapsToTimedOut() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ -> String in throw URLError(.timedOut) })

        await assertTranscribe(provider, throws: .timedOut)
    }

    func testTransportErrorMapsToNetwork() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ -> String in throw URLError(.notConnectedToInternet) })

        await assertTranscribe(provider, throws: .network)
    }

    func testHTTPStatusErrorsMapToClosestCase() async throws {
        let table: [(status: Int, expected: TranscriptionError)] = [
            (400, .clientError(status: 400, message: nil)),
            (401, .unauthorized(message: nil)),
            (402, .quotaExceeded(message: nil)),
            (403, .quotaExceeded(message: nil)),
            (404, .clientError(status: 404, message: nil)),
            (429, .rateLimit(message: nil)),
            (500, .serverError(status: 500, message: nil)),
            (502, .serverError(status: 502, message: nil)),
            (503, .rateLimit(message: nil)),
            (509, .quotaExceeded(message: nil)),
        ]

        for entry in table {
            let status = entry.status
            let provider = ParakeetProvider(transcribeWAV: { _ -> String in
                throw NSError(domain: "HTTP", code: status)
            })
            await assertTranscribe(provider, throws: entry.expected, "HTTP \(status)")
        }
    }

    func testTranscriptionErrorPassesThroughUnchanged() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ -> String in
            throw TranscriptionError.quotaExceeded(message: "quota")
        })

        await assertTranscribe(provider, throws: .quotaExceeded(message: "quota"))
    }

    func testCancellationErrorPropagatesUnchanged() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ -> String in throw CancellationError() })

        do {
            _ = try await provider.transcribe(audio: makeAudio(Data([1])), language: nil)
            XCTFail("expected cancellation to propagate")
        } catch {
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
    }

    func testUnrecognisedEngineErrorMapsToUnknown() async throws {
        let provider = ParakeetProvider(transcribeWAV: { _ -> String in throw Boom() })

        await assertTranscribe(provider, throws: .unknown)
    }

    // MARK: - Helpers

    private func assertTranscribe(
        _ provider: ParakeetProvider,
        throws expected: TranscriptionError,
        _ label: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await provider.transcribe(
                audio: makeAudio(Data([1])),
                language: nil
            )
            XCTFail("expected a mapped error \(label)", file: file, line: line)
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, expected, label, file: file, line: line)
        } catch {
            XCTFail("expected TranscriptionError, got \(error) \(label)", file: file, line: line)
        }
    }
}
