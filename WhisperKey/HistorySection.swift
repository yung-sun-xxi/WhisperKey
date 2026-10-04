import AppKit
import SwiftUI
import HistoryStore

@MainActor
enum ClearHistoryConfirmation {
    static func present(from ownerWindow: NSWindow?, onClear: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Clear all transcription history?"
        alert.informativeText = "This permanently removes all stored transcriptions from this device"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Clear history")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        alert.buttons.first?.keyEquivalent = "\r"
        alert.buttons.dropFirst().first?.keyEquivalent = "\u{1b}"

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            onClear()
        }

        let resolvedOwnerWindow = ownerWindow ?? NSApp.keyWindow
        if let resolvedOwnerWindow, !resolvedOwnerWindow.styleMask.contains(.borderless) {
            alert.beginSheetModal(for: resolvedOwnerWindow) { response in
                Task { @MainActor in
                    handleResponse(response)
                }
            }
        } else {
            handleResponse(alert.runModal())
        }
    }
}

struct WindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            onResolve(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onResolve(nsView.window)
        }
    }
}
