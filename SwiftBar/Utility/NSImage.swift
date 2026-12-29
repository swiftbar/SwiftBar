import Cocoa

extension NSImage {
    static func createImage(from base64: String?, isTemplate: Bool) -> NSImage? {
        guard let base64, let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
        let image = NSImage(data: data)
        image?.isTemplate = isTemplate
        return image
    }

    private static let maximumResizeDimension: CGFloat = 2048

    /// Drawing into an image that rounds to zero pixels raises an exception,
    /// and an oversized one exhausts memory.
    static func canResize(toWidth width: CGFloat, height: CGFloat) -> Bool {
        [width, height].allSatisfy { $0.isFinite && $0 >= 1 && $0 <= maximumResizeDimension }
    }

    func resizedCopy(w: CGFloat, h: CGFloat) -> NSImage {
        guard Self.canResize(toWidth: w, height: h) else { return self }
        let destSize = NSMakeSize(w, h)
        let newImage = NSImage(size: destSize)

        newImage.lockFocus()

        draw(in: NSRect(origin: .zero, size: destSize),
             from: NSRect(origin: .zero, size: size),
             operation: .copy,
             fraction: CGFloat(1))

        newImage.unlockFocus()

        guard let data = newImage.tiffRepresentation,
              let result = NSImage(data: data)
        else { return NSImage() }
        result.isTemplate = isTemplate
        return result
    }

    func tintedImage(color: NSColor?) -> NSImage {
        guard isTemplate else { return self }
        guard let color, let newImage = copy() as? NSImage else { return self }

        newImage.lockFocus()

        color.set()

        let imageRect = NSRect(origin: .zero, size: newImage.size)
        imageRect.fill(using: .sourceAtop)

        newImage.unlockFocus()
        newImage.isTemplate = false

        return newImage
    }
}
