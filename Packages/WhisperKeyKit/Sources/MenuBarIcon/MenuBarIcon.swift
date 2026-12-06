import AppKit

/// The menu bar mark: the waveform without the bracket, the same glyph the iPhone
/// app uses (#240). It is sized by its height, not its longest side: the waveform
/// is about twice as wide as it is tall, and fitting it into a square left it a
/// thin line.
public enum MenuBarIcon {
    /// The Paper app icon's two inks.
    public static let paperRed = NSColor(srgbRed: 1, green: 0x4B / 255.0, blue: 0x4B / 255.0, alpha: 1)
    public static let paperCyan = NSColor(srgbRed: 0, green: 0xB4 / 255.0, blue: 0xD8 / 255.0, alpha: 1)

    /// How far the cyan line sits from the red one, as a share of the line's height:
    /// 28 by 24 px against a waveform about 487 px tall in the 1024 px Paper icon.
    static let paperOffset = NSSize(width: 28.0 / 487.0, height: 24.0 / 487.0)

    /// The glyph `height` points tall, its width following the glyph's aspect, as a
    /// template image the menu bar tints for light, dark and highlighted states.
    public static func template(from glyph: NSImage, height: CGFloat) -> NSImage {
        let image = (glyph.copy() as? NSImage) ?? glyph
        image.size = scaledSize(of: glyph.size, height: height)
        image.isTemplate = true
        return image
    }

    /// Two copies of the glyph offset like the Paper app icon, red low left and cyan
    /// high right, multiplied where they cross. `height` includes the offset. Not a
    /// template, so it keeps its colours on any menu bar and when highlighted.
    public static func paper(from glyph: NSImage, height: CGFloat) -> NSImage {
        let lineHeight = height / (1 + paperOffset.height)
        let lineSize = scaledSize(of: glyph.size, height: lineHeight)
        let offset = NSSize(width: lineHeight * paperOffset.width, height: lineHeight * paperOffset.height)
        let size = NSSize(width: lineSize.width + offset.width, height: height)

        let red = tinted(glyph, with: paperRed)
        let cyan = tinted(glyph, with: paperCyan)
        let image = NSImage(size: size, flipped: false) { _ in
            red.draw(in: NSRect(origin: .zero, size: lineSize))
            cyan.draw(
                in: NSRect(origin: NSPoint(x: offset.width, y: offset.height), size: lineSize),
                from: .zero,
                operation: .multiply,
                fraction: 1
            )
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The image's shape filled with `color`, resolved each time it is drawn, so a
    /// dynamic colour follows the appearance it is drawn in.
    public static func tinted(_ image: NSImage, with color: NSColor) -> NSImage {
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.isTemplate = false
        return tinted
    }

    static func scaledSize(of size: NSSize, height: CGFloat) -> NSSize {
        guard size.height > 0 else { return .zero }
        return NSSize(width: size.width * height / size.height, height: height)
    }
}
