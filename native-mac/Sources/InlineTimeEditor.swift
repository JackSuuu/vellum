import AppKit

@MainActor final class InlineTimeEditor: NSView {
    enum Edge { case start, end }
    private let day = NSDatePicker()
    private let clock = NSDatePicker()
    private let heading = NSTextField(labelWithString: "")
    private let clearButton = NSButton()
    private let cancelButton = NSButton()
    private let saveButton = NSButton()
    private(set) var edge: Edge?
    var onCommit: ((Edge, Date?) -> Bool)?
    var onClose: (() -> Void)?
    private let calendar = Calendar.current
    static let expandedHeaderHeight: CGFloat = 186

    override init(frame: NSRect) {
        super.init(frame: frame)
        let surface: NSView
        let content = NSView()
        if #available(macOS 26, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let glass = NSGlassEffectView()
            glass.style = .regular; glass.cornerRadius = 15
            glass.tintColor = PaperStyle.accent.withAlphaComponent(0.08)
            glass.contentView = content
            surface = glass
        } else {
            let panel = PaperSurface(PaperStyle.button)
            panel.wantsLayer = true; panel.layer?.cornerRadius = 15; panel.layer?.masksToBounds = true
            pin(content, inside: panel)
            surface = panel
        }
        pin(surface, inside: self)
        heading.font = .systemFont(ofSize: 11, weight: .semibold); heading.textColor = PaperStyle.secondary
        heading.lineBreakMode = .byTruncatingTail
        let date = field("Date", day, [.yearMonthDay])
        let time = field("Time", clock, [.hourMinute])
        configure(clearButton, title: "", symbol: "eraser", label: "Clear end time", action: #selector(clear))
        configure(cancelButton, title: "", symbol: "xmark", label: "Cancel (Esc)", action: #selector(cancel))
        configure(saveButton, title: "Done", symbol: nil, label: "Save time", action: #selector(commit))
        saveButton.bezelColor = PaperStyle.accent
        let actions = NSStackView(views: [clearButton, cancelButton, saveButton]); actions.spacing = 4
        actions.setContentCompressionResistancePriority(.required, for: .horizontal)
        let fields = NSStackView(views: [date, time]); fields.spacing = 8; fields.alignment = .bottom
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [fields, spacer, actions]); row.spacing = 5; row.alignment = .bottom
        for child in [heading, row] { content.addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 11),
            heading.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 4),
            row.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -9)
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    private func pin(_ child: NSView, inside parent: NSView) {
        parent.addSubview(child); child.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([child.topAnchor.constraint(equalTo: parent.topAnchor), child.bottomAnchor.constraint(equalTo: parent.bottomAnchor), child.leadingAnchor.constraint(equalTo: parent.leadingAnchor), child.trailingAnchor.constraint(equalTo: parent.trailingAnchor)])
    }
    private func field(_ name: String, _ control: NSDatePicker, _ elements: NSDatePicker.ElementFlags) -> NSView {
        control.datePickerStyle = .textField; control.datePickerElements = elements
        control.calendar = calendar; control.timeZone = calendar.timeZone
        control.isBezeled = false; control.isBordered = false; control.drawsBackground = false
        control.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        control.textColor = PaperStyle.ink; control.focusRingType = .none
        let label = NSTextField(labelWithString: name)
        label.font = .systemFont(ofSize: 9, weight: .medium); label.textColor = PaperStyle.secondary
        let inset = PaperSurface(PaperStyle.button.withAlphaComponent(0.58))
        inset.wantsLayer = true; inset.layer?.cornerRadius = 8; inset.layer?.masksToBounds = true
        inset.addSubview(control); control.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            inset.heightAnchor.constraint(equalToConstant: 24),
            control.leadingAnchor.constraint(equalTo: inset.leadingAnchor, constant: 7),
            control.trailingAnchor.constraint(equalTo: inset.trailingAnchor, constant: -7),
            control.centerYAnchor.constraint(equalTo: inset.centerYAnchor)
        ])
        let stack = NSStackView(views: [label, inset]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 3
        return stack
    }
    private func configure(_ button: NSButton, title: String, symbol: String?, label: String, action: Selector) {
        button.title = title; button.target = self; button.action = action
        button.bezelStyle = .rounded; button.controlSize = .small
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.symbolConfiguration = .init(pointSize: 10, weight: .medium)
            button.imagePosition = .imageOnly
        }
        button.toolTip = label; button.setAccessibilityLabel(label)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    var dateValue: Date {
        get {
            let time = calendar.dateComponents([.hour, .minute, .second], from: clock.dateValue)
            var date = calendar.dateComponents([.year, .month, .day], from: day.dateValue)
            date.hour = time.hour; date.minute = time.minute; date.second = time.second
            // NSDatePicker shows minutes; preserve the fractional seconds for non-edited values.
            date.nanosecond = calendar.component(.nanosecond, from: clock.dateValue)
            return calendar.date(from: date) ?? day.dateValue
        }
        set { day.dateValue = newValue; clock.dateValue = newValue }
    }
    func begin(_ edge: Edge, note: Note) {
        self.edge = edge; isHidden = false
        heading.stringValue = edge == .start ? "Start time" : "End time"
        heading.textColor = PaperStyle.secondary
        day.setAccessibilityLabel(edge == .start ? "Start date" : "End date")
        clock.setAccessibilityLabel(edge == .start ? "Start time" : "End time")
        clearButton.isHidden = edge != .end || note.ended == nil
        dateValue = edge == .start ? note.created : (note.ended ?? max(Date(), note.created))
        window?.makeFirstResponder(clock)
    }
    func dismiss() { edge = nil; isHidden = true }
    @objc func commit() {
        window?.makeFirstResponder(nil)
        guard let edge else { return }
        guard onCommit?(edge, dateValue) == true else {
            heading.stringValue = edge == .start ? "Start must be before the end" : "End must follow the start"
            heading.textColor = PaperStyle.error
            window?.makeFirstResponder(clock); return
        }
        onClose?()
    }
    @objc func clear() {
        guard edge == .end, onCommit?(.end, nil) == true else { return }
        onClose?()
    }
    @objc func cancel() { onClose?() }
}
