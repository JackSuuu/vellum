import AppKit

/// Matches the WebKit tokens in editor.css. Dynamic colors also update while the panel is already open.
enum PaperStyle {
    static let paper = adaptive(0xECECEE, 0x1C1C20)
    static let chrome = adaptive(0xE5E5E8, 0x242428)
    static let ink = adaptive(0x16161A, 0xF7F8F8)
    static let secondary = adaptive(0x5F6068, 0xB9BAC1)
    static let accent = adaptive(0x5E6AD2, 0x8993EE)
    static let rule = adaptive(0xD7D7DA, 0x34343A)
    static let button = adaptive(0xF6F6F8, 0x303036)
    static let success = adaptive(0x258342, 0x6CD388)
    static let error = adaptive(0x9F3327, 0xFFAA9C)
    static func menuMark() -> NSImage {
        let image = NSImage(size: NSSize(width: 17, height: 17), flipped: false) { _ in
            let v = NSBezierPath()
            v.move(to: NSPoint(x: 2, y: 12.7))
            v.curve(to: NSPoint(x: 8.5, y: 4.1), controlPoint1: NSPoint(x: 4.7, y: 12.7), controlPoint2: NSPoint(x: 5.8, y: 4.1))
            v.curve(to: NSPoint(x: 15, y: 12.7), controlPoint1: NSPoint(x: 11.2, y: 4.1), controlPoint2: NSPoint(x: 12.7, y: 12.7))
            v.lineCapStyle = .round; v.lineWidth = 2.3; NSColor.black.setStroke(); v.stroke(); return true
        }
        image.isTemplate = true; image.accessibilityDescription = "Vellum"
        return image
    }
    private static func adaptive(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
}

@MainActor final class VellumButton: NSButton {
    var completed = false { didSet { needsDisplay = true } }
    var square = false
    var usesGlassBackground = false
    static let chipInset: CGFloat = 10
    static let chipIconSize: CGFloat = 13
    static let chipGap: CGFloat = 6
    override var intrinsicContentSize: NSSize {
        if square { return NSSize(width: 29, height: 29) }
        return NSSize(width: ceil(attributedTitle.size().width) + 2 * Self.chipInset + Self.chipIconSize + Self.chipGap, height: 25)
    }
    func chipIconRect() -> NSRect {
        NSRect(x: Self.chipInset, y: (bounds.height - Self.chipIconSize) / 2, width: Self.chipIconSize, height: Self.chipIconSize)
    }
    func chipLabelRect() -> NSRect {
        let x = chipIconRect().maxX + Self.chipGap
        let h = ceil(attributedTitle.size().height)
        return NSRect(x: x, y: (bounds.height - h) / 2, width: max(0, bounds.width - x - Self.chipInset), height: h)
    }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        if !usesGlassBackground {
            let color = completed ? PaperStyle.success.withAlphaComponent(isHighlighted ? 0.19 : 0.10) : PaperStyle.button.withAlphaComponent(isHighlighted ? 1 : 0.75)
            color.setFill(); shape.fill()
            (completed ? PaperStyle.success.withAlphaComponent(0.29) : PaperStyle.rule.withAlphaComponent(0.7)).setStroke()
            shape.lineWidth = 0.75; shape.stroke()
        } else if isHighlighted {
            PaperStyle.ink.withAlphaComponent(0.08).setFill(); shape.fill()
        }
        if square { super.draw(dirtyRect); return }
        if window?.firstResponder === self, window?.isKeyWindow == true {
            NSGraphicsContext.saveGraphicsState(); NSFocusRingPlacement.only.set(); shape.fill(); NSGraphicsContext.restoreGraphicsState()
        }
        let ink = contentTintColor ?? PaperStyle.ink
        if let image {
            // Tint the symbol in its own image buffer, not the pixels behind the icon.
            let symbol = NSImage(size: NSSize(width: Self.chipIconSize, height: Self.chipIconSize), flipped: false) { rect in
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                ink.setFill(); rect.fill(using: .sourceAtop); return true
            }
            symbol.draw(in: chipIconRect(), from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
        }
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        let label = NSMutableAttributedString(attributedString: attributedTitle)
        label.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: label.length))
        label.draw(with: chipLabelRect(), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

@MainActor final class PaperSurface: NSView {
    let fill: NSColor
    let line: CGRectEdge?
    let glassTop: NSColor?
    init(_ fill: NSColor, line: CGRectEdge? = nil, glassTop: NSColor? = nil) {
        self.fill = fill; self.line = line; self.glassTop = glassTop
        super.init(frame: .zero)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let glassTop, !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
           let blend = NSGradient(starting: fill, ending: glassTop) {
            blend.draw(in: bounds, angle: 90)
        } else {
            fill.setFill(); dirtyRect.intersection(bounds).fill()
        }
        guard let line else { return }
        PaperStyle.rule.setFill()
        let scale = window?.backingScaleFactor ?? 1
        bounds.divided(atDistance: 1 / scale, from: line).slice.fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}
