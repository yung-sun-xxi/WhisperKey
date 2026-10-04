import Foundation
import HotkeyEngine

/// The popover's key reference, generated from the settings so the help always describes
/// the configuration it is shown with — trigger key, trigger mode, Esc cancellation and
/// the quick-paste popup included or absent.
public enum KeyReference {

    /// One row of the reference: the symbol as it appears on the keycap, the key's name,
    /// where the key sits, and what the current settings make it do.
    public struct Line: Equatable, Sendable, Identifiable {
        public let symbol: String
        public let name: String
        public let location: String
        public let action: String

        public var id: String { "\(symbol)-\(name)-\(action)" }
    }

    public static func lines(
        trigger: TriggerKey,
        mode: TriggerMode,
        escapeCancels: Bool,
        quickPasteEnabled: Bool,
        quickPasteTrigger: TriggerKey
    ) -> [Line] {
        var lines = [Line(
            symbol: symbol(for: trigger),
            name: name(for: trigger),
            location: "right of the spacebar",
            action: dictationAction(for: mode)
        )]
        if escapeCancels {
            lines.append(Line(
                symbol: "Esc",
                name: "Escape",
                location: "top-left corner",
                action: "scrap the take while recording"
            ))
        }
        if quickPasteEnabled {
            lines.append(Line(
                symbol: symbol(for: quickPasteTrigger),
                name: name(for: quickPasteTrigger),
                location: "right of the spacebar",
                action: "hold: recent clips · aim, release: paste"
            ))
        }
        return lines
    }

    private static func symbol(for key: TriggerKey) -> String {
        switch key {
        case .rightOption: return "⌥"
        case .rightCommand: return "⌘"
        case .rightShift: return "⇧"
        }
    }

    private static func name(for key: TriggerKey) -> String {
        switch key {
        case .rightOption: return "Option"
        case .rightCommand: return "Command"
        case .rightShift: return "Shift"
        }
    }

    private static func dictationAction(for mode: TriggerMode) -> String {
        switch mode {
        case .tap: return "tap: start recording · tap again: transcribe"
        case .hold: return "hold: record · release: transcribe"
        }
    }
}