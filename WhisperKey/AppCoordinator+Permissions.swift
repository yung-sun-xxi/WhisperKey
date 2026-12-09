import ApplicationServices
import AppKit
import AVFoundation
import CoreGraphics
import HotkeyEngine
import LogPrivacy
import PermissionControl
import QuickPaste
import SettingsStore
import os

extension AppCoordinator {
    static let microphoneSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
    static let accessibilitySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    static let automationSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
    nonisolated private static let appleMusicBundleIdentifier = "com.apple.Music"
    private static let permissionLog = Logger(subsystem: "WhisperKey", category: "Permissions")
    private static let pendingPermissionPollInterval: UInt64 = 1_000_000_000
    private static let grantedPermissionPollInterval: UInt64 = 5_000_000_000

    func refreshPermissions(forceOnboarding: Bool = false) {
        apply(PermissionState.current(), forceOnboarding: forceOnboarding)
    }

    func refreshPermissionsOffMainThread(forceOnboarding: Bool = false) async {
        let snapshot = await PermissionState.currentDetached()
        apply(snapshot, forceOnboarding: forceOnboarding)
    }

    private func apply(_ snapshot: PermissionState, forceOnboarding: Bool) {
        guard forceOnboarding || !hasAppliedPermissionSnapshot || snapshot != permissions else { return }

        hasAppliedPermissionSnapshot = true
        permissions = snapshot

        if snapshot.allGranted {
            setPermissionWindowZOrder(.aboveOrdinaryApps)
        }

        synchronizeHotkey(with: snapshot)
        synchronizePermissionDrivenState(with: snapshot)
        onboardingWindowController?.sync(
            with: snapshot,
            forceShow: forceOnboarding && !shouldSuppressPermissionOnboardingForWelcome,
            zOrderState: permissionWindowZOrderState
        )

        // At launch, and whenever the permissions become granted.
        if snapshot.allGranted {
            prewarmRecorder()
        }
    }

    func requestMicrophonePermission() {
        closeTransientWindowsBeforeExternalPermissionUI()
        refreshPermissions(forceOnboarding: true)
        Task { await requestMicrophonePermissionAsync() }
    }

    func openMicrophoneSettings() {
        closeTransientWindowsBeforeExternalPermissionUI()
        refreshPermissions(forceOnboarding: true)
        setPermissionWindowZOrder(.yieldingToSystemSettings)
        openSystemSettings(Self.microphoneSettingsURL)
        refreshPermissions()
    }

    func openAccessibilitySettings() {
        closeTransientWindowsBeforeExternalPermissionUI()
        refreshPermissions(forceOnboarding: true)
        Task { await requestAccessibilityPermissionAndOpenSettings() }
    }

    func openAutomationSettings() {
        closeTransientWindowsBeforeExternalPermissionUI()
        openSystemSettings(Self.automationSettingsURL)
    }

    /// Resets one permission of this app (its own bundle identifier, so the dev and the
    /// release app each revoke only their own) with `tccutil`, then reads the permissions
    /// again. Nil when the reset went through.
    func revokePermission(_ kind: PermissionKind) async -> PermissionRevokeError? {
        let result = await PermissionRevoker().revoke(kind, bundleIdentifier: Bundle.main.bundleIdentifier)
        await refreshPermissionsOffMainThread()

        switch result {
        case .success:
            Self.permissionLog.notice("revoked \(kind.tccService, privacy: .public)")
            if kind.revokeRestartsApp {
                restartOnPermissionsTab()
            }
            return nil
        case .failure(let error):
            Self.permissionLog.error("revoke \(kind.tccService, privacy: .public) failed: \(LogSafe.name(of: error), privacy: .public)")
            return error
        }
    }

    /// Quits and starts again with Settings on the Permissions tab, so the new process
    /// reads the permission macOS now holds (#225). If the helper cannot start, the app
    /// stays up and the row shows the stale status until the next launch.
    private func restartOnPermissionsTab() {
        let process = Process()
        process.executableURL = RelaunchCommand.executable
        process.arguments = RelaunchCommand.arguments(
            bundlePath: Bundle.main.bundlePath,
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            settingsTab: SettingsWindowController.permissionsTabIdentifier
        )
        do {
            try process.run()
        } catch {
            Self.permissionLog.error("restart helper failed to start: \(LogSafe.name(of: error), privacy: .public)")
            return
        }
        Self.permissionLog.notice("restarting after a revoke")
        AppTermination.request()
    }

    /// After a restart from the Permissions tab, opens Settings on the pane the launch
    /// argument names. Without the argument, does nothing.
    func openSettingsTabRequestedAtLaunch() {
        guard let tab = UserDefaults.standard.string(forKey: RelaunchCommand.openSettingsTabArgument),
              !tab.isEmpty else { return }
        openSettingsWindow()
        SettingsWindowController.selectTab(identifier: tab)
    }

