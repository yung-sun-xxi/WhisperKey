// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WhisperKeyKit",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "WhisperKeyKit", targets: ["WhisperKeyKit"]),
        .library(name: "HotkeyEngine", targets: ["HotkeyEngine"]),
        .library(name: "AudioRecorder", targets: ["AudioRecorder"]),
        .library(name: "AudioEncoder", targets: ["AudioEncoder"]),
        .library(name: "TranscriptionProvider", targets: ["TranscriptionProvider"]),
        .library(name: "PasteEngine", targets: ["PasteEngine"]),
        .library(name: "HistoryStore", targets: ["HistoryStore"]),
        .library(name: "ClipboardHistoryStore", targets: ["ClipboardHistoryStore"]),
        .library(name: "QuickPaste", targets: ["QuickPaste"]),
        .library(name: "KeychainStore", targets: ["KeychainStore"]),
        .library(name: "SettingsStore", targets: ["SettingsStore"]),
        .library(name: "UsageStatsStore", targets: ["UsageStatsStore"]),
        .library(name: "ErrorToast", targets: ["ErrorToast"]),
        .library(name: "LoginItem", targets: ["LoginItem"]),
        .library(name: "SingleInstance", targets: ["SingleInstance"]),
        .library(name: "ThemeKit", targets: ["ThemeKit"]),
        .library(name: "PermissionControl", targets: ["PermissionControl"]),
        .library(name: "RecordingRecovery", targets: ["RecordingRecovery"]),
        .library(name: "MenuBarIcon", targets: ["MenuBarIcon"]),
        .library(name: "LogPrivacy", targets: ["LogPrivacy"]),
    ],
    targets: [
        .target(name: "HotkeyEngine"),
        // What a public log line may say about an error: its type and case, or its
        // domain and code, never its text (#246).
        .target(name: "LogPrivacy"),
        .target(name: "AudioRecorder", dependencies: ["LogPrivacy"]),
        .target(name: "AudioEncoder", dependencies: ["AudioRecorder"]),
        .target(name: "TranscriptionProvider", dependencies: ["AudioEncoder"]),
        .target(name: "PasteEngine", dependencies: ["ClipboardHistoryStore"]),
        .target(name: "SharedJSONFile"),
        .target(name: "HistoryStore", dependencies: ["SharedJSONFile"]),
        .target(name: "ClipboardHistoryStore", dependencies: ["SharedJSONFile"]),
        .target(name: "QuickPaste", dependencies: ["HotkeyEngine", "ClipboardHistoryStore", "PasteEngine"]),
        .target(name: "KeychainStore"),
        .target(name: "SettingsStore", dependencies: ["HotkeyEngine", "KeychainStore", "QuickPaste", "TranscriptionProvider", "UsageStatsStore"]),
        .target(name: "UsageStatsStore", dependencies: ["SharedJSONFile"]),
        .target(name: "ErrorToast", dependencies: ["TranscriptionProvider"]),
        .target(name: "LoginItem"),
        .target(name: "SingleInstance"),
        // What the Settings Permissions tab shows and how Revoke resets a permission
        // through tccutil, behind a command runner the tests replace (#225).
        .target(name: "PermissionControl"),
        // Keeps a recording when the app quits, is killed or crashes before its history row
        // exists: the recovery file, its ownership, the launch recovery and the exit (#233).
        .target(name: "RecordingRecovery", dependencies: ["AudioRecorder", "AudioEncoder", "HistoryStore"]),
        // The look of each theme as values, and their delivery to every hosting root (#160).
        // QuickPaste directly: ThemeKit builds the quick paste geometry from the tokens (#166).
        .target(name: "ThemeKit", dependencies: ["SettingsStore", "QuickPaste"]),
        // Marks the Debug build (WhisperKey Dev) with a D. The whole module is compiled
        // only under DEBUG, so a Release build carries none of it (#149).
        .target(name: "DevBuildMarker"),
        // The menu bar waveform, sized by its height (#240).
        .target(name: "MenuBarIcon"),
        // Appends through the real stores from a separate process, so a test can run two
        // copies at once and prove the file lock holds across processes (#140).
        .executableTarget(
            name: "SharedStoreProbe",
            dependencies: ["UsageStatsStore", "HistoryStore", "ClipboardHistoryStore", "RecordingRecovery"]
        ),
        .target(
            name: "WhisperKeyKit",
            dependencies: [
                "HotkeyEngine",
                "AudioRecorder",
                "AudioEncoder",
                "TranscriptionProvider",
                "PasteEngine",
                "HistoryStore",
                "ClipboardHistoryStore",
                "QuickPaste",
                "KeychainStore",
                "SettingsStore",
                "UsageStatsStore",
                "ErrorToast",
                "LoginItem",
                "SingleInstance",
                "DevBuildMarker",
                "ThemeKit",
                "PermissionControl",
                "RecordingRecovery",
                "MenuBarIcon",
                "LogPrivacy",
            ]
        ),

        .testTarget(name: "SharedJSONFileTests", dependencies: ["SharedJSONFile", "SharedStoreProbe"]),
        .testTarget(name: "HotkeyEngineTests", dependencies: ["HotkeyEngine"]),
        .testTarget(name: "AudioRecorderTests", dependencies: ["AudioRecorder"]),
        .testTarget(name: "AudioEncoderTests", dependencies: ["AudioEncoder"]),
        .testTarget(name: "TranscriptionProviderTests", dependencies: ["TranscriptionProvider"]),
        .testTarget(name: "PasteEngineTests", dependencies: ["PasteEngine", "ClipboardHistoryStore"]),
        .testTarget(name: "HistoryStoreTests", dependencies: ["HistoryStore"]),
        .testTarget(name: "ClipboardHistoryStoreTests", dependencies: ["ClipboardHistoryStore"]),
        .testTarget(name: "QuickPasteTests", dependencies: ["QuickPaste", "ClipboardHistoryStore", "HotkeyEngine", "PasteEngine"]),
        .testTarget(name: "KeychainStoreTests", dependencies: ["KeychainStore"]),
        .testTarget(name: "SettingsStoreTests", dependencies: ["SettingsStore", "QuickPaste"]),
        .testTarget(name: "UsageStatsStoreTests", dependencies: ["UsageStatsStore", "TranscriptionProvider", "HistoryStore"]),
        .testTarget(name: "ErrorToastTests", dependencies: ["ErrorToast", "TranscriptionProvider"]),
        .testTarget(name: "LoginItemTests", dependencies: ["LoginItem"]),
        .testTarget(name: "SingleInstanceTests", dependencies: ["SingleInstance"]),
        .testTarget(name: "DevBuildMarkerTests", dependencies: ["DevBuildMarker"]),
        .testTarget(name: "MenuBarIconTests", dependencies: ["MenuBarIcon"]),
        .testTarget(name: "LogPrivacyTests", dependencies: ["LogPrivacy"]),
        .testTarget(name: "PermissionControlTests", dependencies: ["PermissionControl"]),
        .testTarget(
            name: "RecordingRecoveryTests",
            dependencies: ["RecordingRecovery", "AudioRecorder", "AudioEncoder", "HistoryStore", "SharedStoreProbe"]
        ),
        .testTarget(name: "ThemeKitTests", dependencies: ["ThemeKit", "SettingsStore", "KeychainStore", "QuickPaste"]),
    ]
)
