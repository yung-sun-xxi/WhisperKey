import AppKit
import XCTest
@testable import MenuBarIcon

final class MenuBarIconTests: XCTestCase {

    /// Stands in for the waveform asset, which lives in the app's catalog: a black
    /// diagonal band on a 30x15 pt clear canvas, aspect 2:1, deliberately not a template.
    private func makeGlyph() -> NSImage {
        let image = NSImage(size: NSSize(width: 30, height: 15), flipped: false) { rect in
            NSColor.black.setFill()
            let band = NSBezierPath()
            band.move(to: NSPoint(x: 0, y: 0))
            band.line(to: NSPoint(x: 6, y: 0))
            band.line(to: NSPoint(x: rect.maxX, y: rect.maxY - 3))
            band.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
            band.line(to: NSPoint(x: rect.maxX - 6, y: rect.maxY))
            band.line(to: NSPoint(x: 0, y: 3))
            band.close()
            band.fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: - Template

    func testTemplateIsSizedByHeightKeepingTheAspect() {
        let icon = MenuBarIcon.template(from: makeGlyph(), height: 16)
        XCTAssertEqual(icon.size.height, 16, accuracy: 0.001)
        XCTAssertEqual(icon.size.width, 32, accuracy: 0.001)
    }

    func testTemplateIsATemplateImage() {
        let icon = MenuBarIcon.template(from: makeGlyph(), height: 16)
        XCTAssertTrue(icon.isTemplate, "a non-template image ignores light and dark menu bars")
    }

    func testTemplateLeavesTheGlyphUntouched() {
        let glyph = makeGlyph()
        _ = MenuBarIcon.template(from: glyph, height: 16)
        XCTAssertEqual(glyph.size, NSSize(width: 30, height: 15), "the shared asset must not be resized")
    }
}