    /// Whether this app may send Apple Events to Apple Music, asked without a prompt and
    /// off the main thread. macOS answers only while Music is running; otherwise the
    /// status is unknown.
    nonisolated static func appleMusicAutomationStatus() async -> PermissionStatus {
        await Task.detached(priority: .utility) {
            let target = NSAppleEventDescriptor(bundleIdentifier: AppCoordinator.appleMusicBundleIdentifier)
            let result = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false)
            return PermissionStatus.automation(result)
        }.value
    }

    func observeWorkspaceActivation() {
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedProcessID = activatedApplication?.processIdentifier
            let activatedBundleIdentifier = activatedApplication?.bundleIdentifier
            Task { @MainActor [weak self] in
                self?.handleWorkspaceActivation(
                    bundleIdentifier: activatedBundleIdentifier,
                    processIdentifier: activatedProcessID
                )
            }
        }
    }

    func startPermissionPolling() {
        permissionPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = self?.permissions.allGranted == true
                    ? Self.grantedPermissionPollInterval
                    : Self.pendingPermissionPollInterval
                try? await Task.sleep(nanoseconds: interval)
                await self?.refreshPermissionsOffMainThread()
            }
        }
    }

    private func handleWorkspaceActivation(bundleIdentifier: String?, processIdentifier: pid_t?) {
        let whisperKeyBecameActive = processIdentifier == ProcessInfo.processInfo.processIdentifier

        if permissionWindowZOrderState == .yieldingToSystemSettings,
           !Self.isSystemSettingsBundleIdentifier(bundleIdentifier) {
            restorePermissionWindowAboveOrdinaryApps()
            return
        }

        refreshPermissions(forceOnboarding: whisperKeyBecameActive)
    }

    private static func isSystemSettingsBundleIdentifier(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier == "com.apple.systempreferences"
            || bundleIdentifier == "com.apple.SystemSettings"
    }

    private func setPermissionWindowZOrder(
        _ state: PermissionWindowZOrderState,
        bringToFront: Bool = false
    ) {
        permissionWindowZOrderState = state
        onboardingWindowController?.applyZOrder(state, bringToFront: bringToFront)
    }

    private func closeTransientWindowsBeforeExternalPermissionUI() {
        closeMenuBarPopoverHandler?()
        SettingsWindowController.hide()
    }

    private func restorePermissionWindowAboveOrdinaryApps() {
        setPermissionWindowZOrder(.aboveOrdinaryApps, bringToFront: true)
        refreshPermissions(forceOnboarding: true)
    }

    private func requestMicrophonePermissionAsync() async {
        let log = Self.permissionLog
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        log.info("microphone authorizationStatus before onboarding request: \(status.rawValue, privacy: .public)")

        switch status {
        case .authorized:
            refreshPermissions()
            return
        case .notDetermined:
            await requestMicrophoneWithRegularPolicy(log: log)
        case .denied, .restricted:
            openMicrophoneSettings()
        @unknown default:
            openMicrophoneSettings()
        }

        refreshPermissions(forceOnboarding: true)
    }

    private func requestMicrophoneWithRegularPolicy(log: Logger) async {
        let previousPolicy = NSApp.activationPolicy()
        log.info("temporarily switching activation policy from \(previousPolicy.rawValue, privacy: .public) to regular for mic prompt")

        setPermissionWindowZOrder(.yieldingToMicrophonePrompt)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        log.info("microphone requestAccess returned: \(granted, privacy: .public)")

        NSApp.setActivationPolicy(previousPolicy)
        restorePermissionWindowAboveOrdinaryApps()
    }

    private func requestAccessibilityPermissionAndOpenSettings() async {
        let previousPolicy = NSApp.activationPolicy()
        Self.permissionLog.info("temporarily switching activation policy from \(previousPolicy.rawValue, privacy: .public) to regular for Accessibility prompt")

        setPermissionWindowZOrder(.yieldingToAccessibilityPrompt)
        NSApp.setActivationPolicy(.regular)

        requestAccessibilityRegistration()
        provokeAccessibilityRegistrationViaEventTap()

        try? await Task.sleep(nanoseconds: 250_000_000)
        setPermissionWindowZOrder(.yieldingToSystemSettings)
        openSystemSettings(Self.accessibilitySettingsURL)

        try? await Task.sleep(nanoseconds: 750_000_000)
        NSApp.setActivationPolicy(previousPolicy)
        refreshPermissions(forceOnboarding: true)
    }

    private func openSystemSettings(_ url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true

        NSWorkspace.shared.open(url, configuration: configuration) { _, _ in
            Task { @MainActor in
                NSWorkspace.shared.runningApplications
                    .first { Self.isSystemSettingsBundleIdentifier($0.bundleIdentifier) }?
                    .activate(options: [.activateAllWindows])
            }
        }
    }

    private func requestAccessibilityRegistration() {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false
        ] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        Self.permissionLog.info("AXIsProcessTrustedWithOptions returned \(trusted, privacy: .public)")
    }

    private func provokeAccessibilityRegistrationViaEventTap() {
        let mask: CGEventMask = 1 << CGEventType.keyDown.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
            userInfo: nil
        ) else {
            Self.permissionLog.info("probe CGEventTap was not created before Accessibility trust")
            return
        }

        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        Self.permissionLog.info("probe CGEventTap was created")
    }

    private func synchronizeHotkey(with snapshot: PermissionState) {
        // Told unconditionally, ahead of the guards below: the quick-paste event tap
        // depends on the permission *and* on the feature's own toggle, and only the
        // activation knows both.
        quickPasteActivation.setAccessibilityGranted(snapshot.accessibilityGranted)

        guard snapshot.accessibilityGranted else {
            hotkey.stop()
            hotkeyStarted = false
            return
        }

        guard !hotkeyStarted else { return }
        hotkeyStarted = hotkey.start()
        if !hotkeyStarted {
            Logger(subsystem: "WhisperKey", category: "Permissions")
                .error("CGEventTap could not be created even though Accessibility is trusted")
        }
    }

    private func synchronizePermissionDrivenState(with snapshot: PermissionState) {
        guard state != .starting, state != .recording, state != .transcribing else { return }

        if !snapshot.accessibilityGranted || !hotkeyStarted {
            updateState(.accessibilityDenied)
        } else if !snapshot.microphoneGranted {
            updateState(.microphoneDenied)
        } else if state == .accessibilityDenied || state == .microphoneDenied {
            updateState(.idle)
            setEngineAppState(.idle)
        }
    }
}
