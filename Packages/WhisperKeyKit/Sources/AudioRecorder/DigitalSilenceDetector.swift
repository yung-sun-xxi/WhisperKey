import Foundation

/// Tells, while a recording runs, that its input has delivered nothing but exact zeros from
/// the first byte for `thresholdSeconds` of audio (#236). A switched-off USB headset whose
/// dongle stays plugged in does this, and the user would otherwise find out only after the
/// whole dictation.
///
/// Fed the recording's 16-bit PCM as the `CapturedAudioSink` delivers it. Counts bytes, not
/// samples, so a chunk that ends mid-sample changes nothing; all bytes zero is exactly all
/// `Int16` samples zero, the same definition as `AudioBuffer.isDigitalSilence`. The time is
/// audio time, the bytes received, never a clock: a slow engine start or a device switch gap
/// is not silence.
///
/// Fires at most once. The first non-zero byte retires it for the rest of the recording: a
/// quiet room is not zero, and a later drop to zeros is not its job.
public struct DigitalSilenceDetector: Sendable {
    /// The zero bytes from the start that make the warning.
    public let thresholdByteCount: Int
    public private(set) var hasFired = false
    /// A non-zero byte has arrived; nothing fires from now on.
    public private(set) var isRetired = false
    private var zeroByteCount = 0

    public init(sampleRate: Double, channelCount: UInt32, thresholdSeconds: Double = 3) {
        let frames = Int((thresholdSeconds * sampleRate).rounded(.up))
        thresholdByteCount = max(1, frames * Int(channelCount) * MemoryLayout<Int16>.size)
    }

    /// Takes the next chunk of the recording. True only for the chunk whose leading zeros bring
    /// the recording's all-zero start to the threshold, and only once.
    public mutating func feed(_ chunk: Data) -> Bool {
        guard !isRetired, !hasFired, !chunk.isEmpty else { return false }
        let firstSound = chunk.firstIndex(where: { $0 != 0 })
        let leadingZeros = firstSound.map { chunk.distance(from: chunk.startIndex, to: $0) } ?? chunk.count
        zeroByteCount += leadingZeros
        if firstSound != nil {
            isRetired = true
        }
        // Zeros that reached the threshold before the sound in this same chunk still count:
        // fed byte by byte, the detector would have fired on them.
        if zeroByteCount >= thresholdByteCount {
            hasFired = true
            return true
        }
        return false
    }
}

/// The recording-time silence warning: its text, and the sink that watches for it.
public enum DigitalSilenceWarning {
    /// Wraps `downstream` (the recovery keeper's sink, nil when history keeps nothing) in a
    /// sink that forwards every chunk to it unchanged, and calls `onSilence` once, on the
    /// calling thread, when the recording has been all zeros for `thresholdSeconds`.
    ///
    /// Safe to call from any thread: the recorder calls it on its conversion queue and once on
    /// its actor.
    public static func sink(
        sampleRate: Double,
        channelCount: UInt32,
        thresholdSeconds: Double = 3,
        downstream: CapturedAudioSink?,
        onSilence: @escaping @Sendable () -> Void
    ) -> CapturedAudioSink {
        let watch = Watch(
            detector: DigitalSilenceDetector(
                sampleRate: sampleRate,
                channelCount: channelCount,
                thresholdSeconds: thresholdSeconds
            )
        )
        return { chunk in
            downstream?(chunk)
            if watch.feed(chunk) {
                onSilence()
            }
        }
    }

    /// The toast's text. Names the input when its name is known.
    public static func message(deviceName: String?) -> String {
        let name = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let source = name.isEmpty ? "the microphone" : "\"\(name)\""
        return "No sound from \(source). Check that it is on, or pick another input."
    }

    private final class Watch: @unchecked Sendable {
        private let lock = NSLock()
        // Guarded by `lock`.
        private var detector: DigitalSilenceDetector

        init(detector: DigitalSilenceDetector) {
            self.detector = detector
        }

        func feed(_ chunk: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return detector.feed(chunk)
        }
    }
}
