import Foundation
import XCTest
@testable import AudioRecorder

/// The warning during a recording whose input delivers nothing but exact zeros (#236).
final class DigitalSilenceDetectorTests: XCTestCase {
    private static let monoRate = 16_000.0

    /// `seconds` of 16-bit mono zeros at 16 kHz.
    private func zeros(seconds: Double, sampleRate: Double = monoRate, channels: Int = 1) -> Data {
        Data(count: Int((seconds * sampleRate).rounded()) * channels * 2)
    }

    /// One Int16 sample of value 1, little-endian: a quiet room, not a dead input.
    private let quietSample = Data([0x01, 0x00])

    /// Feeds `audio` in chunks of `chunkSize` bytes and returns how many times it fired.
    private func fireCount(
        _ audio: Data,
        chunkSize: Int,
        sampleRate: Double = monoRate,
        channels: UInt32 = 1
    ) -> Int {
        var detector = DigitalSilenceDetector(sampleRate: sampleRate, channelCount: channels)
        var fired = 0
        var offset = 0
        while offset < audio.count {
            let end = min(offset + chunkSize, audio.count)
            if detector.feed(audio.subdata(in: offset..<end)) { fired += 1 }
            offset = end
        }
        return fired
    }

    // MARK: Threshold

    func testZerosForTwoPointNineSecondsDoNotFire() {
        XCTAssertEqual(fireCount(zeros(seconds: 2.9), chunkSize: 3_200), 0)
    }

    func testZerosForExactlyThreeSecondsFireOnce() {
        XCTAssertEqual(fireCount(zeros(seconds: 3.0), chunkSize: 3_200), 1)
    }

    func testFiresOnTheChunkThatReachesThreeSeconds() {
        var detector = DigitalSilenceDetector(sampleRate: Self.monoRate, channelCount: 1)
        XCTAssertFalse(detector.feed(zeros(seconds: 2.0)))
        XCTAssertFalse(detector.feed(Data(count: 31_999)), "one byte short of 3 s")
        XCTAssertTrue(detector.feed(Data(count: 1)))
        XCTAssertTrue(detector.hasFired)
    }

    // MARK: At most once

    func testZerosAfterFiringDoNotFireAgain() {
        var detector = DigitalSilenceDetector(sampleRate: Self.monoRate, channelCount: 1)
        XCTAssertTrue(detector.feed(zeros(seconds: 3.0)))
        for _ in 0..<10 {
            XCTAssertFalse(detector.feed(zeros(seconds: 3.0)))
        }
        XCTAssertEqual(fireCount(zeros(seconds: 30), chunkSize: 3_200), 1)
    }

    // MARK: Real audio retires it

    func testOneNonZeroSampleBeforeThreeSecondsMeansItNeverFires() {
        var audio = zeros(seconds: 1.0)
        audio.append(quietSample)
        audio.append(zeros(seconds: 30))
        XCTAssertEqual(fireCount(audio, chunkSize: 3_200), 0)
        XCTAssertEqual(fireCount(audio, chunkSize: 1), 0)
    }

    func testNonZeroFirstSampleMeansItNeverFires() {
        var detector = DigitalSilenceDetector(sampleRate: Self.monoRate, channelCount: 1)
        XCTAssertFalse(detector.feed(quietSample))
        XCTAssertFalse(detector.feed(zeros(seconds: 10)))
        XCTAssertTrue(detector.isRetired)
    }

    func testANonZeroHighByteAloneCountsAsSound() {
        // Int16 value 256: low byte zero, high byte one.
        var audio = zeros(seconds: 1.0)
        audio.append(Data([0x00, 0x01]))
        audio.append(zeros(seconds: 10))
        XCTAssertEqual(fireCount(audio, chunkSize: 3_200), 0)
    }

    func testSoundAfterThreeSecondsInTheSameChunkStillFires() {
        // The zeros reached 3 s before the sound came: fed byte by byte it fires,
        // so one chunk holding both must fire too.
        var audio = zeros(seconds: 3.0)
        audio.append(quietSample)
        audio.append(zeros(seconds: 1.0))
        XCTAssertEqual(fireCount(audio, chunkSize: audio.count), 1)
        XCTAssertEqual(fireCount(audio, chunkSize: 1), 1)
    }

    // MARK: Chunk boundaries

    func testChunkSizesDoNotChangeTheResult() {
        var early = zeros(seconds: 2.5)
        early.append(quietSample)
        early.append(zeros(seconds: 5))
        var late = zeros(seconds: 3.0)
        late.append(quietSample)
        let cases: [(name: String, audio: Data, expected: Int)] = [
            ("2.9 s zeros", zeros(seconds: 2.9), 0),
            ("3.0 s zeros", zeros(seconds: 3.0), 1),
            ("10 s zeros", zeros(seconds: 10), 1),
            ("sound at 2.5 s", early, 0),
            ("sound at 3.0 s", late, 1),
        ]
        for (name, audio, expected) in cases {
            for chunkSize in [1, 2, 3, 7, 1_023, 3_200, 4_097, audio.count] {
                XCTAssertEqual(
                    fireCount(audio, chunkSize: chunkSize),
                    expected,
                    "\(name), chunks of \(chunkSize) bytes"
                )
            }
        }
    }

