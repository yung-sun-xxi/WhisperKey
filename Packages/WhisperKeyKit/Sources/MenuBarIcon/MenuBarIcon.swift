import AppKit

/// The menu bar mark: the waveform without the bracket, the same glyph the iPhone
/// app uses (#240). It is sized by its height, not its longest side: the waveform
/// is about twice as wide as it is tall, and fitting it into a square left it a
/// thin line.
public enum MenuBarIcon {
    /// The glyph `height` points tall, its width following the glyph's aspect, as a
    /// template image the menu bar tints for light, dark and highlighted states.
    public static func template(from glyph: NSImage, height: CGFloat) -> NSImage {
        let image = (glyph.copy() as? NSImage) ?? glyph
        image.size = scaledSize(of: glyph.size, height: height)
        image.isTemplate = true
        return image
    }

    static func scaledSize(of size: NSSize, height: CGFloat) -> NSSize {
        guard size.height > 0 else { return .zero }
        return NSSize(width: size.width * height / size.height, height: height)
    }
}
