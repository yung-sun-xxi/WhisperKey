import AppKit
import Combine
import Foundation
import os
import HotkeyEngine
import AudioRecorder
import AudioEncoder
import LogPrivacy
import SettingsStore
import TranscriptionProvider
import PasteEngine
import ErrorToast
import HistoryStore
import ClipboardHistoryStore
import QuickPaste
import LoginItem
import RecordingRecovery
import UsageStatsStore

enum PermissionWindowZOrderState: Equatable {
    case aboveOrdinaryApps
    case yieldingToMicrophonePrompt
    case yieldingToAccessibilityPrompt
    case yieldingToSystemSettings
}

private struct RecordingDiagnosticsEvent: Encodable {
    let timestamp: Date
    let name: String
    let operationID: String?
    let recordingID: String?
    let phase: String?
    let providerID: String
    let modelID: String
    let elapsedSeconds: TimeInterval?
    let audioDurationSeconds: TimeInterval?
    let byteSize: Int?
    let appBundleID: String?
    let appVersion: String?
    let recorder: AudioRecorderDiagnosticsSnapshot
    /// Filled only for `recording_session_started`.
    let startLatency: RecordingStartLatency?
}

/// Milliseconds from entry into `startRecording()`, on the monotonic clock.
private struct RecordingStartLatency: Encodable {
    let hotkeyToEngineStartedMillis: Double
    let hotkeyToStartSoundMillis: Double
}

private enum RecordingDiagnosticsFile {
    private static let lock = NSLock()
    private static let maxFileBytes = 5 * 1024 * 1024

