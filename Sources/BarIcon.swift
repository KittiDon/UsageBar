import Cocoa

/// The menu bar loading bar: a rounded outline that fills left to right as the
/// 5-hour limit gets used. It's a template image, so macOS tints it white or
/// black to match the menu bar like the system icons.
enum BarIcon {
    static let size = NSSize(width: 40, height: 11)

    /// `fraction` is 0...1 of the limit used; nil draws an empty outline
    /// (signed out, or no reading yet).
    static func image(fraction: Double?) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            let outline = rect.insetBy(dx: 0.5, dy: 0.5)
            let border = NSBezierPath(roundedRect: outline, xRadius: 3, yRadius: 3)
            border.lineWidth = 1
            NSColor.black.setStroke()
            border.stroke()

            guard let fraction, fraction > 0 else { return true }
            let track = rect.insetBy(dx: 2, dy: 2)
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).addClip()
            // Never thinner than one pixel, so 1% still reads as "started".
            let width = max(1, (track.width * min(fraction, 1)).rounded())
            NSColor.black.setFill()
            NSRect(x: track.minX, y: track.minY, width: width, height: track.height).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// The bigger bar at the top of the dropdown menu.
final class UsageView: NSView {
    var title = "5-hour limit"
    var value = ""
    var fraction: Double?
    var detail = ""
    var footnote = ""

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 270, height: 84))
    }

    required init?(coder: NSCoder) { fatalError() }

    func update() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = 14
        let width = bounds.width - inset * 2

        let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let smallFont = NSFont.systemFont(ofSize: 11)

        (title as NSString).draw(at: NSPoint(x: inset, y: bounds.height - 24),
                                 withAttributes: [.font: titleFont, .foregroundColor: NSColor.labelColor])
        let valueAttrs: [NSAttributedString.Key: Any] = [.font: valueFont, .foregroundColor: NSColor.labelColor]
        let valueWidth = (value as NSString).size(withAttributes: valueAttrs).width
        (value as NSString).draw(at: NSPoint(x: bounds.width - inset - valueWidth, y: bounds.height - 24),
                                 withAttributes: valueAttrs)

        let bar = NSRect(x: inset, y: bounds.height - 40, width: width, height: 8)
        let track = NSBezierPath(roundedRect: bar, xRadius: 4, yRadius: 4)
        NSColor.labelColor.withAlphaComponent(0.15).setFill()
        track.fill()
        if let fraction, fraction > 0 {
            NSGraphicsContext.saveGraphicsState()
            track.addClip()
            NSColor.labelColor.setFill()
            NSRect(x: bar.minX, y: bar.minY, width: max(2, bar.width * min(fraction, 1)), height: bar.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        let small: [NSAttributedString.Key: Any] = [.font: smallFont, .foregroundColor: NSColor.secondaryLabelColor]
        (detail as NSString).draw(at: NSPoint(x: inset, y: bounds.height - 60), withAttributes: small)
        (footnote as NSString).draw(at: NSPoint(x: inset, y: bounds.height - 76), withAttributes: small)
    }
}
