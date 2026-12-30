import AppKit
import XCTest

/// The one way a test gets a real pasteboard: a named one, never `NSPasteboard.general`.
///
/// macOS runs the pasteboard service only in a desktop session, and CI has none (#268).
/// There the test is skipped, but only when `WHISPERKEY_ALLOW_NO_PASTEBOARD` is `1`, which
/// `scripts/verify.sh` sets on CI alone. Anywhere else a missing service fails the test.
enum NamedTestPasteboard {
    static let allowMissingVariable = "WHISPERKEY_ALLOW_NO_PASTEBOARD"

    /// `scripts/verify.sh` looks for this exact text: a skip for any other reason is a failure.
    static let skipReason = "no pasteboard service (#268)"

    /// Call it from `setUp` or the test itself; the caller releases the board.
    static func make(
        _ prefix: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSPasteboard {
        if let board = pasteboard(named: "\(prefix)-\(UUID().uuidString)") { return board }
        if ProcessInfo.processInfo.environment[allowMissingVariable] == "1" {
            throw XCTSkip(skipReason, file: file, line: line)
        }
        throw MissingService()
    }

    /// `NSPasteboard(name:)` is imported as never nil, so the compiler may drop a nil check
    /// on its result. This sends the same message through the Objective-C runtime, whose
    /// result is optional in Swift too.
    private static func pasteboard(named name: String) -> NSPasteboard? {
        let result: Unmanaged<AnyObject>? = NSPasteboard.perform(
            NSSelectorFromString("pasteboardWithName:"),
            with: name as NSString
        )
        return result?.takeUnretainedValue() as? NSPasteboard
    }

    /// XCTest prints the description in the failure and the localized one below it.
    private struct MissingService: LocalizedError, CustomStringConvertible {
        var errorDescription: String? { description }
        var description: String {
            "macOS gave no pasteboard: its service runs only in a desktop session. "
                + "Run the tests from one, or set \(allowMissingVariable)=1 to skip them."
        }
    }
}
