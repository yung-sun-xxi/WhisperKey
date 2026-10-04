import XCTest
import HotkeyEngine
@testable import SettingsStore

final class KeyReferenceTests: XCTestCase {
    func testTapModeWithDefaultsShowsTriggerEscapeAndNoPopupRow() {
        let lines = KeyReference.lines(
            trigger: .rightOption,
            mode: .tap,
            escapeCancels: true,
            quickPasteEnabled: false,
            quickPasteTrigger: .rightCommand
        )

        XCTAssertEqual(lines.count, 2)

        XCTAssertEqual(lines[0].symbol, "⌥")
        XCTAssertEqual(lines[0].name, "Option")
        XCTAssertEqual(lines[0].location, "right of the spacebar")
        XCTAssertEqual(lines[0].action, "tap: start recording · tap again: transcribe")

        XCTAssertEqual(lines[1].symbol, "Esc")
        XCTAssertEqual(lines[1].name, "Escape")
        XCTAssertEqual(lines[1].location, "top-left corner")
        XCTAssertEqual(lines[1].action, "scrap the take while recording")
    }

    func testHoldModeDescribesHoldAndRelease() {
        let lines = KeyReference.lines(
            trigger: .rightOption,
            mode: .hold,
            escapeCancels: true,
            quickPasteEnabled: false,
            quickPasteTrigger: .rightCommand
        )

        XCTAssertEqual(lines[0].action, "hold: record · release: transcribe")
    }

    func testEnabledPopupAddsItsOwnKeyRow() {
        let lines = KeyReference.lines(
            trigger: .rightOption,
            mode: .tap,
            escapeCancels: true,
            quickPasteEnabled: true,
            quickPasteTrigger: .rightCommand
        )

        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[2].symbol, "⌘")
        XCTAssertEqual(lines[2].name, "Command")
        XCTAssertEqual(lines[2].action, "hold: recent clips · aim, release: paste")
    }

    func testDisabledPopupOmitsThePopupRow() {
        let lines = KeyReference.lines(
            trigger: .rightOption,
            mode: .tap,
            escapeCancels: true,
            quickPasteEnabled: false,
            quickPasteTrigger: .rightCommand
        )

        XCTAssertFalse(lines.contains { $0.action.contains("clips") })
    }

    func testEscRowIsOmittedWhenEscDoesNotCancel() {
        let lines = KeyReference.lines(
            trigger: .rightOption,
            mode: .tap,
            escapeCancels: false,
            quickPasteEnabled: false,
            quickPasteTrigger: .rightCommand
        )

        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].symbol, "⌥")
    }

    func testTriggerKeySubstitutionCarriesThroughSymbolAndName() {
        let shiftLines = KeyReference.lines(
            trigger: .rightShift,
            mode: .tap,
            escapeCancels: false,
            quickPasteEnabled: false,
            quickPasteTrigger: .rightCommand
        )
        XCTAssertEqual(shiftLines[0].symbol, "⇧")
        XCTAssertEqual(shiftLines[0].name, "Shift")

        let commandLines = KeyReference.lines(
            trigger: .rightCommand,
            mode: .tap,
            escapeCancels: false,
            quickPasteEnabled: false,
            quickPasteTrigger: .rightOption
        )
        XCTAssertEqual(commandLines[0].symbol, "⌘")
        XCTAssertEqual(commandLines[0].name, "Command")
    }

    func testRowsAreUniqueSoForEachRendersEveryRow() {
        let lines = KeyReference.lines(
            trigger: .rightOption,
            mode: .tap,
            escapeCancels: true,
            quickPasteEnabled: true,
            quickPasteTrigger: .rightCommand
        )

        XCTAssertEqual(Set(lines.map(\.id)).count, lines.count)
    }
}