    func testEmptyChunksChangeNothing() {
        var detector = DigitalSilenceDetector(sampleRate: Self.monoRate, channelCount: 1)
        XCTAssertFalse(detector.feed(Data()))
        XCTAssertFalse(detector.feed(zeros(seconds: 2.9)))
        XCTAssertFalse(detector.feed(Data()))
        XCTAssertFalse(detector.hasFired)
        XCTAssertFalse(detector.isRetired)
    }

    // MARK: Format

    func testStereoThresholdScalesWithChannels() {
        XCTAssertEqual(fireCount(zeros(seconds: 2.9, channels: 2), chunkSize: 4_096, channels: 2), 0)
        XCTAssertEqual(fireCount(zeros(seconds: 3.0, channels: 2), chunkSize: 4_096, channels: 2), 1)
        // Three seconds of mono bytes are only 1.5 s of stereo.
        XCTAssertEqual(fireCount(zeros(seconds: 3.0), chunkSize: 4_096, channels: 2), 0)
    }

    func testOtherSampleRateThresholdScales() {
        let rate = 48_000.0
        XCTAssertEqual(fireCount(zeros(seconds: 2.9, sampleRate: rate), chunkSize: 9_600, sampleRate: rate), 0)
        XCTAssertEqual(fireCount(zeros(seconds: 3.0, sampleRate: rate), chunkSize: 9_600, sampleRate: rate), 1)
        // Three seconds at 16 kHz are one second at 48 kHz.
        XCTAssertEqual(fireCount(zeros(seconds: 3.0), chunkSize: 9_600, sampleRate: rate), 0)
    }

    func testCustomThreshold() {
        var detector = DigitalSilenceDetector(sampleRate: Self.monoRate, channelCount: 1, thresholdSeconds: 1)
        XCTAssertFalse(detector.feed(zeros(seconds: 0.9)))
        XCTAssertTrue(detector.feed(zeros(seconds: 0.1)))
    }

    // MARK: The sink

    func testSinkForwardsEveryByteInOrderAndWarnsOnce() {
        let received = LockedData()
        let warnings = LockedCounter()
        let sink = DigitalSilenceWarning.sink(
            sampleRate: Self.monoRate,
            channelCount: 1,
            downstream: { received.append($0) },
            onSilence: { warnings.increment() }
        )
        var audio = Data((0..<1_000).map { _ in UInt8(0) })
        audio.append(zeros(seconds: 5))
        audio.append(Data((0..<257).map { UInt8($0 % 256) }))
        audio.append(zeros(seconds: 5))
        var offset = 0
        var chunkSize = 1
        while offset < audio.count {
            let end = min(offset + chunkSize, audio.count)
            sink(audio.subdata(in: offset..<end))
            offset = end
            chunkSize = chunkSize * 3 % 5_003 + 1
        }
        XCTAssertEqual(received.value, audio)
        XCTAssertEqual(warnings.value, 1)
    }

    func testSinkWithoutDownstreamStillWarns() {
        let warnings = LockedCounter()
        let sink = DigitalSilenceWarning.sink(
            sampleRate: Self.monoRate,
            channelCount: 1,
            downstream: nil,
            onSilence: { warnings.increment() }
        )
        sink(zeros(seconds: 2.9))
        XCTAssertEqual(warnings.value, 0)
        sink(zeros(seconds: 0.1))
        XCTAssertEqual(warnings.value, 1)
        sink(zeros(seconds: 10))
        XCTAssertEqual(warnings.value, 1)
    }

    func testSinkDoesNotWarnWhenSoundArrives() {
        let warnings = LockedCounter()
        let sink = DigitalSilenceWarning.sink(
            sampleRate: Self.monoRate,
            channelCount: 1,
            downstream: nil,
            onSilence: { warnings.increment() }
        )
        sink(zeros(seconds: 1))
        sink(quietSample)
        sink(zeros(seconds: 10))
        XCTAssertEqual(warnings.value, 0)
    }

    func testSinkCalledFromManyThreadsWarnsOnce() {
        let warnings = LockedCounter()
        let sink = DigitalSilenceWarning.sink(
            sampleRate: Self.monoRate,
            channelCount: 1,
            downstream: nil,
            onSilence: { warnings.increment() }
        )
        let chunk = zeros(seconds: 0.1)
        DispatchQueue.concurrentPerform(iterations: 200) { _ in sink(chunk) }
        XCTAssertEqual(warnings.value, 1)
    }

    // MARK: The text

    func testMessageNamesTheDevice() {
        XCTAssertEqual(
            DigitalSilenceWarning.message(deviceName: "G733 Gaming Headset"),
            "No sound from \"G733 Gaming Headset\". Check that it is on, or pick another input."
        )
    }

    func testMessageWithoutADeviceName() {
        let generic = "No sound from the microphone. Check that it is on, or pick another input."
        XCTAssertEqual(DigitalSilenceWarning.message(deviceName: nil), generic)
        XCTAssertEqual(DigitalSilenceWarning.message(deviceName: ""), generic)
        XCTAssertEqual(DigitalSilenceWarning.message(deviceName: "   "), generic)
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.lock(); data.append(chunk); lock.unlock() }
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