    static func append(_ event: RecordingDiagnosticsEvent, logger: Logger) {
        do {
            let url = diagnosticsURL()
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]

            var line = try encoder.encode(event)
            line.append(0x0A)

            lock.lock()
            defer { lock.unlock() }

            if FileManager.default.fileExists(atPath: url.path) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size + line.count > maxFileBytes else {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { handle.closeFile() }
                    handle.seekToEndOfFile()
                    handle.write(line)
                    return
                }

                let existing = try Data(contentsOf: url)
                let retainedBudget = max(maxFileBytes - line.count, 0)
                var retained = Data(existing.suffix(retainedBudget))
                if existing.count > retainedBudget, let newlineIndex = retained.firstIndex(of: 0x0A) {
                    retained.removeSubrange(retained.startIndex...newlineIndex)
                }
                retained.append(line)
                try retained.write(to: url, options: [.atomic])
            } else {
                if line.count > maxFileBytes {
                    line = Data(line.suffix(maxFileBytes))
                }
                try line.write(to: url, options: [.atomic])
            }
        } catch {
            logger.error("recording diagnostics append failed: \(LogSafe.name(of: error), privacy: .public)")
        }
    }

    static func diagnosticsURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support"))
        return base
            .appendingPathComponent("WhisperKey", isDirectory: true)
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("recording-events.jsonl")
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    enum AppState: Equatable {
        case idle
        case starting
        case recording
        case transcribing
        case error(String)
        case microphoneDenied
        case accessibilityDenied
    }

    private enum ProcessingPhase: String {
        case recordingStop
        case encode
        case transcription
        case outputDelivery
    }

    private struct ProcessingMetrics {
        var providerID: String
        var modelID: String
        var audioDuration: TimeInterval?
        var byteSize: Int?
    }

    private struct TranscriptionRequest {
        let encoded: EncodedAudio
        let language: String?
        let audioDuration: TimeInterval
        let historyEntryID: UUID?
        /// The recording this is, when its history row could not be written: its recovery
        /// file goes once the text is delivered. Nil when the row exists.
        var unsavedRecordingID: UUID?
    }

    private struct CapturedRecording {
        let recordingID: UUID?
        let buffer: AudioBuffer
    }

    static let processingTimeout: TimeInterval = 30

    @Published private(set) var state: AppState = .idle {
        didSet {
            // However the retry ended (done, failed, timed out, cancelled), it left
            // `.transcribing`.
            if state != .transcribing, retryingEntryID != nil { retryingEntryID = nil }
        }
    }
    /// The history entry a Retry is recognising right now; its row spins the Retry arrow.
    @Published private(set) var retryingEntryID: UUID?
    @Published var permissions = PermissionState.current()
    @Published private(set) var recordingElapsed: TimeInterval = 0
    @Published private(set) var launchAtLoginEnabled: Bool = false
    @Published var launchAtLoginError: String?

    func updateState(_ new: AppState) { state = new }

    static func canStartRecording(from state: AppState) -> Bool {
        switch state {
        case .idle, .error:
            return true
        case .starting, .recording, .transcribing, .microphoneDenied, .accessibilityDenied:
            return false
        }
    }

    let settings: SettingsStore
    let hotkey: HotkeyEngineRunner
    /// Built whether or not the feature is on, because the toggle can be flipped while
    /// the app runs. Whether its event tap exists is `quickPasteActivation`'s answer, not
    /// this object's — see `QuickPasteActivation`.
    let quickPaste: QuickPasteController
    /// The system-clipboard history behind the quick-paste popup. Deliberately unrelated
    /// to `history`, which is the transcription journal; the two meet only through the
    /// system clipboard.
    let clipboardHistory: ClipboardHistoryStore
    private let clipboardMonitor: ClipboardMonitor
    /// The one place that decides whether the pasteboard watcher and the gesture are
    /// running, from the settings and the Accessibility permission.
    let quickPasteActivation: QuickPasteActivation
    let history: HistoryStore
    let usageStats: UsageStatsStore
    private let loginItem: LoginItemController

    private let recorder = AudioRecorder()
    private let encoder = AudioEncoder()
    private let sounds = SoundPlayer()
    private let appleMusic = AppleMusicRecordingController()
    /// Gets every recording into history once and keeps its recovery file until then (#233).
    private let recordingKeeper: RecordingKeeper
    private let recoveryFolder = RecoveryFolder(directory: RecoveryFolder.defaultDirectory())
    private lazy var recordingExit = makeRecordingExit()
    /// Set by the first terminate. From then on nothing starts, plays or pops up.
    private var isExiting = false
    /// Built with the clipboard history, unlike quick paste's own router: a dictation
    /// goes into the list as a dictated entry, and its swap-and-restore stays out (#211).
    /// And with a typer, also unlike quick paste's: files on the clipboard are left alone
    /// and the dictation typed instead (#215).
    private let outputRouter: TranscriptionOutputRouter
    private let toastPresenter = ToastPresenter()
    private let log = Logger(subsystem: "WhisperKey", category: "AppCoordinator")
    private var cancellables = Set<AnyCancellable>()
    private var recordingStartedAt: Date?
    private var recordingTimerTask: Task<Void, Never>?
    private var welcomePresentationWorkItem: DispatchWorkItem?
    private var activeRecordingID: UUID?
    private var recordingCancellationRequested = false
    private var activeProcessingID: UUID?
    private var activeProcessingPhase: ProcessingPhase?
    private var activeProcessingStartedAt: Date?
    private var activeProcessingMetrics: ProcessingMetrics?
    private var processingTask: Task<Void, Never>?
    private var processingTimeoutTask: Task<Void, Never>?
    private var recordingIDsAwaitingLateStop = Set<UUID>()
    private var captureFailureHistoryEntryIDs = [UUID: UUID]()
    private var capturedRecordingAwaitingHistory: CapturedRecording?
    private var lastTranscriptionRequest: TranscriptionRequest?
    var hotkeyStarted = false
    var hasAppliedPermissionSnapshot = false
    var permissionPollTask: Task<Void, Never>?
    var workspaceActivationObserver: NSObjectProtocol?
    var onboardingWindowController: OnboardingWindowController?
    var welcomeWindowController: WelcomeWindowController?
    var openMenuBarPopoverHandler: (() -> Void)?
    var closeMenuBarPopoverHandler: (() -> Void)?
    var permissionWindowZOrderState: PermissionWindowZOrderState = .aboveOrdinaryApps

    init(
        settings: SettingsStore? = nil,
        history: HistoryStore? = nil,
        usageStats: UsageStatsStore? = nil,
        loginItemService: LoginItemService? = nil
    ) {
        let resolvedSettings = settings ?? SettingsStore()
        self.settings = resolvedSettings
        let resolvedHistory = history ?? HistoryStore(maxEntries: resolvedSettings.historyMaxEntries)
        self.history = resolvedHistory
        self.recordingKeeper = RecordingKeeper(history: resolvedHistory, folder: recoveryFolder)
        let resolvedUsageStats = usageStats ?? UsageStatsStore()
        self.usageStats = resolvedUsageStats
        self.hotkey = HotkeyEngineRunner(config: resolvedSettings.hotkeyConfig)
        let clipboardHistory = ClipboardHistoryStore()
        // The one line that connects the pasteboard watcher to the stored history.
        let clipboardMonitor = ClipboardMonitor.recording(into: clipboardHistory)
        let quickPasteConfiguration = resolvedSettings.quickPasteConfiguration
        let quickPaste = QuickPasteController(
            store: clipboardHistory,
            monitor: clipboardMonitor,
            configuration: quickPasteConfiguration
        )
        self.clipboardHistory = clipboardHistory
        self.clipboardMonitor = clipboardMonitor
        self.quickPaste = quickPaste
        // The one line that connects the transcription output to the clipboard history.
        // With quick paste off the monitor is not running, and the router records nothing.
        self.outputRouter = TranscriptionOutputRouter(
            clipboardHistory: TranscriptionClipboardHistory(monitor: clipboardMonitor, store: clipboardHistory),
            textTyper: CGEventTextTyper()
        )
        // Constructing these is not turning the feature on. The activation starts the
        // watcher only when the setting says so, and the event tap only when Accessibility
        // is also granted — which `synchronizeHotkey` reports as the permission changes.
        self.quickPasteActivation = QuickPasteActivation(
            watcher: clipboardMonitor,
            gesture: quickPaste,
            configuration: quickPasteConfiguration
        )
        let resolvedLoginService = loginItemService ?? SMAppServiceLoginItem()
        self.loginItem = LoginItemController(service: resolvedLoginService)
        self.launchAtLoginEnabled = self.loginItem.isEnabled

        hotkey.setOutputHandler { [weak self] output in
            guard let self else { return }
            Task { @MainActor in self.handle(output) }
        }

        quickPaste.onNotice = { [weak self] notice in
            self?.showQuickPasteNotice(notice)
        }

        observeSettings()
        observeWorkspaceActivation()
        startPermissionPolling()

        onboardingWindowController = OnboardingWindowController(coordinator: self)
        welcomeWindowController = WelcomeWindowController(coordinator: self)
        refreshPermissions(forceOnboarding: !resolvedSettings.hasPendingInstallWelcome)
    }

    deinit {
        clipboardMonitor.stop()
        permissionPollTask?.cancel()
        recordingTimerTask?.cancel()
        processingTask?.cancel()
        processingTimeoutTask?.cancel()
        welcomePresentationWorkItem?.cancel()
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
        }
    }

    var recordingTimerText: String {
        let total = Int(recordingElapsed)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// One place that tells every engine what the application is doing. The quick-paste
    /// gesture must not open while a recording or a transcription is in flight.
    func setEngineAppState(_ state: HotkeyStateMachine.AppState) {
        hotkey.setAppState(state)
        quickPaste.setAppState(state)
    }

    /// Builds the audio engine ahead of a likely start, so the start itself
    /// is only `engine.start()`. Cheap when the engine is already warm; the
    /// recorder does nothing without microphone access and never prompts.
    func prewarmRecorder() {
        guard permissions.allGranted, Self.canStartRecording(from: state) else { return }
        Task { await recorder.prewarm() }
    }

    private func handle(_ output: HotkeyOutput) {
        switch output {
        case .recordingMayStart:
            prewarmRecorder()
        case .recordingShouldStart:
            startRecording()
        case .recordingShouldStop:
            stopRecording()
        case .recordingShouldCancel:
            cancelRecording()
        }
    }

    private func startRecording() {
        let hotkeyAtNanos = DispatchTime.now().uptimeNanoseconds
        refreshPermissions()
        guard !isExiting, Self.canStartRecording(from: state), permissions.allGranted else { return }
        let recordingID = UUID()
        lastTranscriptionRequest = nil
        capturedRecordingAwaitingHistory = nil
        activeRecordingID = recordingID
        recordingCancellationRequested = false
        state = .starting
        setEngineAppState(.recording)
        toastPresenter.dismiss(animated: false)

        Task {
            var isCapturing = false
            // A start that did not become a recording leaves no recovery file.
            defer { if !isCapturing { recordingKeeper.discard(recordingID) } }
            do {
                await recorder.setOnMaxDurationReached { [weak self] in
                    guard let self else { return }
                    await MainActor.run { self.stopRecording() }
                }

                // Read ahead of the check below: nothing may suspend between it and `begin`, or
                // a cancelled start could create its file after the cancel.
                let sampleRate = await recorder.sampleRate
                let channelCount = await recorder.channelCount

                guard activeRecordingID == recordingID, !recordingCancellationRequested else {
                    finishCanceledRecording(recordingID: recordingID)
                    return
                }

                let keeperSink = recordingKeeper.begin(
                    recordingID,
                    sampleRate: sampleRate,
                    channelCount: channelCount,
                    details: recordingDetails
                )
                // Always a sink: the silence warning watches the audio even when history
                // keeps nothing (#236).
                let sink = DigitalSilenceWarning.sink(
                    sampleRate: sampleRate,
                    channelCount: channelCount,
                    downstream: keeperSink,
                    onSilence: {
                        Task { @MainActor in self.warnAboutSilentInput(recordingID: recordingID) }
                    }
                )
                try await recorder.start(sink: sink)
                let engineStartedAtNanos = DispatchTime.now().uptimeNanoseconds

                guard activeRecordingID == recordingID else {
                    recorder.recordStopRequestedForDiagnostics()
                    appendRecordingDiagnostic(
                        "recording_stop_requested_after_stale_start",
                        recordingID: recordingID
                    )
                    _ = await recorder.stop()
                    return
                }

                if recordingCancellationRequested {
                    recorder.recordStopRequestedForDiagnostics()
                    appendRecordingDiagnostic(
                        "recording_stop_requested_after_cancelled_start",
                        recordingID: recordingID
                    )
                    _ = await recorder.stop()
                    finishCanceledRecording(recordingID: recordingID)
                    return
                }

                isCapturing = true
                state = .recording
                appleMusic.recordingDidStart(enabled: settings.pauseAppleMusicWhileRecording)
                startRecordingTimer()
                playSound(.start)
                let startSoundAtNanos = DispatchTime.now().uptimeNanoseconds
                let latency = RecordingStartLatency(
                    hotkeyToEngineStartedMillis: Self.millis(from: hotkeyAtNanos, to: engineStartedAtNanos),
                    hotkeyToStartSoundMillis: Self.millis(from: hotkeyAtNanos, to: startSoundAtNanos)
                )
                logStartLatency(latency, recordingID: recordingID)
                appendRecordingDiagnostic(
                    "recording_session_started",
                    recordingID: recordingID,
                    startLatency: latency
                )
            } catch AudioRecorderError.engineStartTimedOut(let seconds) {
                guard activeRecordingID == recordingID else { return }
                handleCaptureStartTimeout(recordingID: recordingID, seconds: seconds)
            } catch AudioRecorderError.microphonePermissionDenied {
                guard activeRecordingID == recordingID else { return }
                if recordingCancellationRequested {
                    finishCanceledRecording(recordingID: recordingID)
                    return
                }
                log.error("microphone permission denied")
                await MainActor.run {
                    self.appleMusic.recordingDidEnd()
                    stopRecordingTimer()
                    activeRecordingID = nil
                    recordingCancellationRequested = false
                    state = .microphoneDenied
                    setEngineAppState(.idle)
                    playSound(.error)
                }
            } catch {
                guard activeRecordingID == recordingID else { return }
                if recordingCancellationRequested {
                    finishCanceledRecording(recordingID: recordingID)
                    return
                }
                log.error("recorder.start failed: \(LogSafe.name(of: error), privacy: .public)")
                await MainActor.run {
                    self.appleMusic.recordingDidEnd()
                    stopRecordingTimer()
                    activeRecordingID = nil
                    recordingCancellationRequested = false
                    state = .error("Recording failed: \(error)")
                    setEngineAppState(.idle)
                    playSound(.error)
                }
            }
        }
    }

    private func stopRecording() {
        guard !isExiting else { return }
        if state == .starting {
            recordingCancellationRequested = true
            recorder.recordStopRequestedForDiagnostics()
            appendRecordingDiagnostic(
                "recording_stop_requested_while_starting",
                recordingID: activeRecordingID
            )
            return
        }
        guard state == .recording else { return }
        let recordingID = activeRecordingID
        let operationID = UUID()
        recordingCancellationRequested = false
        beginProcessing(operationID: operationID)
        state = .transcribing
        setEngineAppState(.transcribing)
        log.info("transcription in flight; further hotkey presses will be suppressed")
        stopRecordingTimer()
        playSound(.stop)
        setProcessingPhase(.recordingStop, operationID: operationID)
        log.info("recording stop started operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) elapsed=0")
        recorder.recordStopRequestedForDiagnostics()
        appendRecordingDiagnostic(
            "recording_stop_requested",
            operationID: operationID,
            recordingID: recordingID,
            phase: .recordingStop
        )

        processingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let stopOutcome = await recorder.stopCapture()
            let buffer = stopOutcome.buffer
            self.appleMusic.recordingDidEnd()

            guard self.activeRecordingID == recordingID, self.isCurrentProcessing(operationID) else {
                if let recordingID,
                   self.recordingIDsAwaitingLateStop.remove(recordingID) != nil {
                    if buffer != nil {
                        if let failureEntryID = self.captureFailureHistoryEntryIDs.removeValue(forKey: recordingID) {
                            _ = self.history.remove(id: failureEntryID)
                        }
                        self.appendRecordingDiagnostic(
                            "recording_stop_finished_late",
                            operationID: operationID,
                            recordingID: recordingID,
                            phase: .recordingStop
                        )
                    } else {
                        _ = self.captureFailureHistoryEntryIDs.removeValue(forKey: recordingID)
                    }
                    self.settleStoppedRecording(stopOutcome, recordingID: recordingID, reason: "recording stop timeout")
                } else {
                    if let recordingID {
                        self.settleStoppedRecording(stopOutcome, recordingID: recordingID, reason: "a stop nobody waited for")
                    }
                    self.appendRecordingDiagnostic(
                        "recording_stop_finished_ignored",
                        operationID: operationID,
                        recordingID: recordingID,
                        phase: .recordingStop
                    )
                    self.log.info("recording stop finished after cancellation; ignoring operationID=\(operationID.uuidString, privacy: .public)")
                }
                return
            }
            self.activeRecordingID = nil

            guard let buffer else {
                self.settleStoppedRecording(stopOutcome, recordingID: recordingID, reason: "a stop without audio")
                self.log.info("recording stop finished operationID=\(operationID.uuidString, privacy: .public) audioDuration=0 pcmBytes=0 elapsed=\(self.processingElapsed(), privacy: .public)")
                if stopOutcome == .noAudio {
                    // Long enough to keep, but the microphone delivered nothing (#200).
                    self.log.error("recording had no audio: the microphone delivered nothing operationID=\(operationID.uuidString, privacy: .public)")
                    self.appendRecordingDiagnostic(
                        "recording_stop_finished_no_audio",
                        operationID: operationID,
                        recordingID: recordingID,
                        phase: .recordingStop
                    )
                    // `.recordingCaptureTimedOut` is the no-audio family: its toast has no
                    // action, since there is nothing to retry.
                    self.handleTranscriptionFailure(
                        operationID: operationID,
                        reason: .recordingCaptureTimedOut,
                        message: Self.noAudioFromMicrophoneMessage
                    )
                    return
                }
                let discardReason = stopOutcome == .notRecording ? "nothing was recording" : "under min duration"
                self.log.info("recording discarded (\(discardReason, privacy: .public)) operationID=\(operationID.uuidString, privacy: .public)")
                self.appendRecordingDiagnostic(
                    "recording_stop_finished_no_buffer",
                    operationID: operationID,
                    recordingID: recordingID,
                    phase: .recordingStop
                )
                self.completeProcessing(operationID: operationID, clearCachedAudio: true, playDoneSound: false)
                return
            }

            self.activeProcessingMetrics?.audioDuration = buffer.duration
            self.activeProcessingMetrics?.byteSize = buffer.samples.count
            self.capturedRecordingAwaitingHistory = CapturedRecording(recordingID: recordingID, buffer: buffer)
            self.log.info("recording stop finished operationID=\(operationID.uuidString, privacy: .public) audioDuration=\(buffer.duration, privacy: .public) pcmBytes=\(buffer.samples.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
            self.appendRecordingDiagnostic(
                "recording_stop_finished",
                operationID: operationID,
                recordingID: recordingID,
                phase: .recordingStop
            )

            await self.transcribeNew(buffer: buffer, recordingID: recordingID, operationID: operationID)
        }
    }

    private func cancelRecording() {
        guard !isExiting else { return }
        if state == .starting {
            recordingCancellationRequested = true
            return
        }
        guard state == .recording else { return }
        let recordingID = activeRecordingID
        recordingCancellationRequested = true
        lastTranscriptionRequest = nil
        stopRecordingTimer()
        log.info("recording cancellation requested")
        recorder.recordStopRequestedForDiagnostics()
        appendRecordingDiagnostic(
            "recording_stop_requested_cancel",
            recordingID: recordingID
        )

        Task {
            let outcome = await recorder.stopCapture()
            appleMusic.recordingDidEnd()
            appendRecordingDiagnostic(
                "recording_stop_finished_cancel",
                recordingID: recordingID
            )
            settleStoppedRecording(outcome, recordingID: recordingID, reason: "manual recording stop")
            finishCanceledRecording(recordingID: recordingID)
        }
    }

    private func finishCanceledRecording(recordingID: UUID?) {
        guard activeRecordingID == recordingID else { return }
        log.info("recording canceled; captured audio was saved to history when available")
        activeRecordingID = nil
        recordingCancellationRequested = false
        lastTranscriptionRequest = nil
        stopRecordingTimer()
        state = .idle
        setEngineAppState(.idle)
    }

    func cancelActiveOperation() {
        switch state {
        case .starting, .recording:
            cancelRecording()
        case .transcribing:
            cancelProcessingManually()
        case .idle, .error, .microphoneDenied, .accessibilityDenied:
            break
        }
    }

    private func cancelProcessingManually() {
        guard !isExiting, state == .transcribing else { return }
        let operationID = activeProcessingID
        let metrics = activeProcessingMetrics
        let phase = activeProcessingPhase
        let recordingID = activeRecordingID
        log.info("manual cancel operationID=\(operationID?.uuidString ?? "nil", privacy: .public) phase=\(self.activeProcessingPhase?.rawValue ?? "none", privacy: .public) provider=\(metrics?.providerID ?? self.settings.provider.rawValue, privacy: .public) model=\(metrics?.modelID ?? self.currentTranscriptionModelID, privacy: .public) audioDuration=\(metrics?.audioDuration ?? -1, privacy: .public) bytes=\(metrics?.byteSize ?? -1, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
        processingTask?.cancel()
        processingTimeoutTask?.cancel()
        processingTask = nil
        processingTimeoutTask = nil
        if phase == .recordingStop, let recordingID {
            recordingIDsAwaitingLateStop.insert(recordingID)
        }
        saveCapturedRecordingAwaitingHistory(reason: "manual processing stop")
        activeProcessingID = nil
        activeProcessingPhase = nil
        activeProcessingStartedAt = nil
        activeProcessingMetrics = nil
        activeRecordingID = nil
        recordingCancellationRequested = false
        stopRecordingTimer()
        toastPresenter.dismiss(animated: false)
        state = .idle
        setEngineAppState(.idle)

        recorder.recordStopRequestedForDiagnostics()
        appendRecordingDiagnostic(
            "recording_stop_requested_processing_cancel",
            operationID: operationID,
            recordingID: recordingID,
            phase: phase,
            metrics: metrics
        )
        Task {
            let outcome = await recorder.stopCapture()
            appleMusic.recordingDidEnd()
            appendRecordingDiagnostic(
                "recording_stop_finished_processing_cancel",
                operationID: operationID,
                recordingID: recordingID,
                phase: phase,
                metrics: metrics
            )
            if let recordingID,
               recordingIDsAwaitingLateStop.remove(recordingID) != nil {
                settleStoppedRecording(
                    outcome,
                    recordingID: recordingID,
                    reason: "manual stop while recording was finalizing"
                )
            }
        }
    }

    private func transcribeNew(buffer: AudioBuffer, recordingID: UUID?, operationID: UUID) async {
        guard isCurrentProcessing(operationID) else { return }
        let language = settings.language.isoCode
        let encoded: EncodedAudio
        do {
            setProcessingPhase(.encode, operationID: operationID)
            log.info("encode started operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(buffer.duration, privacy: .public) pcmBytes=\(buffer.samples.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
            try Task.checkCancellation()
            encoded = try encoder.encode(buffer)
            try Task.checkCancellation()
        } catch {
            guard isCurrentProcessing(operationID), !Task.isCancelled else { return }
            log.error("encode failed operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(buffer.duration, privacy: .public) pcmBytes=\(buffer.samples.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public) error=\(LogSafe.name(of: error), privacy: .public)")
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            saveCapturedRecordingAwaitingHistory(reason: "audio encoding failure")
            self.lastTranscriptionRequest = nil
            self.handleTranscriptionFailure(operationID: operationID, reason: .transcription(.unknown), message: message)
            return
        }

        let audioDuration = buffer.duration
        let levels = Self.audioLevels(buffer)
        log.info("recording captured duration=\(audioDuration, privacy: .public) pcmBytes=\(buffer.samples.count, privacy: .public) sampleRate=\(buffer.sampleRate, privacy: .public) channels=\(buffer.channelCount, privacy: .public) rmsDbFS=\(levels.rmsDbFS, privacy: .public) peakDbFS=\(levels.peakDbFS, privacy: .public)")
        activeProcessingMetrics?.audioDuration = audioDuration
        activeProcessingMetrics?.byteSize = encoded.data.count
        log.info("encode finished operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")

        let rowID = recordingID ?? UUID()
        let historyEntry = recordingKeeper.save(
            encoded,
            duration: audioDuration,
            rowID,
            details: recordingDetails
        )
        if history.maxEntries > 0, historyEntry == nil {
            log.error("could not save recording for transcription history")
        }
        capturedRecordingAwaitingHistory = nil
        // The audio has its row; the rest waits for Retry in the next launch.
        guard !isExiting else { return }
        if buffer.isDigitalSilence {
            log.error("recording contains digital silence operationID=\(operationID.uuidString, privacy: .public) audioDuration=\(audioDuration, privacy: .public) pcmBytes=\(buffer.samples.count, privacy: .public)")
            appendRecordingDiagnostic(
                "recording_digital_silence",
                operationID: operationID,
                phase: activeProcessingPhase
            )
            if let historyEntryID = historyEntry?.id {
                _ = history.markSilentAudio(id: historyEntryID)
            }
            lastTranscriptionRequest = nil
            handleTranscriptionFailure(
                operationID: operationID,
                reason: .transcription(.unknown),
                message: "WhisperKey recorded silence. Check the input level and microphone selected in System Settings.",
                toastStyle: .information
            )
            return
        }
        self.lastTranscriptionRequest = TranscriptionRequest(
            encoded: encoded,
            language: language,
            audioDuration: audioDuration,
            historyEntryID: historyEntry?.id,
            unsavedRecordingID: historyEntry == nil ? rowID : nil
        )
        await runTranscription(
            encoded: encoded,
            language: language,
            audioDuration: audioDuration,
            historyEntryID: historyEntry?.id,
            unsavedRecordingID: historyEntry == nil ? rowID : nil,
            operationID: operationID
        )
    }

    private func runTranscription(
        encoded: EncodedAudio,
        language: String?,
        audioDuration: TimeInterval,
        historyEntryID: UUID?,
        unsavedRecordingID: UUID?,
        operationID: UUID
    ) async {
        guard !isExiting, isCurrentProcessing(operationID) else { return }
        // Which key this request carries, so a refusal marks that key and no other.
        let providerID = settings.provider
        let apiKey = settings.apiKey(for: providerID)
        guard let provider = settings.makeTranscriptionProvider() else {
            log.error("no provider configured; cannot transcribe")
            handleTranscriptionFailure(
                operationID: operationID,
                reason: .missingProvider,
                message: "Set the API key in Settings."
            )
            return
        }

        do {
            setProcessingPhase(.transcription, operationID: operationID)
            log.info("transcription started operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) mimeType=\(encoded.mimeType, privacy: .public) extension=\(encoded.fileExtension, privacy: .public) bytes=\(encoded.data.count, privacy: .public) audioDuration=\(audioDuration, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
            try Task.checkCancellation()
            let text = try await provider.transcribe(audio: encoded, language: language)
            try Task.checkCancellation()
            guard isCurrentProcessing(operationID) else {
                log.info("provider response ignored for stale operationID=\(operationID.uuidString, privacy: .public)")
                return
            }
            let trimmedLength = text.trimmingCharacters(in: .whitespacesAndNewlines).count
            log.info("provider response operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public) chars=\(text.count, privacy: .public) trimmedChars=\(trimmedLength, privacy: .public)")
            log.info("transcription parsed chars=\(text.count, privacy: .public) trimmedChars=\(trimmedLength, privacy: .public)")

            guard trimmedLength > 0 else {
                log.info("empty transcription result; marking history entry as no speech detected provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public)")
                if let historyEntryID {
                    _ = history.markNoSpeechDetected(id: historyEntryID)
                }
                handleTranscriptionFailure(
                    operationID: operationID,
                    reason: .transcription(.unknown),
                    message: "No speech detected",
                    toastStyle: .information
                )
                return
            }

            let outputSettings = TranscriptionOutputSettings(
                saveToClipboard: settings.saveTranscriptionToClipboard,
                autoPaste: settings.autoPasteTranscription
            )
            setProcessingPhase(.outputDelivery, operationID: operationID)
            log.info("output delivery started operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) saveToClipboard=\(outputSettings.saveToClipboard, privacy: .public) autoPaste=\(outputSettings.autoPaste, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
            try Task.checkCancellation()
            let output = await outputRouter.deliver(text: text, settings: outputSettings)
            try Task.checkCancellation()
            guard isCurrentProcessing(operationID) else {
                log.info("output delivery result ignored for stale operationID=\(operationID.uuidString, privacy: .public)")
                return
            }
            log.info("output delivery finished operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public) wroteClipboard=\(output.wroteClipboard, privacy: .public) pasteDecision=\(String(describing: output.pasteDecision), privacy: .public) restoredClipboard=\(output.restoredClipboard, privacy: .public) delivery=\(String(describing: output.delivery), privacy: .public)")
            log.info("transcription output saveToClipboard=\(outputSettings.saveToClipboard, privacy: .public) autoPaste=\(outputSettings.autoPaste, privacy: .public) wroteClipboard=\(output.wroteClipboard, privacy: .public) pasteDecision=\(String(describing: output.pasteDecision), privacy: .public) restoredClipboard=\(output.restoredClipboard, privacy: .public)")
            let priceEstimate = TranscriptionCostEstimator.estimate(
                providerID: settings.provider.rawValue,
                model: currentTranscriptionModelID,
                audioDurationSeconds: audioDuration
            )
            if let historyEntryID {
                _ = history.markRecognized(
                    id: historyEntryID,
                    text: text,
                    providerID: settings.provider.rawValue,
                    language: language,
                    model: currentTranscriptionModelID,
                    estimatedPriceAtTime: priceEstimate?.amount,
                    currency: priceEstimate?.currency,
                    destinationUsed: Self.destinationUsed(for: outputSettings),
                    copiedToClipboard: outputSettings.saveToClipboard && output.wroteClipboard,
                    autoPasted: output.autoPasted
                )
            } else {
                _ = history.append(
                    text: text,
                    providerID: settings.provider.rawValue,
                    language: language,
                    id: unsavedRecordingID ?? UUID(),
                    audioDurationSeconds: audioDuration,
                    model: currentTranscriptionModelID,
                    estimatedPriceAtTime: priceEstimate?.amount,
                    currency: priceEstimate?.currency,
                    destinationUsed: Self.destinationUsed(for: outputSettings),
                    copiedToClipboard: outputSettings.saveToClipboard && output.wroteClipboard,
                    autoPasted: output.autoPasted
                )
                if let unsavedRecordingID {
                    recordingKeeper.textDelivered(unsavedRecordingID)
                }
            }
            if priceEstimate == nil {
                log.error("missing pricing rule for provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public); usage cost will be omitted")
            }
            usageStats.record(
                providerID: settings.provider.rawValue,
                modelID: currentTranscriptionModelID,
                wordCount: HistoryEntry.countWords(in: text),
                audioDurationSeconds: audioDuration,
                estimatedPriceAtTime: priceEstimate?.amount,
                currency: priceEstimate?.currency
            )
            completeProcessing(operationID: operationID, clearCachedAudio: true, playDoneSound: true)
        } catch is CancellationError {
            log.info("processing task cancelled operationID=\(operationID.uuidString, privacy: .public) phase=\(self.activeProcessingPhase?.rawValue ?? "none", privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
        } catch let error as TranscriptionError {
            guard isCurrentProcessing(operationID) else {
                log.info("provider error ignored for stale operationID=\(operationID.uuidString, privacy: .public) error=\(LogSafe.name(of: error), privacy: .public)")
                return
            }
            log.error("provider error operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public) error=\(LogSafe.name(of: error), privacy: .public)")
            let message = error.errorDescription ?? "Transcription failed."
            settings.recordTranscriptionFailure(error.category, provider: providerID, apiKey: apiKey)
            handleTranscriptionFailure(operationID: operationID, reason: .transcription(error.category), message: message)
        } catch {
            guard isCurrentProcessing(operationID) else {
                log.info("provider error ignored for stale operationID=\(operationID.uuidString, privacy: .public) error=\(LogSafe.name(of: error), privacy: .public)")
                return
            }
            log.error("provider error operationID=\(operationID.uuidString, privacy: .public) provider=\(self.settings.provider.rawValue, privacy: .public) model=\(self.currentTranscriptionModelID, privacy: .public) audioDuration=\(audioDuration, privacy: .public) bytes=\(encoded.data.count, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public) error=\(LogSafe.name(of: error), privacy: .public)")
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            handleTranscriptionFailure(operationID: operationID, reason: .transcription(.unknown), message: message)
        }
    }

    /// The one check of the stored key at launch (#104). A refusal marks the key in
    /// Settings and shows the same toast a refused dictation does — the toast alone, with
    /// no error sound and no error state in the menu bar. No answer at all (offline,
    /// timeout, rate limit, server error) stays silent.
    func checkStoredAPIKeyAtLaunch() {
        #if DEBUG
        // A snapshot run shows staged state as it is: no network call, no mark changed.
        if let directory = UserDefaults.standard.string(forKey: SettingsSnapshotHook.directoryArgument),
           !directory.isEmpty {
            return
        }
        #endif
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.settings.checkStoredAPIKeyAtLaunch { provider, key in
                switch provider {
                case .openai: await OpenAIProvider.validateAPIKey(key)
                case .groq: await GroqProvider.validateAPIKey(key)
                }
            }
            self.log.info("launch API key check provider=\(self.settings.provider.rawValue, privacy: .public) outcome=\(String(describing: outcome), privacy: .public)")
            guard outcome == .rejected else { return }
            // Never over a recording, a transcription or a permission prompt: the mark in
            // Settings is already set, and the next refused dictation shows the toast.
            guard Self.canStartRecording(from: self.state), self.activeProcessingID == nil else { return }
            self.showFailureToast(
                reason: .transcription(.unauthorized),
                message: TranscriptionError.unauthorized(message: nil).errorDescription ?? "Invalid API key."
            )
        }
    }

    func retryLastTranscription() {
        guard let request = lastTranscriptionRequest else {
            log.info("retry requested but no cached audio; falling back to Open Settings toast")
            handleTranscriptionFailure(
                reason: .missingProvider,
                message: "Nothing to retry. Open Settings to check your configuration."
            )
            return
        }
        let operationID = UUID()
        beginProcessing(operationID: operationID)
        activeProcessingMetrics?.audioDuration = request.audioDuration
        activeProcessingMetrics?.byteSize = request.encoded.data.count
        state = .transcribing
        retryingEntryID = request.historyEntryID
        setEngineAppState(.transcribing)
        processingTask = Task { @MainActor in
            await self.runTranscription(
                encoded: request.encoded,
                language: request.language,
                audioDuration: request.audioDuration,
                historyEntryID: request.historyEntryID,
                unsavedRecordingID: request.unsavedRecordingID,
                operationID: operationID
            )
        }
    }

    func retryHistoryEntry(_ entry: HistoryEntry) {
        guard entry.canRetryRecognition else { return }
        guard Self.canStartRecording(from: state) else { return }
        let audioData: Data
        do {
            audioData = try history.audioData(for: entry)
        } catch {
            handleTranscriptionFailure(
                reason: .transcription(.unknown),
                message: "The audio file is no longer available."
            )
            return
        }

        let fileExtension = entry.audioFileName.map { ($0 as NSString).pathExtension.lowercased() } ?? "wav"
        guard fileExtension == "wav" else {
            handleTranscriptionFailure(
                reason: .transcription(.unknown),
                message: "This recording uses an unsupported audio format."
            )
            return
        }

        let request = TranscriptionRequest(
            encoded: EncodedAudio(data: audioData, mimeType: "audio/wav", fileExtension: fileExtension),
            language: settings.language.isoCode,
            audioDuration: entry.audioDurationSeconds ?? 0,
            historyEntryID: entry.id
        )
        lastTranscriptionRequest = request
        let operationID = UUID()
        beginProcessing(operationID: operationID)
        activeProcessingMetrics?.audioDuration = request.audioDuration
        activeProcessingMetrics?.byteSize = request.encoded.data.count
        state = .transcribing
        retryingEntryID = request.historyEntryID
        setEngineAppState(.transcribing)
        processingTask = Task { @MainActor in
            await self.runTranscription(
                encoded: request.encoded,
                language: request.language,
                audioDuration: request.audioDuration,
                historyEntryID: request.historyEntryID,
                unsavedRecordingID: request.unsavedRecordingID,
                operationID: operationID
            )
        }
    }

    var currentTranscriptionModelID: String {
        settings.currentTranscriptionModelID
    }

    func openSettingsWindow() {
        SettingsWindowController.show(coordinator: self)
    }

    func presentWelcomeIfNeeded() {
        let hasPendingInstallWelcome = settings.hasPendingInstallWelcome
        log.info("presentWelcomeIfNeeded pending=\(hasPendingInstallWelcome, privacy: .public)")
        guard hasPendingInstallWelcome else { return }

        welcomeWindowController?.show()
    }

    func scheduleWelcomePresentationAfterLaunch() {
        welcomePresentationWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.presentWelcomeIfNeeded()
            }
        }
        welcomePresentationWorkItem = workItem
        log.info("scheduled welcome presentation after launch")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    var shouldSuppressPermissionOnboardingForWelcome: Bool {
        settings.hasPendingInstallWelcome
    }

    func completeWelcome(openSettings: Bool) {
        welcomePresentationWorkItem?.cancel()
        settings.markInstallWelcomePresented()
        welcomeWindowController?.close()

        guard openSettings else { return }
        openMenuBarPopover()

        // Let the popover finish its deferred ordering before putting Settings on top.
        DispatchQueue.main.async { [weak self] in
            self?.openSettingsWindow()
        }
    }

    private static func destinationUsed(for settings: TranscriptionOutputSettings) -> String {
        switch (settings.saveToClipboard, settings.autoPaste) {
        case (true, true):
            return "clipboardAndAutoPaste"
        case (true, false):
            return "clipboard"
        case (false, true):
            return "autoPaste"
        case (false, false):
            return "none"
        }
    }

    private static func audioLevels(_ buffer: AudioBuffer) -> (rmsDbFS: Double, peakDbFS: Double) {
        let bytes = buffer.samples
        guard bytes.count >= 2 else {
            return (-Double.infinity, -Double.infinity)
        }

        var sumSquares = 0.0
        var peak = 0.0
        var sampleCount = 0

        bytes.withUnsafeBytes { rawBuffer in
            let byteBuffer = rawBuffer.bindMemory(to: UInt8.self)
            var index = 0
            while index + 1 < byteBuffer.count {
                let low = UInt16(byteBuffer[index])
                let high = UInt16(byteBuffer[index + 1]) << 8
                let sample = Int16(bitPattern: high | low)
                let normalized = abs(Double(sample) / Double(Int16.max))
                sumSquares += normalized * normalized
                peak = max(peak, normalized)
                sampleCount += 1
                index += 2
            }
        }

        guard sampleCount > 0 else {
            return (-Double.infinity, -Double.infinity)
        }

        let rms = sqrt(sumSquares / Double(sampleCount))
        return (dbFS(rms), dbFS(peak))
    }

    private static func dbFS(_ value: Double) -> Double {
        guard value > 0 else { return -Double.infinity }
        return 20 * log10(value)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        switch loginItem.setEnabled(enabled) {
        case .success(let actual):
            launchAtLoginEnabled = actual
            launchAtLoginError = nil
        case .failure(let error):
            launchAtLoginEnabled = loginItem.isEnabled
            switch error {
            case .registerFailed(let message):
                launchAtLoginError = "Couldn't enable launch at login: \(message)"
            case .unregisterFailed(let message):
                launchAtLoginError = "Couldn't disable launch at login: \(message)"
            }
        }
    }

    func refreshLaunchAtLoginState() {
        launchAtLoginEnabled = loginItem.isEnabled
    }

    func openMenuBarPopover() {
        openMenuBarPopoverHandler?()
    }

    private func beginProcessing(operationID: UUID) {
        processingTask?.cancel()
        processingTimeoutTask?.cancel()
        activeProcessingID = operationID
        activeProcessingPhase = nil
        activeProcessingStartedAt = Date()
        activeProcessingMetrics = ProcessingMetrics(
            providerID: settings.provider.rawValue,
            modelID: currentTranscriptionModelID,
            audioDuration: nil,
            byteSize: nil
        )
        processingTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.processingTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.handleProcessingTimeout(operationID: operationID)
            }
        }
    }

    private static var processingTimeoutNanoseconds: UInt64 {
        UInt64((processingTimeout * 1_000_000_000).rounded(.up))
    }

    private func setProcessingPhase(_ phase: ProcessingPhase, operationID: UUID) {
        guard activeProcessingID == operationID else { return }
        activeProcessingPhase = phase
    }

    private func isCurrentProcessing(_ operationID: UUID) -> Bool {
        activeProcessingID == operationID
    }

    private func processingElapsed() -> TimeInterval {
        activeProcessingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
    }

    private func appendRecordingDiagnostic(
        _ name: String,
        operationID: UUID? = nil,
        recordingID: UUID? = nil,
        phase: ProcessingPhase? = nil,
        metrics: ProcessingMetrics? = nil,
        recorderSnapshot: AudioRecorderDiagnosticsSnapshot? = nil,
        startLatency: RecordingStartLatency? = nil
    ) {
        let resolvedMetrics = metrics ?? activeProcessingMetrics
        let event = RecordingDiagnosticsEvent(
            timestamp: Date(),
            name: name,
            operationID: operationID?.uuidString,
            recordingID: recordingID?.uuidString,
            phase: phase?.rawValue ?? activeProcessingPhase?.rawValue,
            providerID: resolvedMetrics?.providerID ?? settings.provider.rawValue,
            modelID: resolvedMetrics?.modelID ?? currentTranscriptionModelID,
            elapsedSeconds: activeProcessingStartedAt.map { Date().timeIntervalSince($0) },
            audioDurationSeconds: resolvedMetrics?.audioDuration,
            byteSize: resolvedMetrics?.byteSize,
            appBundleID: Bundle.main.bundleIdentifier,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            recorder: recorderSnapshot ?? recorder.diagnosticsSnapshot(),
            startLatency: startLatency
        )
        RecordingDiagnosticsFile.append(event, logger: log)
    }

    private static func millis(from startNanos: UInt64, to endNanos: UInt64) -> Double {
        Double(endNanos &- startNanos) / 1_000_000
    }

    /// `notice`, not `info`: only notice and above persist in the unified log.
    private func logStartLatency(_ latency: RecordingStartLatency, recordingID: UUID) {
        let snapshot = recorder.diagnosticsSnapshot()
        let values: [(String, Double?)] = [
            ("hotkeyToEngineStartedMs", latency.hotkeyToEngineStartedMillis),
            ("hotkeyToStartSoundMs", latency.hotkeyToStartSoundMillis),
            ("beginTotalMs", snapshot.beginTotalMillis),
            ("inputNodeMs", snapshot.inputNodeMillis),
            ("installTapMs", snapshot.installTapMillis),
            ("prepareMs", snapshot.prepareMillis),
            ("engineStartMs", snapshot.engineStartMillis),
        ]
        let fields = values
            .map { name, value in "\(name)=\(value.map { String(format: "%.1f", $0) } ?? "nil")" }
            .joined(separator: " ")
        let reused = snapshot.reusedEngine.map { String($0) } ?? "nil"
        log.notice("recording start latency recordingID=\(recordingID.uuidString, privacy: .public) \(fields, privacy: .public) reusedEngine=\(reused, privacy: .public)")
    }

    private func completeProcessing(operationID: UUID, clearCachedAudio: Bool, playDoneSound: Bool) {
        guard isCurrentProcessing(operationID) else { return }
        if clearCachedAudio {
            lastTranscriptionRequest = nil
        }
        processingTimeoutTask?.cancel()
        processingTimeoutTask = nil
        processingTask = nil
        activeProcessingID = nil
        activeProcessingPhase = nil
        activeProcessingStartedAt = nil
        activeProcessingMetrics = nil
        activeRecordingID = nil
        capturedRecordingAwaitingHistory = nil
        state = .idle
        setEngineAppState(.idle)
        if playDoneSound {
            playSound(.done)
        }
    }

    /// The microphone never started: the audio engine did not answer within
    /// the recorder's start deadline. No audio exists, so this is reported and
    /// recorded as a terminal capture failure rather than a cancelled press.
    private func handleCaptureStartTimeout(recordingID: UUID, seconds: TimeInterval) {
        let recorderSnapshot = recorder.diagnosticsSnapshot()
        log.error("recording start timeout recordingID=\(recordingID.uuidString, privacy: .public) deadline=\(seconds, privacy: .public)")
        appendRecordingDiagnostic(
            "recording_start_timeout",
            recordingID: recordingID,
            recorderSnapshot: recorderSnapshot
        )
        history.appendCaptureFailed(
            providerID: settings.provider.rawValue,
            language: settings.language.isoCode,
            model: currentTranscriptionModelID,
            message: "Microphone did not start; the audio system stopped responding"
        )
        appleMusic.recordingDidEnd()
        stopRecordingTimer()
        activeRecordingID = nil
        recordingCancellationRequested = false
        handleTranscriptionFailure(
            reason: .recordingCaptureTimedOut,
            message: "Recording did not start: the audio system is not responding"
        )
    }

    private func handleProcessingTimeout(operationID: UUID) {
        guard isCurrentProcessing(operationID) else { return }
        let metrics = activeProcessingMetrics
        let phase = activeProcessingPhase
        let recorderSnapshot = recorder.diagnosticsSnapshot()
        log.error("processing timeout operationID=\(operationID.uuidString, privacy: .public) phase=\(self.activeProcessingPhase?.rawValue ?? "none", privacy: .public) provider=\(metrics?.providerID ?? self.settings.provider.rawValue, privacy: .public) model=\(metrics?.modelID ?? self.currentTranscriptionModelID, privacy: .public) audioDuration=\(metrics?.audioDuration ?? -1, privacy: .public) bytes=\(metrics?.byteSize ?? -1, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
        log.error("provider timeout operationID=\(operationID.uuidString, privacy: .public) provider=\(metrics?.providerID ?? self.settings.provider.rawValue, privacy: .public) model=\(metrics?.modelID ?? self.currentTranscriptionModelID, privacy: .public) audioDuration=\(metrics?.audioDuration ?? -1, privacy: .public) bytes=\(metrics?.byteSize ?? -1, privacy: .public) elapsed=\(self.processingElapsed(), privacy: .public)")
        appendRecordingDiagnostic(
            phase == .recordingStop ? "recording_stop_timeout" : "processing_timeout",
            operationID: operationID,
            recordingID: activeRecordingID,
            phase: phase,
            metrics: metrics,
            recorderSnapshot: recorderSnapshot
        )
        processingTask?.cancel()
        processingTimeoutTask?.cancel()
        processingTask = nil
        processingTimeoutTask = nil
        if phase == .recordingStop, let recordingID = activeRecordingID {
            recordingIDsAwaitingLateStop.insert(recordingID)
            recordingKeeper.stopTimedOut(recordingID)
            if capturedRecordingAwaitingHistory == nil,
               let entry = history.appendCaptureFailed(
                   providerID: metrics?.providerID ?? settings.provider.rawValue,
                   language: settings.language.isoCode,
                   model: metrics?.modelID ?? currentTranscriptionModelID,
                   message: "Audio capture timed out before audio was available",
                   id: RecoveryFolder.captureFailureRowID(for: recordingID)
               ) {
                captureFailureHistoryEntryIDs[recordingID] = entry.id
            }
        }
        saveCapturedRecordingAwaitingHistory(reason: "processing timeout")
        activeProcessingID = nil
        activeProcessingPhase = nil
        activeProcessingStartedAt = nil
        activeProcessingMetrics = nil
        activeRecordingID = nil
        handleTranscriptionFailure(
            reason: phase == .recordingStop ? .recordingCaptureTimedOut : .transcription(.timedOut),
            message: Self.processingTimeoutMessage(
                phase: phase,
                providerID: metrics?.providerID ?? settings.provider.rawValue
            )
        )

        if phase != .recordingStop {
            Task {
                recorder.recordStopRequestedForDiagnostics()
                _ = await recorder.stop()
                appleMusic.recordingDidEnd()
            }
        }
    }

    /// The toast for a recording of normal length into which the microphone delivered
    /// nothing (#200).
    static let noAudioFromMicrophoneMessage = "No audio came from the microphone, so nothing was recorded. Try again."

    private static func processingTimeoutMessage(phase: ProcessingPhase?, providerID: String) -> String {
        switch phase {
        case .recordingStop:
            return "WhisperKey could not finish reading audio from the microphone. No audio was available to save for Retry. Check the input device, then try again."
        case .encode:
            return "WhisperKey spent 30 seconds preparing the audio on this Mac. This is a local processing issue, not a provider error."
        case .transcription:
            let provider = TranscriptionProviderID(rawValue: providerID)?.displayName ?? providerID
            return "No response from \(provider) within 30 seconds. It may be your network or \(provider); no response arrived, so WhisperKey cannot tell which."
        case .outputDelivery:
            return "The transcription finished, but WhisperKey spent 30 seconds delivering the text on this Mac. This is a local output issue, not a provider error."
        case nil:
            return "WhisperKey stopped processing after 30 seconds before it could identify the stage. Try again."
        }
    }

    private func handleTranscriptionFailure(
        operationID: UUID,
        reason: ToastReason,
        message: String,
        toastStyle: ToastStyle = .warning
    ) {
        guard isCurrentProcessing(operationID) else { return }
        processingTimeoutTask?.cancel()
        processingTimeoutTask = nil
        processingTask = nil
        activeProcessingID = nil
        activeProcessingPhase = nil
        activeProcessingStartedAt = nil
        activeProcessingMetrics = nil
        activeRecordingID = nil
        handleTranscriptionFailure(reason: reason, message: message, toastStyle: toastStyle)
    }

    private func saveCapturedRecordingAwaitingHistory(reason: String) {
        guard let captured = capturedRecordingAwaitingHistory else { return }
        capturedRecordingAwaitingHistory = nil
        saveCapturedRecordingForRetry(captured.buffer, recordingID: captured.recordingID, reason: reason)
    }

    private func saveCapturedRecordingForRetry(
        _ buffer: AudioBuffer,
        recordingID: UUID?,
        reason: String
    ) {
        do {
            let entry = try recordingKeeper.save(buffer, recordingID ?? UUID(), details: recordingDetails)
            if let entry {
                log.info("recording saved to history after \(reason, privacy: .public) recordingID=\(recordingID?.uuidString ?? "nil", privacy: .public) historyEntryID=\(entry.id.uuidString, privacy: .public) audioDuration=\(buffer.duration, privacy: .public)")
            } else {
                log.error("recording could not be saved to history after \(reason, privacy: .public) recordingID=\(recordingID?.uuidString ?? "nil", privacy: .public)")
            }
        } catch {
            log.error("recording could not be encoded for history after \(reason, privacy: .public) recordingID=\(recordingID?.uuidString ?? "nil", privacy: .public) error=\(LogSafe.name(of: error), privacy: .public)")
        }
    }

    /// The recorder answered a stop: its audio gets a row, and a press too short or a capture
    /// without audio leaves no recovery file.
    private func settleStoppedRecording(
        _ outcome: AudioRecorderStopOutcome,
        recordingID: UUID?,
        reason: String
    ) {
        if let buffer = outcome.buffer {
            saveCapturedRecordingForRetry(buffer, recordingID: recordingID, reason: reason)
        } else if let recordingID {
            _ = try? recordingKeeper.finish(outcome, recordingID, details: recordingDetails)
        }
    }

    private var recordingDetails: RecordingDetails {
        RecordingDetails(
            providerID: settings.provider.rawValue,
            modelID: currentTranscriptionModelID,
            language: settings.language.isoCode
        )
    }

    // MARK: - Quitting without losing the recording (#233)

    /// Turns what a crash, a kill or a power loss left on disk into history rows with Retry.
    func recoverRecordingsAtLaunch() {
        #if DEBUG
        // A snapshot run shows staged state as it is.
        if let directory = UserDefaults.standard.string(forKey: SettingsSnapshotHook.directoryArgument),
           !directory.isEmpty {
            return
        }
        #endif
        _ = recoveryFolder.recover(into: history)
    }

    /// The app is about to terminate. Answers at once; with `.saveFirst` the reply to AppKit
    /// follows within `RecordingExit.defaultBound`.
    func prepareToExit() -> RecordingExit.Answer {
        let answer = recordingExit.request()
        isExiting = true
        log.notice("exit requested: \(answer == .exitNow ? "nothing to save" : "saving first", privacy: .public)")
        return answer
    }

    var isSavingBeforeExit: Bool { recordingExit.isPending }

    private func makeRecordingExit() -> RecordingExit {
        RecordingExit(keeper: recordingKeeper, actions: RecordingExit.Actions(
            microphone: { [unowned self] in
                switch state {
                case .starting: .starting
                // Esc leaves the state until its own stop has answered.
                case .recording: recordingCancellationRequested ? .idle : .recording
                case .idle, .transcribing, .error, .microphoneDenied, .accessibilityDenied: .idle
                }
            },
            cancelStart: { [unowned self] in
                recordingCancellationRequested = true
                if let activeRecordingID { recordingKeeper.discard(activeRecordingID) }
            },
            stopAndSave: { [unowned self] in
                let recordingID = activeRecordingID
                stopRecordingTimer()
                recorder.recordStopRequestedForDiagnostics()
                appendRecordingDiagnostic("recording_stop_requested_exit", recordingID: recordingID)
                let outcome = await recorder.stopCapture()
                settleStoppedRecording(outcome, recordingID: recordingID, reason: "app exit")
                appendRecordingDiagnostic("recording_stop_finished_exit", recordingID: recordingID)
            },
            musicNeedsResuming: { [unowned self] in appleMusic.needsResuming },
            resumeMusic: { [unowned self] in await appleMusic.resumeForExit() },
            reply: { NSApp.reply(toApplicationShouldTerminate: true) }
        ))
    }

    private func handleTranscriptionFailure(
        reason: ToastReason,
        message: String,
        toastStyle: ToastStyle = .warning
    ) {
        state = .error(message)
        setEngineAppState(.idle)
        playSound(.error)
        showFailureToast(reason: reason, message: message, toastStyle: toastStyle)
    }

    /// The failure toast and its action, without the error state and sound. The launch
    /// key check shows only this: nothing failed in front of the user then.
    private func showFailureToast(
        reason: ToastReason,
        message: String,
        toastStyle: ToastStyle = .warning
    ) {
        guard !isExiting else { return }
        let content = ToastDecision.content(
            reason: reason,
            message: message,
            hasCachedAudio: lastTranscriptionRequest != nil,
            style: toastStyle
        )
        toastPresenter.show(content: content) { [weak self] in
            guard let self else { return }
            switch content.action {
            case .retry:
                self.retryLastTranscription()
            case .openSettings:
                self.openSettingsWindow()
            case .none:
                break
            }
        }
    }

    /// The quick-paste gesture's only voice.
    ///
    /// Deliberately not `handleTranscriptionFailure`: that sets `state = .error`, which
    /// paints the menu bar, and plays the error sound. Neither belongs here. The gesture
    /// is silent by contract — nothing on open, on choose or on cancel — and a refused
    /// paste is a *choice* the user made, not a transcription that failed.
    ///
    /// No action button either: there is nothing for the user to press. And `.transient`
    /// despite the warning icon: a refused paste is not a lost recording — the entry is
    /// still in the clipboard history — so the banner need not wait to be closed.
    private func showQuickPasteNotice(_ notice: QuickPasteNotice) {
        log.info("quick-paste toast notice=\(String(describing: notice), privacy: .public)")
        toastPresenter.show(
            content: ToastContent(message: notice.message, action: .none, style: .warning, lifetime: .transient),
            onAction: {}
        )
    }

    /// The input has delivered only exact zeros for the first 3 s of this recording (#236).
    /// Warns once and leaves the recording running: the user decides. A recording that has
    /// since stopped, been cancelled or been replaced gets nothing.
    private func warnAboutSilentInput(recordingID: UUID) {
        guard !isExiting, activeRecordingID == recordingID, state == .recording else { return }
        let snapshot = recorder.diagnosticsSnapshot()
        let deviceName = snapshot.inputDeviceName
        let hasDeviceName = !(deviceName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        log.notice("recording input delivers only zeros recordingID=\(recordingID.uuidString, privacy: .public) hasDeviceName=\(hasDeviceName, privacy: .public)")
        appendRecordingDiagnostic(
            "recording_input_digital_silence",
            recordingID: recordingID,
            recorderSnapshot: snapshot
        )
        toastPresenter.show(
            content: ToastContent(
                message: DigitalSilenceWarning.message(deviceName: deviceName),
                action: .none,
                style: .warning,
                lifetime: .transient
            ),
            onAction: {}
        )
        playSound(.error)
    }

    private func playSound(_ event: SoundPlayer.Event) {
        guard settings.soundEffectsEnabled, !isExiting else { return }
        sounds.play(event)
    }

    private func startRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingStartedAt = Date()
        recordingElapsed = 0
        recordingTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self, let started = self.recordingStartedAt else { return }
                self.recordingElapsed = Date().timeIntervalSince(started)
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingTimerTask = nil
        recordingStartedAt = nil
        recordingElapsed = 0
    }

    private func observeSettings() {
        settings.$triggerKey
            .combineLatest(settings.$triggerMode)
            .combineLatest(settings.$escapeToCancelRecording)
            .map { triggerAndMode, escapeToCancelRecording in
                HotkeyConfig(
                    trigger: triggerAndMode.0,
                    mode: triggerAndMode.1,
                    escapeToCancelRecording: escapeToCancelRecording
                )
            }
            .removeDuplicates()
            .sink { [weak self] config in
                self?.hotkey.setConfig(config)
            }
            .store(in: &cancellables)

        settings.$historyMaxEntries
            .removeDuplicates()
            .sink { [weak self] value in
                self?.history.setMaxEntries(value)
                self?.recordingKeeper.historySizeChanged(to: value)
            }
            .store(in: &cancellables)

        // The quick-paste feature used to be read once, in this initialiser. A real
        // toggle can be flipped at any moment, so the four settings are watched and the
        // activation recomputes what should be running.
        settings.$quickPasteEnabled
            .combineLatest(
                settings.$quickPasteTriggerKey,
                settings.$quickPasteHoldDuration,
                settings.$quickPasteEntryCount
            )
            .map { enabled, trigger, holdDuration, entryCount in
                QuickPasteConfiguration(
                    isEnabled: enabled,
                    trigger: trigger,
                    holdDuration: holdDuration,
                    visibleEntryCount: entryCount
                )
            }
            .removeDuplicates()
            .sink { [weak self] configuration in
                self?.quickPasteActivation.apply(configuration)
            }
            .store(in: &cancellables)
    }

    /// Wipes the clipboard history the popup shows. Surfaced as a button in Settings.
    func clearClipboardHistory() {
        clipboardHistory.clear()
    }
}
