import AppKit
import CoreGraphics
import XCTest
@testable import ThemeKit

/// Where the hint bubble opens (#220): at the pointer, as a tooltip does, inside the
/// screen. Screen coordinates, y up; the screen here is 1000 × 800 from the origin.
@MainActor
final class HintBubblePlacementTests: XCTestCase {
    private let size = CGSize(width: 200, height: 40)
    private let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)

    private func origin(_ pointer: CGPoint, screen: CGRect?) -> CGPoint {
        ThemedHintBubbleWindow.origin(of: size, pointer: pointer, below: 16, beside: 4, within: screen)
    }

    /// The top-left corner 16 under the hotspot and 4 to its right.
    func testItOpensUnderAndRightOfThePointer() {
        XCTAssertEqual(origin(CGPoint(x: 500, y: 500), screen: screen), CGPoint(x: 504, y: 444))
    }

    func testItMovesLeftAtTheScreensRightEdge() {
        XCTAssertEqual(origin(CGPoint(x: 950, y: 500), screen: screen), CGPoint(x: 800, y: 444))
    }

    /// A screen that starts right of the pointer's x, as a second display can.
    func testItMovesRightAtTheScreensLeftEdge() {
        let second = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        XCTAssertEqual(origin(CGPoint(x: 990, y: 500), screen: second), CGPoint(x: 1000, y: 444))
    }

    /// No room under the pointer: the bubble's bottom 4 above the hotspot.
    func testItOpensAboveThePointerAtTheScreensBottom() {
        XCTAssertEqual(origin(CGPoint(x: 500, y: 30), screen: screen), CGPoint(x: 504, y: 34))
    }

    /// A screen too short for either side: kept under its top edge.
    func testItStaysUnderTheScreensTop() {
        let short = CGRect(x: 0, y: 0, width: 1000, height: 60)
        XCTAssertEqual(origin(CGPoint(x: 500, y: 30), screen: short), CGPoint(x: 504, y: 20))
    }

    /// No screen known: the plain offset from the pointer.
    func testWithoutAScreenItIsThePlainOffset() {
        XCTAssertEqual(origin(CGPoint(x: 5000, y: -100), screen: nil), CGPoint(x: 5004, y: -156))
    }

    /// The bubble keeps the frame it opened with (#238). The hosting controller's default
    /// sizing options grew the panel after it was shown (75 x 26 became 75 x 152) with
    /// the top edge kept, and the card, centred in the taller panel, landed below the
    /// pointer by half the growth.
    func testTheBubbleKeepsTheFrameItOpenedWith() throws {
        let parent = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 20, y: 20, width: 16, height: 16))
        parent.contentView?.addSubview(anchor)
        parent.orderFront(nil)
        defer {
            ThemedHintBubbleWindow.shared.hide()
            parent.close()
        }

        let hint = String(repeating: "A hint long enough to wrap onto several lines. ", count: 6)
        ThemedHintBubbleWindow.shared.show(AttributedString(hint), tokens: .midnight, under: anchor)
        let opened = try XCTUnwrap(ThemedHintBubbleWindow.shared.panel).frame

        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        XCTAssertEqual(ThemedHintBubbleWindow.shared.panel?.frame, opened)
    }
}
