import AppKit

@MainActor private final class LibrarySurface: PaperSurface {
    var trashSelection: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 51, modifiers == .command {
            if !event.isARepeat { trashSelection?() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor final class Library: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let search = NSSearchField()
    let table = NSTableView()
    let empty = NSTextField(labelWithString: "No notes match your search")
    let summary = NSTextField(labelWithString: "")
    var notes = [Note]() { didSet { if isViewLoaded { filter(keepSelection: true) } } }
    var notice: String? { didSet { if isViewLoaded { filter(keepSelection: true) } } }
    private var results = [Note]()
    private var terms = [Substring]()
    var newest = true
    var currentID: String?
    var open: ((Note) -> Void)?
    var remove: ((Note) -> Void)?
    var close: (() -> Void)?

    override func loadView() {
        let content = LibrarySurface(PaperStyle.paper)
        content.trashSelection = { [weak self] in
            guard let self, self.results.indices.contains(self.table.selectedRow) else { return }
            self.remove?(self.results[self.table.selectedRow])
        }
        content.frame.size = NSSize(width: 390, height: 365)
        view = content
        search.placeholderString = "Find a note…"
        search.setAccessibilityLabel("Search note titles and contents")
        search.sendsSearchStringImmediately = true
        search.delegate = self
        search.target = self; search.action = #selector(searchChanged)
        let sort = NSButton(title: "Newest", target: self, action: #selector(toggleSort(_:)))
        sort.bezelStyle = .rounded
        sort.toolTip = "Toggle newest / oldest first"
        let head = NSStackView(views: [search, sort]); head.spacing = 8
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("note")); column.resizingMask = .autoresizingMask
        table.addTableColumn(column); table.headerView = nil; table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 49; table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .inset; table.delegate = self; table.dataSource = self
        table.backgroundColor = .clear
        table.target = self; table.doubleAction = #selector(openRow)
        table.setAccessibilityLabel("Matching notes")
        scroll.documentView = table
        summary.font = .systemFont(ofSize: 11); summary.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 12); empty.textColor = .secondaryLabelColor
        for child in [head, scroll, summary, empty] { child.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(child) }
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: content.topAnchor, constant: 14), head.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            head.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14), scroll.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 6), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: summary.topAnchor, constant: -7), summary.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            summary.leadingAnchor.constraint(equalTo: head.leadingAnchor), empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)
        ])
        let menu = NSMenu()
        let trash = NSMenuItem(title: "Move Note to Trash…", action: #selector(trashRow), keyEquivalent: ""); trash.target = self
        menu.addItem(trash); table.menu = menu
        filter()
    }
    func focusSearch() { search.stringValue = ""; filter(); search.window?.makeFirstResponder(search) }
    @objc private func toggleSort(_ button: NSButton) { newest.toggle(); button.title = newest ? "Newest" : "Oldest"; filter(keepSelection: true) }
    @objc private func searchChanged() { filter() }
    func controlTextDidChange(_ obj: Notification) { filter() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView.hasMarkedText() { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !results.isEmpty else { return true }
            let step = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let target = min(results.count - 1, max(0, table.selectedRow + step))
            table.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false); table.scrollRowToVisible(target)
            return true
        case #selector(NSResponder.insertNewline(_:)): openResult(at: table.selectedRow); return true
        case #selector(NSResponder.cancelOperation(_:)): close?(); return true
        default: return false
        }
    }
    @objc private func openRow() {
        openResult(at: table.clickedRow >= 0 ? table.clickedRow : table.selectedRow)
    }
    private func openResult(at row: Int) {
        if results.indices.contains(row) { open?(results[row]) }
    }
    @objc private func trashRow() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        if results.indices.contains(row) { remove?(results[row]) }
    }
    private func filter(keepSelection: Bool = false) {
        let selected = keepSelection && results.indices.contains(table.selectedRow) ? results[table.selectedRow].id : nil
        terms = search.stringValue.split(whereSeparator: \.isWhitespace)
        results = notes.compactMap { note -> (Note, Int)? in
            let titleHits = terms.filter { note.displayTitle.localizedStandardContains($0) }.count
            guard titleHits == terms.count || terms.allSatisfy({ note.displayTitle.localizedStandardContains($0) || note.body.localizedStandardContains($0) }) else { return nil }
            return (note, titleHits)
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            if a.0.created == b.0.created { return a.0.id < b.0.id }
            return newest ? a.0.created > b.0.created : a.0.created < b.0.created
        }.map(\.0)
        table.reloadData()
        if !results.isEmpty {
            let row = selected.flatMap { id in results.firstIndex { $0.id == id } } ?? 0
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        empty.isHidden = !results.isEmpty
        empty.stringValue = notice ?? (terms.isEmpty ? "No notes in this folder yet" : "No matches. Try a different word.")
        summary.stringValue = results.isEmpty ? "Esc  Close" : (notice ?? "\(results.count) \(results.count == 1 ? "note" : "notes")   ·   ↑ ↓ Select   ↵ Open   ⌘⌫ Trash")
    }
    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let note = results[row]
        let title = NSTextField(labelWithString: note.displayTitle); title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        let lines = note.body.split(whereSeparator: \.isNewline)
        let relevant = lines.first { line in terms.contains { line.localizedStandardContains($0) } } ?? lines.first
        let excerpt = relevant.map { String($0.prefix(140)).replacingOccurrences(of: #"^\s*(?:#{1,6}\s+|[-*+]\s+)(?:\[[ xX]\]\s+)?"#, with: "", options: .regularExpression) }
        let subtitle = NSTextField(labelWithString: excerpt.flatMap { $0.isEmpty ? nil : $0 } ?? "No body text")
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 11); subtitle.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, subtitle]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 2
        let date = NSTextField(labelWithString: note.created.formatted(.dateTime.month(.abbreviated).day()))
        date.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); date.textColor = .secondaryLabelColor
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        let cell = NSTableCellView(); cell.addSubview(stack); cell.addSubview(date)
        stack.translatesAutoresizingMaskIntoConstraints = false; date.translatesAutoresizingMaskIntoConstraints = false
        if note.id == currentID {
            let current = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: "Open note")!)
            current.symbolConfiguration = .init(pointSize: 6, weight: .regular)
            current.contentTintColor = PaperStyle.accent; current.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(current)
            NSLayoutConstraint.activate([current.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 5), current.centerYAnchor.constraint(equalTo: title.centerYAnchor)])
        }
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 17),
                                     stack.trailingAnchor.constraint(lessThanOrEqualTo: date.leadingAnchor, constant: -10),
                                     stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                                     date.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -11), date.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }
}
