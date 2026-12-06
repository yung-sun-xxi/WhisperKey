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

    /// Renders the image at 2x into a bitmap so its pixels can be inspected.
    private func render(_ image: NSImage) -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((image.size.width * scale).rounded(.up)),
            pixelsHigh: Int((image.size.height * scale).rounded(.up)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private func opaqueColors(in rep: NSBitmapImageRep) -> [NSColor] {
        var colors: [NSColor] = []
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                if let color = rep.colorAt(x: x, y: y), color.alphaComponent > 0.9 {
                    colors.append(color)
                }
            }
        }
        return colors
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

    // MARK: - Paper

    func testPaperIsNotATemplate() {
        let icon = MenuBarIcon.paper(from: makeGlyph(), height: 16)
        XCTAssertFalse(icon.isTemplate, "a template image would lose the two colours")
    }

    func testPaperFitsTheHeightWithItsOffsetIncluded() {
        let icon = MenuBarIcon.paper(from: makeGlyph(), height: 16)
        XCTAssertEqual(icon.size.height, 16, accuracy: 0.001)
        XCTAssertGreaterThan(icon.size.width, 30, "two offset lines at 16 pt are wider than one at 15 pt")
        XCTAssertLessThan(icon.size.width, 34)
    }

    func testPaperDrawsRedCyanAndTheirMultipliedOverlap() {
        // Drawn large: at 16 pt the lines sit about a point apart, too few pixels to
        // tell the inks apart reliably, and the colours do not depend on the size.
        let colors = opaqueColors(in: render(MenuBarIcon.paper(from: makeGlyph(), height: 64)))
        let red = colors.filter { $0.redComponent > 0.9 && $0.greenComponent < 0.4 && $0.blueComponent < 0.4 }
        let cyan = colors.filter { $0.redComponent < 0.1 && $0.greenComponent > 0.6 && $0.blueComponent > 0.75 }
        // Multiply of #ff4b4b and #00b4d8 is #003540: dark, with no red left.
        let overlap = colors.filter { $0.redComponent < 0.1 && $0.greenComponent < 0.3 && $0.blueComponent < 0.35 }
        XCTAssertGreaterThan(red.count, 20, "no red line")
        XCTAssertGreaterThan(cyan.count, 20, "no cyan line")
        XCTAssertGreaterThan(overlap.count, 20, "no multiplied overlap where the lines cross")
    }

    // MARK: - Tint

    func testTintedKeepsTheShapeAndTakesTheColour() {
        let rep = render(MenuBarIcon.tinted(makeGlyph(), with: .systemGreen))
        let colors = opaqueColors(in: rep)
        XCTAssertGreaterThan(colors.count, 20)
        XCTAssertLessThan(colors.count, rep.pixelsWide * rep.pixelsHigh / 2, "the colour spilled past the glyph")
        XCTAssertTrue(colors.allSatisfy { $0.greenComponent > $0.redComponent }, "a pixel kept the glyph's black")
    }
}
