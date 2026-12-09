import AppKit

/// Draws and edits with the same TextKit view, rather than swapping a cell for a field editor.
@MainActor final class InlineTitle: NSScrollView {
    let text = TitleTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 32))
    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false; hasHorizontalScroller = false
        horizontalScrollElasticity = .none; verticalScrollElasticity = .none
        automaticallyAdjustsContentInsets = false
        text.isRichText = false; text.importsGraphics = false; text.allowsUndo = true
        text.drawsBackground = false; text.focusRingType = .none
        text.textContainerInset = NSSize(width: 0, height: 2)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: 100_000, height: 32)
        text.textContainer?.maximumNumberOfLines = 1
        text.textContainer?.lineBreakMode = .byClipping
        text.isVerticallyResizable = false; text.isHorizontallyResizable = true
        text.maxSize = NSSize(width: 100_000, height: 32)
        text.setAccessibilityLabel("Note title")
        documentView = text
    }
    required init?(coder: NSCoder) { nil }
    var stringValue: String {
        get { text.string }
        set {
            text.string = newValue; text.setSelectedRange(NSRange(location: 0, length: 0))
            text.undoManager?.removeAllActions(withTarget: text)
            resetScroll(); text.needsDisplay = true
        }
    }
    func apply(font: NSFont, color: NSColor) { text.font = font; text.textColor = color; text.insertionPointColor = color; text.needsDisplay = true }
    func focusAtEnd(in window: NSWindow) {
        if window.firstResponder === text { return }
        guard window.makeFirstResponder(text) else { return }
        let caret = NSRange(location: text.string.utf16.count, length: 0)
        text.setSelectedRange(caret); text.scrollRangeToVisible(caret)
    }
    func resetScroll() { contentView.scroll(to: .zero); reflectScrolledClipView(contentView) }
    override func layout() {
        super.layout()
        text.minSize = NSSize(width: contentSize.width, height: 32)
        if text.frame.width < contentSize.width { text.setFrameSize(text.minSize) }
    }
}

@MainActor final class TitleTextView: NSTextView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty, !hasMarkedText() {
            ("Untitled" as NSString).draw(at: textContainerOrigin, withAttributes: [
                .font: font ?? NSFont.systemFont(ofSize: 23, weight: .semibold), .foregroundColor: PaperStyle.secondary
            ])
        }
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true }
    override func paste(_ sender: Any?) {
        guard let string = NSPasteboard.general.string(forType: .string) else { return }
        insertText(string.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " "), replacementRange: selectedRange())
    }
}
