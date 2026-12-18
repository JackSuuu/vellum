import AppKit

@MainActor final class QuickPanel: NSPanel {
    var escape: (() -> Void)?
    var shortcut: ((String) -> Bool)?
    var committingSwitch = false
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { escape?() }
    override func sendEvent(_ event: NSEvent) {
        if committingSwitch {
            switch event.type {
            case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                 .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return
            default: break
            }
        }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if committingSwitch { return true }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased(), shortcut?(key) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor final class VellumApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    private let test: Bool
    private let overrideVault: URL?
    private let screenshot: String?
    private let preferences: Preferences
    private let hotkey = GlobalHotkey()
    private var hotkeyActive = false
    private let allowsGlobalShortcut: Bool
    private var vault: Vault?
    private var libraryCache: (root: URL, notes: [Note])?
    private var libraryRefresh: (root: URL, task: Task<Void, Never>)?
    private var cloudIndexing: Task<Void, Never>?
    private enum LibraryChange { case upsert(Note), remove }
    private var changesDuringScan: [String: LibraryChange] = [:]
    private var scanNotes: @Sendable (Vault, [Note]) throws -> Vault.Index = { try $0.index(reusing: $1) }
    private var readSwitchNote: @Sendable (Note, Vault) -> Note? = { $1.readNote(at: $0.url, reusing: $0) }
    private var writeNote: @Sendable (Vault, Note, Bool) throws -> Note = { vault, draft, rename in
        var copy = draft
        try vault.save(&copy, rename: rename)
        return copy
    }
    private var pendingSwitch: UUID? { didSet { renderStatus() } }
    private var switchError: String? { didSet { renderStatus() } }
    private var saveStatus = (value: "Starting…", error: false)
    private var note: Note?
    private var key = ""
    private var dirty = false
    private var draftRevision = 0
    private var saving: Task<Void, Error>?
    private var rename = false
    private var busy = false
    private var saveTask: Task<Void, Never>?
    private var autosaveDeferred = false
    private var feedbackTask: Task<Void, Never>?
    private var statusItem: NSStatusItem?
    private var priorApp: NSRunningApplication?
    private var nextFocusTitle = true
    private var window: QuickPanel!
    private var editor: Editor!
    private let title = InlineTitle(frame: .zero)
    private var startButton: VellumButton!
    private let location = NSTextField()
    private let state = NSTextField(labelWithString: "Starting…")
    private let noteInfo = NSTextField(labelWithString: "")
    private let library = Library()
    private let popover = NSPopover()
    private var notesButton: NSButton!

    private var menuButton: NSButton!
    private var endButton: VellumButton!
    private let saveDot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!)
    private var statusGlassWidth: NSLayoutConstraint?
    private let timeEditor = InlineTimeEditor(frame: .zero)
    private var mastheadHeight: NSLayoutConstraint!
    private var minimizeButton: NSButton!
    private var backdrop: NSVisualEffectView!
    private var solidBackdrop: PaperSurface!
    private var edgePaper: [PaperSurface] = []


    init(args: [String]) {
        func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.dropFirst($0 + 1).first } }
        test = args.contains("--self-test")
        let vaultOverride = option("--vault").map { URL(fileURLWithPath: $0, isDirectory: true) }
        overrideVault = vaultOverride
        allowsGlobalShortcut = !args.contains("--self-test") && (vaultOverride == nil || args.contains("--enable-global-shortcut"))
        screenshot = option("--screenshot")
        preferences = Preferences(isolated: test || overrideVault != nil)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if test {
            guard let root = overrideVault else { failTest("--self-test needs a new or empty --vault folder") }
            if FileManager.default.fileExists(atPath: root.path),
               (try? FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty) != true {
                failTest("Refusing to run a write test in a nonempty vault")
            }
        }
        makeWindow(); makeMenu()
        if !test {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            statusItem?.button?.image = PaperStyle.menuMark()
            let menu = NSMenu(); menu.addItem(command("Show Vellum", #selector(reveal)))
            menu.addItem(command("New Note", #selector(newNote), "n")); menu.addItem(.separator())
            menu.addItem(command("Quit Vellum", #selector(quit), "q")); statusItem?.menu = menu
            // Sample launches are normally passive; opt in only for an explicit hotkey preview.
            if allowsGlobalShortcut {
                hotkey.action = { [weak self] in self?.toggleFromHotkey() }
                hotkeyActive = hotkey.set(preferences.hotkey)
            }
        }
        if test { window.orderFrontRegardless() } else { show(focus: false) }
        if test {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.failTest("Timed out loading or exercising WKWebView") }
        }
    }

    private func makeWindow() {
        let panel = QuickPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 700),
                               styleMask: [.titled, .closable, .miniaturizable, .resizable, .utilityWindow, .nonactivatingPanel, .fullSizeContentView],
                               backing: .buffered, defer: false)
        window = panel; panel.delegate = self; panel.title = "Vellum"; panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false; panel.isFloatingPanel = false
        panel.titleVisibility = .hidden; panel.titlebarAppearsTransparent = true
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.isMovableByWindowBackground = true
        for role: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] { panel.standardWindowButton(role)?.isHidden = true }
        panel.minSize = NSSize(width: 380, height: 430)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.tabbingMode = .disallowed; panel.center(); panel.setFrameAutosaveName(test || overrideVault != nil ? "" : "VellumQuickPanel")
        panel.escape = { [weak self] in self?.escape() }
        panel.shortcut = { [weak self] key in
            guard let self else { return false }
            switch key {
            case "n": self.newNote()
            case "k", "p": self.findNotes()
            case ",": self.settings()
            case "w": self.closeCommand()
            case "m": self.minimizeQuickNote()
            case "s": self.saveCommand()
            default: return false
            }
            return true
        }

        let contents = NSView(); contents.clipsToBounds = true
        panel.contentView = contents
        let solid = PaperSurface(PaperStyle.paper)
        solid.translatesAutoresizingMaskIntoConstraints = false
        contents.addSubview(solid); solidBackdrop = solid
        let effect = NSVisualEffectView()
        effect.material = .hudWindow; effect.blendingMode = .behindWindow; effect.state = .active
        effect.translatesAutoresizingMaskIntoConstraints = false
        contents.addSubview(effect); backdrop = effect
        NSLayoutConstraint.activate([
            solid.topAnchor.constraint(equalTo: contents.topAnchor), solid.bottomAnchor.constraint(equalTo: contents.bottomAnchor),
            solid.leadingAnchor.constraint(equalTo: contents.leadingAnchor), solid.trailingAnchor.constraint(equalTo: contents.trailingAnchor),
            effect.topAnchor.constraint(equalTo: contents.topAnchor), effect.bottomAnchor.constraint(equalTo: contents.bottomAnchor),
            effect.leadingAnchor.constraint(equalTo: contents.leadingAnchor), effect.trailingAnchor.constraint(equalTo: contents.trailingAnchor)
        ])
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let chrome = NSView()
        let footer = NSView()
        let masthead = PaperSurface(PaperStyle.paper)
        let footerPaper = PaperSurface(PaperStyle.paper)
        edgePaper = [masthead, footerPaper]
        let heading = NSView()
        contents.addSubview(masthead)
        contents.addSubview(footerPaper)
        let assets = Preferences(isolated: true).legacyRoot.appendingPathComponent("assets", isDirectory: true)
        editor = Editor(assets: preferences.isolated ? (overrideVault ?? FileManager.default.temporaryDirectory).appendingPathComponent("assets") : assets)
        editor.onReady = { [weak self] in self?.editorReady() }
        editor.onChange = { [weak self] in self?.received($0) }
        editor.onEscape = { [weak self] in self?.escape() }
        editor.onError = { [weak self] in self?.setStatus($0, error: true) }

        notesButton = icon("list.bullet", "Find Notes (⌘K)", #selector(findNotes))
        let add = icon("plus", "New Note (⌘N)", #selector(newNote))
        menuButton = icon("slider.horizontal.3", "Settings", #selector(showOptions))
        let actions = NSStackView(views: [notesButton, add, menuButton]); actions.spacing = 6
        let toolbar: NSView
        if #available(macOS 26, *), !reduceTransparency {
            let glass = NSGlassEffectView()
            glass.style = .regular; glass.cornerRadius = 17
            glass.tintColor = PaperStyle.button.withAlphaComponent(0.22)
            let controls = NSView(frame: NSRect(x: 0, y: 0, width: 109, height: 34))
            glass.contentView = controls
            controls.addSubview(actions); actions.translatesAutoresizingMaskIntoConstraints = false
            for button in [notesButton!, add, menuButton!] { (button as? VellumButton)?.usesGlassBackground = true }
            NSLayoutConstraint.activate([
                glass.widthAnchor.constraint(equalToConstant: 109), glass.heightAnchor.constraint(equalToConstant: 34),
                actions.widthAnchor.constraint(equalToConstant: 99), actions.heightAnchor.constraint(equalToConstant: 29),
                actions.centerXAnchor.constraint(equalTo: controls.centerXAnchor), actions.centerYAnchor.constraint(equalTo: controls.centerYAnchor)
            ])
            toolbar = glass
        } else { toolbar = actions }
        chrome.addSubview(toolbar)
        let minus = icon("minus", "Minimize Quick Note (⌘M)", #selector(minimizeQuickNote))
        minimizeButton = minus
        let minimizeSurface: NSView
        if #available(macOS 26, *), !reduceTransparency {
            let glass = NSGlassEffectView(); glass.style = .clear; glass.cornerRadius = 16
            glass.contentView = minus; (minus as? VellumButton)?.usesGlassBackground = true
            minimizeSurface = glass
        } else { minimizeSurface = minus }
        chrome.addSubview(minimizeSurface)
        title.text.delegate = self
        startButton = timestampButton("calendar.badge.clock", action: #selector(editStart))
        endButton = timestampButton("flag", action: #selector(editEnd))
        let arrow = NSTextField(labelWithString: "→"); arrow.textColor = PaperStyle.secondary
        location.isBordered = false; location.drawsBackground = false; location.focusRingType = .default
        location.font = .systemFont(ofSize: 12); location.textColor = PaperStyle.secondary
        location.placeholderString = "Add location"; location.delegate = self; location.usesSingleLineMode = true
        location.lineBreakMode = .byTruncatingTail
        location.setAccessibilityLabel("Note location")
        let dateRow = NSStackView(views: [startButton, arrow, endButton]); dateRow.spacing = 7
        dateRow.setHuggingPriority(.required, for: .horizontal)
        let placeIcon = NSImageView(image: NSImage(systemSymbolName: "mappin.and.ellipse", accessibilityDescription: nil)!)
        placeIcon.symbolConfiguration = .init(pointSize: 12, weight: .regular); placeIcon.contentTintColor = PaperStyle.secondary
        let placeRow = NSStackView(views: [placeIcon, location]); placeRow.spacing = 8; placeRow.distribution = .fill
        placeIcon.setContentHuggingPriority(.required, for: .horizontal)
        heading.addSubview(title); heading.addSubview(dateRow); heading.addSubview(placeRow); heading.addSubview(timeEditor)
        timeEditor.onCommit = { [weak self] edge, date in self?.saveTimestamp(edge, date: date) ?? false }
        timeEditor.onClose = { [weak self] in self?.dismissTimeEditor() }
        mastheadHeight = heading.heightAnchor.constraint(equalToConstant: 101)
        noteInfo.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); noteInfo.textColor = PaperStyle.secondary
        state.font = .systemFont(ofSize: 11, weight: .medium); state.lineBreakMode = .byTruncatingTail
        state.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        saveDot.symbolConfiguration = .init(pointSize: 5, weight: .regular)
        saveDot.setContentCompressionResistancePriority(.required, for: .horizontal)
        let statusRow = NSStackView(views: [noteInfo, saveDot, state]); statusRow.spacing = 7
        let statusSurface: NSView
        if #available(macOS 26, *), !reduceTransparency {
            let glass = NSGlassEffectView()
            glass.style = .clear; glass.cornerRadius = 11
            glass.tintColor = PaperStyle.button.withAlphaComponent(0.12)
            let inner = NSView(); glass.contentView = inner
            inner.addSubview(statusRow); statusRow.translatesAutoresizingMaskIntoConstraints = false
            let width = glass.widthAnchor.constraint(equalToConstant: 125)
            statusGlassWidth = width
            NSLayoutConstraint.activate([
                width,
                glass.heightAnchor.constraint(equalToConstant: 21),
                statusRow.leadingAnchor.constraint(equalTo: inner.leadingAnchor, constant: 8),
                statusRow.trailingAnchor.constraint(equalTo: inner.trailingAnchor, constant: -8),
                statusRow.centerYAnchor.constraint(equalTo: inner.centerYAnchor)
            ])
            statusSurface = glass
        } else { statusSurface = statusRow }
        footer.addSubview(statusSurface)
        for part in [chrome, heading, editor.view, footer] { contents.addSubview(part) }
        for view in [masthead, footerPaper, chrome, heading, editor.view, footer, toolbar, minimizeSurface, title, dateRow, placeRow, timeEditor, statusSurface] { view.translatesAutoresizingMaskIntoConstraints = false }
        let gutters: CGFloat = 22
        NSLayoutConstraint.activate([
            masthead.topAnchor.constraint(equalTo: contents.topAnchor), masthead.bottomAnchor.constraint(equalTo: heading.bottomAnchor),
            masthead.leadingAnchor.constraint(equalTo: contents.leadingAnchor), masthead.trailingAnchor.constraint(equalTo: contents.trailingAnchor),
            chrome.topAnchor.constraint(equalTo: contents.topAnchor), chrome.heightAnchor.constraint(equalToConstant: 44),
            chrome.leadingAnchor.constraint(equalTo: contents.leadingAnchor), chrome.trailingAnchor.constraint(equalTo: contents.trailingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: chrome.trailingAnchor, constant: -10), toolbar.centerYAnchor.constraint(equalTo: chrome.centerYAnchor),
            minimizeSurface.leadingAnchor.constraint(equalTo: chrome.leadingAnchor, constant: 13),
            minimizeSurface.centerYAnchor.constraint(equalTo: chrome.centerYAnchor),
            minimizeSurface.widthAnchor.constraint(equalToConstant: 40), minimizeSurface.heightAnchor.constraint(equalToConstant: 32),
            heading.topAnchor.constraint(equalTo: chrome.bottomAnchor), mastheadHeight,
            heading.leadingAnchor.constraint(equalTo: contents.leadingAnchor), heading.trailingAnchor.constraint(equalTo: contents.trailingAnchor),
            title.leadingAnchor.constraint(equalTo: heading.leadingAnchor, constant: gutters), title.trailingAnchor.constraint(equalTo: heading.trailingAnchor, constant: -gutters),
            title.topAnchor.constraint(equalTo: heading.topAnchor, constant: 3), title.heightAnchor.constraint(equalToConstant: 32),
            dateRow.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            dateRow.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 7), dateRow.trailingAnchor.constraint(lessThanOrEqualTo: title.trailingAnchor),
            placeRow.leadingAnchor.constraint(equalTo: title.leadingAnchor, constant: 2), placeRow.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            placeRow.topAnchor.constraint(equalTo: dateRow.bottomAnchor, constant: 8),
            timeEditor.topAnchor.constraint(equalTo: placeRow.bottomAnchor, constant: 8),
            timeEditor.heightAnchor.constraint(equalToConstant: 72),
            timeEditor.leadingAnchor.constraint(equalTo: title.leadingAnchor), timeEditor.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            editor.view.topAnchor.constraint(equalTo: heading.bottomAnchor), editor.view.bottomAnchor.constraint(equalTo: footer.topAnchor),
            editor.view.leadingAnchor.constraint(equalTo: contents.leadingAnchor), editor.view.trailingAnchor.constraint(equalTo: contents.trailingAnchor),
            footerPaper.topAnchor.constraint(equalTo: footer.topAnchor), footerPaper.bottomAnchor.constraint(equalTo: footer.bottomAnchor),
            footerPaper.leadingAnchor.constraint(equalTo: footer.leadingAnchor), footerPaper.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            footer.leadingAnchor.constraint(equalTo: contents.leadingAnchor), footer.trailingAnchor.constraint(equalTo: contents.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: contents.bottomAnchor), footer.heightAnchor.constraint(equalToConstant: 25),
            statusSurface.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12), statusSurface.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            statusSurface.leadingAnchor.constraint(greaterThanOrEqualTo: footer.leadingAnchor, constant: 14)
        ])
        popover.delegate = self
        popover.contentViewController = library; popover.behavior = .transient; popover.contentSize = NSSize(width: 390, height: 365)
        library.open = { [weak self] note in self?.choose(note) }
        library.remove = { [weak self] note in self?.trash(note) }
        library.close = { [weak self] in self?.popover.performClose(nil) }
        updateAppearance()
        updateHeader()
    }

    private func icon(_ name: String, _ description: String, _ action: Selector) -> NSButton {
        let button = VellumButton(image: NSImage(systemSymbolName: name, accessibilityDescription: description)!, target: self, action: action)
        button.isBordered = false; button.square = true
        button.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        button.contentTintColor = PaperStyle.secondary
        button.toolTip = description; button.setAccessibilityLabel(description)
        if action != #selector(minimizeQuickNote) {
            button.widthAnchor.constraint(equalToConstant: 29).isActive = true
            button.heightAnchor.constraint(equalToConstant: 29).isActive = true
        }
        return button
    }
    private func timestampButton(_ symbol: String, action: Selector) -> VellumButton {
        let button = VellumButton(title: "", image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!, target: self, action: action)
        button.imagePosition = .imageLeading; button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.lineBreakMode = .byTruncatingTail
        return button
    }
    private func updateAppearance() {
        window.level = preferences.pinned ? .floating : .normal
        let sans = NSFont.systemFont(ofSize: 23, weight: .semibold)
        title.apply(font: preferences.fontFamily == "serif" ? (NSFont(name: "Georgia-Bold", size: 23) ?? sans) : sans, color: PaperStyle.ink)
        window.appearance = preferences.theme == "system" ? nil : NSAppearance(named: preferences.theme == "dark" ? .darkAqua : .aqua)
        editor.view.underPageBackgroundColor = PaperStyle.paper
        let translucent = !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency && preferences.showBackground
        solidBackdrop.isHidden = translucent
        backdrop.isHidden = !translucent
        // Do not fade the effect view: that mixes sharp pixels back into the blur.
        backdrop.alphaValue = 1
        let paperAlpha = translucent ? 0.69 : 1.0
        editor.view.alphaValue = paperAlpha
        for surface in edgePaper { surface.alphaValue = paperAlpha }
        editor.configure(preferences)
    }
    private func updateHeader() {
        title.stringValue = note?.title ?? ""; location.stringValue = note?.location ?? ""
        title.text.isEditable = note != nil; location.isEnabled = note != nil; endButton.isEnabled = note != nil; startButton.isEnabled = note != nil
        updateMetadata(); updateWordCount()
    }
    private func updateMetadata() {
        let day = Date.FormatStyle().weekday(.abbreviated).month(.abbreviated).day()
        func stamp(_ date: Date) -> String { date.formatted(day) + " · " + date.formatted(.dateTime.hour().minute()) }
        func label(_ value: String, on button: VellumButton, tint: NSColor) {
            button.attributedTitle = NSAttributedString(string: value, attributes: [.foregroundColor: tint, .font: button.font!])
            button.contentTintColor = tint; button.invalidateIntrinsicContentSize()
        }
        label(note.map { stamp($0.created) } ?? "No vault open", on: startButton, tint: PaperStyle.ink)
        endButton.completed = note?.ended != nil
        label(note?.ended.map { stamp($0) } ?? "Set end time", on: endButton, tint: endButton.completed ? PaperStyle.success : PaperStyle.secondary)
        endButton.toolTip = endButton.completed ? "Edit end time" : "Set end time"
        endButton.setAccessibilityLabel(endButton.toolTip)
    }
    private var countTask: Task<Void, Never>?
    nonisolated private static func wordLabel(_ body: String) -> String {
        var words = 0, counted = false
        for c in body {
            if c.isWhitespace { counted = false }
            else if !counted && (c.isLetter || c.isNumber) { counted = true; words += 1 }
        }
        return "\(words) \(words == 1 ? "word" : "words")"
    }
    private func updateWordCount() {
        countTask?.cancel(); countTask = nil
        let body = note?.body ?? ""
        guard body.utf8.count > 4096 else { noteInfo.stringValue = Self.wordLabel(body); return }
        noteInfo.stringValue = "…"
        countTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(75))
            guard !Task.isCancelled else { return }
            let label = await Task.detached(priority: .utility) { Self.wordLabel(body) }.value
            guard !Task.isCancelled, let self else { return }
            self.noteInfo.stringValue = label; self.renderStatus()
        }
    }
    private func setStatus(_ value: String, error: Bool = false) {
        saveStatus = (value, error)
        renderStatus()
    }
    private func renderStatus() {
        let opening = (pendingSwitch != nil || window?.committingSwitch == true) && !saveStatus.error
        let value = opening ? "Opening note…" : saveStatus.error ? saveStatus.value : (switchError ?? saveStatus.value)
        let error = saveStatus.error || (!opening && switchError != nil)
        state.stringValue = value; state.textColor = error ? PaperStyle.error : PaperStyle.secondary; state.toolTip = value
        saveDot.contentTintColor = error ? PaperStyle.error : opening ? PaperStyle.accent : value == "Saved" ? PaperStyle.success : PaperStyle.secondary
        statusGlassWidth?.constant = min(290, max(110, ceil(state.intrinsicContentSize.width + noteInfo.intrinsicContentSize.width + 36)))
    }
    private func report(_ error: any Error) { setStatus(error.localizedDescription, error: true); if test { failTest(error.localizedDescription) } }

    private func editorReady() {
        updateAppearance()
        run {
            if let current = self.note {
                let wasDirty = self.dirty, wasRename = self.rename
                try await self.present(current, inTitle: self.nextFocusTitle)
                if wasDirty { self.rename = wasRename; self.dirty = true; try await self.save() }
            }
            else if let override = self.overrideVault { try await self.openVault(override, remember: false) }
            else if self.test { self.failTest("--self-test requires an empty isolated --vault") }
            else if let path = self.preferences.vaultPath,
                    await Task.detached(operation: { FileManager.default.fileExists(atPath: path) }).value {
                try await self.openVault(URL(fileURLWithPath: path, isDirectory: true), remember: false)
            } else { try await self.pickFirstVault() }
            if self.test {
                do { try await self.smokeTest(screenshot: self.screenshot); exit(0) }
                catch { self.failTest(error.localizedDescription) }
            }
        }
    }
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { NSSound.beep(); return }
        busy = true
        Task {
            defer {
                busy = false
                if autosaveDeferred {
                    autosaveDeferred = false
                    if dirty { scheduleAutosave() }
                }
            }
            do { try await action() } catch { report(error) }
        }
    }
    private func openVault(_ root: URL, remember: Bool = true) async throws {
        let wasGated = window.committingSwitch
        window.committingSwitch = true
        defer {
            window.committingSwitch = wasGated
            renderStatus()
            if !wasGated && window.isKeyWindow { restoreFocus() }
        }
        _ = window.makeFirstResponder(nil)
        if note != nil { try await flush() }
        let scan = scanNotes, filename = preferences.currentFile
        let currentID = preferences.isolated ? nil : preferences.current
        let resumeID = !remember && note == nil ? currentID : nil
        let template = preferences.template, location = preferences.location
        let (next, index, resumed) = try await Task.detached(priority: .userInitiated) {
            let next = try Vault(root: root)
            if let direct = next.resume(filename: filename, id: resumeID) {
                return (next, Vault.Index(notes: [direct], cloudNotes: []), true)
            }
            return (next, try scan(next, []), false)
        }.value
        let notes = index.notes
        if notes.isEmpty && index.awaitingDownload > 0 {
            // An offline vault is not an empty vault. Don't create a replacement note.
            if self.note == nil {
                cloudIndexing?.cancel(); cloudIndexing = nil
                libraryRefresh?.task.cancel(); libraryRefresh = nil
                changesDuringScan.removeAll()
                vault = next
                libraryCache = (next.root, index.cloudNotes)
                indexCloudNotes(index.cloudNotes, in: next)
                if remember && !preferences.isolated { preferences.vaultPath = next.root.path }
            }
            setStatus(self.note == nil ? "Notes are in iCloud. Press ⌘K to open one." : "Download this vault in Finder before switching.")
            return
        }
        let selected: Note
        if let match = notes.first(where: { $0.id == currentID }) ?? notes.first { selected = match }
        else { selected = try await Task.detached { try next.create(template: template, location: location) }.value }
        popover.performClose(nil)
        let oldVault = vault; vault = next
        do { try await present(selected, inTitle: true) }
        catch { vault = oldVault; throw error }
        cloudIndexing?.cancel(); cloudIndexing = nil
        libraryRefresh?.task.cancel(); libraryRefresh = nil
        changesDuringScan.removeAll()
        libraryCache = (next.root, (notes.isEmpty ? [selected] : notes) + index.cloudNotes)
        if resumed { refreshLibrary(in: next) }
        else { indexCloudNotes(index.cloudNotes, in: next) }
        if remember && !preferences.isolated { preferences.vaultPath = next.root.path }
    }
    private func pickFirstVault() async throws {
        let alert = NSAlert(); alert.messageText = "Choose where Vellum saves notes"
        alert.informativeText = "Vellum can open an existing Vellum folder or start in a new one. Nothing is moved.\n\nSuggested folder: \(preferences.suggested.path)"
        alert.addButton(withTitle: "Use Suggested Folder"); alert.addButton(withTitle: "Choose Folder…"); alert.addButton(withTitle: "Not Now")
        switch alert.runModal() {
        case .alertFirstButtonReturn: try await openVault(preferences.suggested)
        case .alertSecondButtonReturn: if let url = chooseFolder() { try await openVault(url) }
        default: setStatus("Choose a vault to start")
        }
    }
    private func chooseFolder() -> URL? {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.directoryURL = vault?.root ?? preferences.suggested.deletingLastPathComponent(); panel.prompt = "Open Vault"
        return panel.runModal() == .OK ? panel.url : nil
    }
    private func present(_ selected: Note, inTitle: Bool) async throws {
        let nextKey = UUID().uuidString
        try await editor.select(key: nextKey, body: selected.body)
        switchError = nil
        pendingSwitch = nil
        dismissTimeEditor(restore: false)
        note = selected; key = nextKey; dirty = false; rename = false; nextFocusTitle = inTitle
        if !preferences.isolated { preferences.current = selected.id; preferences.currentFile = selected.url.lastPathComponent }
        updateHeader(); setStatus("Saved")
        if window.isKeyWindow && !window.committingSwitch { restoreFocus() }
    }
    private func restoreFocus() {
        guard note != nil else { return }
        if nextFocusTitle {
            title.focusAtEnd(in: window)
        } else { editor.focus(in: window) }
    }
    private func received(_ snapshot: Editor.Snapshot) {
        guard snapshot.key == key, note?.body != snapshot.body, note != nil else { return }
        note?.body = snapshot.body; updateWordCount(); edit()
    }
    private func edit() {
        draftRevision &+= 1; dirty = true
        if feedbackTask == nil && state.textColor != PaperStyle.error {
            feedbackTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled, let self else { return }
                self.feedbackTask = nil
                if self.dirty { self.setStatus("Editing…") }
            }
        }
        scheduleAutosave()
    }
    private func cancelAutosave() {
        saveTask?.cancel()
        autosaveDeferred = false
    }
    private func scheduleAutosave() {
        cancelAutosave()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            // Only a blocked debounce, never a failed write, requests another attempt.
            guard !self.busy else { self.autosaveDeferred = true; return }
            do { try await self.save() } catch { self.report(error) }
        }
    }
    private func save() async throws {
        while let saving { try await saving.value }
        guard dirty, let vault, let draft = note else { return }
        feedbackTask?.cancel(); feedbackTask = nil
        let revision = draftRevision, renameRequested = rename, session = key, write = writeNote
        let task = Task {
            defer { saving = nil }
            let written = try await Task.detached(priority: .userInitiated) {
                try write(vault, draft, renameRequested)
            }.value
            guard key == session else { return }
            if draftRevision == revision {
                note = written; dirty = false; rename = false; setStatus("Saved")
            } else {
                note?.recordWrite(written)
                if note?.created == written.created { rename = false }
            }
            if !preferences.isolated { preferences.currentFile = written.url.lastPathComponent }
            updateLibrary(written.id, .upsert(written), in: vault)
        }
        saving = task
        try await task.value
    }
    private func flush() async throws {
        cancelAutosave()
        if let snapshot = try await editor.snapshot() { received(snapshot) }
        cancelAutosave()
        while dirty, vault != nil, note != nil { try await save() }
    }
    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === location, note != nil else { return }
        note?.location = location.stringValue
        edit()
    }
    func textDidChange(_ notification: Notification) {
        guard (notification.object as? NSTextView) === title.text, note != nil, !title.text.hasMarkedText() else { return }
        if note?.title != title.stringValue { note?.title = title.stringValue; edit() }
    }
    func textDidEndEditing(_ notification: Notification) {
        guard (notification.object as? NSTextView) === title.text else { return }
        textDidChange(notification)
        title.resetScroll()
    }
    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        return replacementString.rangeOfCharacter(from: .newlines) == nil
    }
    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertTab(_:)), !textView.hasMarkedText() {
            nextFocusTitle = false; editor.focus(in: window); return true
        }
        return control(location, textView: textView, doCommandBy: selector)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            nextFocusTitle = false; editor.focus(in: window); return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) { escape(); return true }
        return false
    }
    private func show(focus: Bool = true) {
        if !window.isKeyWindow, let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            priorApp = front
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil); window.orderFrontRegardless()
        if focus { restoreFocus() }
    }
    private func hide() {
        let wasKey = window.isKeyWindow
        run {
            _ = self.window.makeFirstResponder(nil)
            try await self.flush()
            self.window.orderOut(nil)
            if wasKey { self.priorApp?.activate(options: []) }
        }
    }
    private func escape() {
        if popover.isShown { popover.performClose(nil) }
        else if timeEditor.edge != nil { dismissTimeEditor() }
        else { hide() }
    }
    @objc private func minimizeQuickNote() { hide() }
    @objc private func reveal() { show() }
    private func toggleFromHotkey() {
        if window.isVisible && window.isKeyWindow { hide(); return }
        show()
        if preferences.newOnHotkey && !(note?.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) { newNote() }
    }
    @objc private func newNote() {
        guard editor.ready else { return }
        run {
            self.show(focus: false); self.popover.performClose(nil)
            self.window.committingSwitch = true
            defer { self.window.committingSwitch = false; self.renderStatus(); if self.window.isKeyWindow { self.restoreFocus() } }
            _ = self.window.makeFirstResponder(nil)
            try await self.flush()
            guard let vault = self.vault else { try await self.pickFirstVault(); return }
            let template = self.preferences.template, location = self.preferences.location
            let fresh = try await Task.detached(priority: .userInitiated) {
                try vault.create(template: template, location: location)
            }.value
            self.updateLibrary(fresh.id, .upsert(fresh), in: vault)
            try await self.present(fresh, inTitle: true)
        }
    }
    func popoverWillClose(_ notification: Notification) { library.dismissSearch() }
    @objc private func findNotes() {
        if popover.isShown { popover.performClose(nil); restoreFocus(); return }
        guard let vault else { run { try await self.pickFirstVault() }; return }
        library.search.stringValue = ""
        library.currentID = note?.id
        library.notes = libraryCache?.root == vault.root ? libraryCache?.notes ?? [] : []
        library.notice = "Refreshing notes…"
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.show(relativeTo: notesButton.bounds, of: notesButton, preferredEdge: .minY)
        library.focusSearch()
        refreshLibrary(in: vault)
    }
    private func updateLibrary(_ id: String, _ change: LibraryChange, in vault: Vault) {
        if libraryRefresh?.root == vault.root { changesDuringScan[id] = change }
        var rows = libraryCache?.root == vault.root ? libraryCache?.notes ?? [] : []
        rows.removeAll { $0.id == id }
        if case .upsert(let note) = change {
            rows.removeAll { $0.url == note.url }
            rows.append(note)
        }
        libraryCache = (vault.root, rows)
        if popover.isShown { library.notes = rows }
    }
    private func refreshLibrary(in vault: Vault) {
        if libraryRefresh?.root == vault.root { return }
        libraryRefresh?.task.cancel()
        changesDuringScan.removeAll()
        // Reading an iCloud placeholder can block in read(2); never do this on AppKit's thread.
        let scan = scanNotes, cached = libraryCache?.root == vault.root ? libraryCache?.notes ?? [] : []
        let task = Task { [weak self] in
            let result = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result { try scan(vault, cached) })
                }
            }
            guard let self, !Task.isCancelled, self.vault?.root == vault.root else { return }
            self.libraryRefresh = nil
            let changes = self.changesDuringScan
            self.changesDuringScan.removeAll()
            switch result {
            case .success(let index):
                let upserts = changes.values.compactMap { if case .upsert(let note) = $0 { return note }; return nil }
                let writtenPaths = Set(upserts.map { $0.url.path })
                var rows = index.notes + index.cloudNotes
                if !changes.isEmpty { rows.removeAll { changes[$0.id] != nil || writtenPaths.contains($0.url.path) } }
                rows.append(contentsOf: upserts)
                self.libraryCache = (vault.root, rows)
                if self.popover.isShown { self.library.notes = rows }
                self.library.notice = index.awaitingDownload == 0 ? nil : "Indexing iCloud notes in the background…"
                self.indexCloudNotes(rows.filter(\.needsDownload), in: vault)
            case .failure:
                self.library.notice = "Couldn’t refresh notes. Reopen to retry."
            }
        }
        libraryRefresh = (vault.root, task)
    }
    private func indexCloudNotes(_ entries: [Note], in vault: Vault) {
        guard cloudIndexing == nil, !entries.isEmpty else { return }
        let reader = readSwitchNote
        // Warm a bounded working set even with the picker closed. Explicit opens
        // use their own user-initiated queue and never wait for a utility slot.
        cloudIndexing = Task { [weak self] in
            var next = 0
            await withTaskGroup(of: (Note, Note?).self) { group in
                @MainActor func submit() {
                    guard !Task.isCancelled, next < entries.count,
                          next < 40 || self?.popover.isShown == true else { return }
                    let entry = entries[next]; next += 1
                    group.addTask(priority: .utility) {
                        (entry, await Self.readPickedNote(entry, in: vault, using: reader, qos: .utility))
                    }
                }
                for _ in 0..<4 { submit() }
                var paint: Task<Void, Never>?
                defer { paint?.cancel() }
                while let (entry, fresh) = await group.next() {
                    guard !Task.isCancelled, let self, self.vault?.root == vault.root else { group.cancelAll(); break }
                    submit()
                    guard let fresh, entry.hasOnlyFilename || fresh.id == entry.id,
                          let row = self.libraryCache?.notes.firstIndex(where: { $0.needsDownload && $0.url == entry.url }) else { continue }
                    if self.libraryRefresh?.root == vault.root { self.changesDuringScan[fresh.id] = .upsert(fresh) }
                    self.libraryCache?.notes[row] = fresh
                    if self.popover.isShown && paint == nil {
                        paint = Task { [weak self] in
                            try? await Task.sleep(for: .milliseconds(150))
                            guard !Task.isCancelled, self?.vault?.root == vault.root else { return }
                            self?.publishDownloads()
                            paint = nil
                        }
                    }
                }
            }
            guard !Task.isCancelled, let self, self.vault?.root == vault.root else { return }
            self.cloudIndexing = nil
            self.publishDownloads()
        }
    }
    private func publishDownloads() {
        guard let rows = libraryCache?.notes else { return }
        let left = rows.lazy.filter(\.needsDownload).count
        if popover.isShown { library.notes = rows }
        if libraryRefresh == nil {
            library.notice = left == 0 ? nil : cloudIndexing == nil ? "\(left) in iCloud · Open to retry" : "iCloud · \(rows.count - left) of \(rows.count) available"
        }
        if note == nil && left < rows.count && !saveStatus.error { setStatus("Press ⌘K to choose a note") }
    }
    nonisolated private static func readPickedNote(_ entry: Note, in vault: Vault,
                                                    using reader: @Sendable @escaping (Note, Vault) -> Note?, qos: DispatchQoS.QoSClass) async -> Note? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: qos).async { continuation.resume(returning: reader(entry, vault)) }
        }
    }
    private func choose(_ entry: Note) {
        // Don't leave the closing picker over the newly visible editor.
        popover.animates = false
        popover.performClose(nil)
        switchError = nil
        pendingSwitch = nil
        if note?.id == entry.id { restoreFocus(); return }
        guard let vault, !busy else { return }
        let request = UUID(), origin = key, reader = readSwitchNote
        let selectedAt = ContinuousClock.now
        pendingSwitch = request
        // Don't hold the save/quit lock during a potentially stalled iCloud read.
        Task { [weak self] in
            let fresh = await Self.readPickedNote(entry, in: vault, using: reader, qos: .userInitiated)
            guard let self, self.pendingSwitch == request else { return }
            let readEnded = ContinuousClock.now
            guard self.key == origin, self.vault?.root == vault.root, !self.busy else {
                self.pendingSwitch = nil; return
            }
            guard let fresh, entry.hasOnlyFilename || fresh.id == entry.id else {
                self.pendingSwitch = nil
                self.switchError = "Note moved or unavailable. Reopen search."; return
            }
            self.run {
                self.window.committingSwitch = true
                self.pendingSwitch = nil
                defer {
                    self.window.committingSwitch = false
                    self.renderStatus()
                    if self.window.isKeyWindow { self.restoreFocus() }
                }
                _ = self.window.makeFirstResponder(nil)
                try await self.flush()
                let savedAt = ContinuousClock.now
                try await self.present(fresh, inTitle: false)
                if entry.needsDownload || !entry.sameRevision(as: fresh) {
                    self.updateLibrary(fresh.id, .upsert(fresh), in: vault)
                }
                if self.test, fresh.title.hasPrefix("Switch benchmark") {
                    let mountedAt = ContinuousClock.now
                    _ = try await self.editor.ask("return new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve(true))))")
                    print("BENCH switch: read=\(readEnded - selectedAt) save=\(savedAt - readEnded) mount=\(mountedAt - savedAt) frame=\(ContinuousClock.now - selectedAt)")
                }
            }
        }
    }
    private func trash(_ entry: Note) {
        guard !entry.needsDownload else {
            library.notice = "Open this iCloud note before moving it to Trash"
            return
        }
        popover.performClose(nil)
        let alert = NSAlert(); alert.messageText = "Move ‘\(entry.displayTitle)’ to Trash?"
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Move to Trash")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        run {
            try await self.flush()
            guard let vault = self.vault else { return }
            try vault.trash(self.note?.id == entry.id ? (self.note ?? entry) : entry)
            self.updateLibrary(entry.id, .remove, in: vault)
            if self.note?.id == entry.id {
                let replacement = try vault.list().first ?? vault.create(template: self.preferences.template, location: self.preferences.location)
                self.updateLibrary(replacement.id, .upsert(replacement), in: vault)
                try await self.present(replacement, inTitle: true)
            }
        }
    }
    @objc private func togglePin() { preferences.pinned.toggle(); updateAppearance() }
    @objc private func editStart() { showTimeEditor(.start) }
    @objc private func editEnd() { showTimeEditor(.end) }
    private func showTimeEditor(_ edge: InlineTimeEditor.Edge) {
        guard let note, !busy || test else { return }
        if timeEditor.edge == edge { dismissTimeEditor(); return }
        mastheadHeight.constant = InlineTimeEditor.expandedHeaderHeight
        timeEditor.begin(edge, note: note)
    }
    private func dismissTimeEditor(restore: Bool = true) {
        let edge = timeEditor.edge
        timeEditor.dismiss(); mastheadHeight.constant = 101
        if restore, let edge, window.isKeyWindow {
            window.makeFirstResponder(edge == .start ? startButton : endButton)
        }
    }
    private func saveTimestamp(_ edge: InlineTimeEditor.Edge, date: Date?) -> Bool {
        guard var current = note else { return false }
        switch edge {
        case .start:
            guard let date, current.ended.map({ date <= $0 }) ?? true else { return false }
            guard date != current.created else { return true }
            current.created = date; rename = true
        case .end:
            guard date.map({ $0 >= current.created }) ?? true else { return false }
            guard date != current.ended else { return true }
            current.ended = date
        }
        note = current; updateMetadata(); edit(); return true
    }
    @objc private func toggleBackground() {
        preferences.showBackground.toggle(); updateAppearance()
    }
    @objc private func switchVault() {
        run { if let url = self.chooseFolder() { try await self.openVault(url) } }
    }
    @objc private func iCloudVault() {
        run {
            guard FileManager.default.fileExists(atPath: Preferences.iCloud.path) else { self.setStatus("Enable iCloud Drive first", error: true); return }
            let alert = NSAlert(); alert.messageText = "Open iCloud Drive/Vellum?"
            alert.informativeText = "Your existing vault stays where it is. To open the same notes in iCloud, copy them to this folder in Finder first."
            alert.addButton(withTitle: "Open"); alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { try await self.openVault(Preferences.iCloud.appendingPathComponent("Vellum")) }
        }
    }
    @objc private func revealFile() { if let url = note?.url { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    @objc private func revealVault() { if let root = vault?.root { NSWorkspace.shared.open(root) } }
    @objc private func reloadNote() {
        run {
            if let saving = self.saving { _ = try? await saving.value }
            guard let current = self.note, let vault = self.vault else { return }
            guard let fresh = try await Task.detached(priority: .userInitiated, operation: {
                if let found = vault.readNote(at: current.url), found.id == current.id { return found }
                return try vault.index().notes.first { $0.id == current.id }
            }).value else { return }
            if let snapshot = try? await self.editor.snapshot() { self.received(snapshot) }
            if self.dirty {
                let alert = NSAlert(); alert.messageText = "Discard unsaved changes?"
                alert.informativeText = "Export a Markdown copy first if you want to keep the draft."
                alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Reload from Disk")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            self.cancelAutosave()
            try await self.present(fresh, inTitle: self.nextFocusTitle)
        }
    }
    @objc private func exportFile() {
        run {
            // Export remains available if the current draft cannot be saved because of an external edit.
            if let snapshot = try? await self.editor.snapshot() { self.received(snapshot) }
            guard let note = self.note else { return }
            let panel = NSSavePanel(); panel.nameFieldStringValue = note.displayTitle.replacingOccurrences(of: "/", with: "-") + ".md"
            if panel.runModal() == .OK, let url = panel.url {
                guard url.resolvingSymlinksInPath().lastPathComponent != note.url.lastPathComponent ||
                        url.deletingLastPathComponent().resolvingSymlinksInPath() != note.url.deletingLastPathComponent().resolvingSymlinksInPath() else {
                    self.setStatus("Export to a different file", error: true); return
                }
                try Data(note.body.utf8).write(to: url, options: .atomic)
            }
        }
    }
    @objc private func settings() { show(); showOptions() }
    @objc private func showOptions() {
        let menu = NSMenu(); menu.addItem(command("Reveal Note in Finder", #selector(revealFile)))
        menu.addItem(command("Open Vault in Finder", #selector(revealVault)))
        menu.addItem(command("Export Markdown…", #selector(exportFile)))
        menu.addItem(command("Reload Note from Disk…", #selector(reloadNote)))
        menu.addItem(command("Edit Start Time…", #selector(editStart)))
        menu.addItem(command("Edit End Time…", #selector(editEnd)))
        let background = command("Show Background Through Glass", #selector(toggleBackground))
        background.state = preferences.showBackground ? .on : .off
        menu.addItem(background)
        menu.addItem(.separator()); menu.addItem(command("Open Vault Folder…", #selector(switchVault)))
        menu.addItem(command("Open iCloud Vault…", #selector(iCloudVault)))
        menu.addItem(.separator())
        let pin = command("Keep on Top", #selector(togglePin)); pin.state = preferences.pinned ? .on : .off; menu.addItem(pin)
        if allowsGlobalShortcut {
            let auto = command("New Note on Global Shortcut", #selector(toggleAuto)); auto.state = preferences.newOnHotkey ? .on : .off; menu.addItem(auto)
            menu.addItem(command(hotkeyActive ? "Global Shortcut (\(preferences.hotkey))…" : "Set Global Shortcut…", #selector(changeHotkey)))
        }
        let appearance = NSMenuItem(title: "Appearance", action: nil, keyEquivalent: ""); let styles = NSMenu()
        for theme in ["system", "light", "dark"] {
            let item = command(theme.capitalized, #selector(changeTheme(_:))); item.representedObject = theme
            item.state = preferences.theme == theme ? .on : .off; styles.addItem(item)
        }
        styles.addItem(.separator()); styles.addItem(command(preferences.fontFamily == "serif" ? "Use System Sans" : "Use Serif", #selector(toggleFont)))
        styles.addItem(command("Larger Text", #selector(larger), "+")); styles.addItem(command("Smaller Text", #selector(smaller), "-"))
        appearance.submenu = styles; menu.addItem(appearance)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: menuButton.bounds.height + 3), in: menuButton)
    }
    @objc private func changeHotkey() {
        guard allowsGlobalShortcut else { return }
        let field = NSTextField(string: preferences.hotkey); field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        let alert = NSAlert(); alert.messageText = "Global shortcut"; alert.informativeText = "For example: Command+Shift+. or Option+N."
        alert.accessoryView = field; alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !hotkeyActive || preferences.hotkey != value else { return }
        if hotkey.set(value) { hotkeyActive = true; preferences.hotkey = value; setStatus("Shortcut updated") }
        else { setStatus("Shortcut unavailable or unsupported", error: true) }
    }
    @objc private func toggleAuto() { preferences.newOnHotkey.toggle() }
    @objc private func changeTheme(_ sender: NSMenuItem) { if let theme = sender.representedObject as? String { preferences.theme = theme; updateAppearance() } }
    @objc private func toggleFont() { preferences.fontFamily = preferences.fontFamily == "serif" ? "sans" : "serif"; updateAppearance() }
    @objc private func larger() { preferences.fontSize += 1; updateAppearance() }
    @objc private func smaller() { preferences.fontSize -= 1; updateAppearance() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func closeCommand() { hide() }
    @objc private func saveCommand() { run { try await self.flush() } }
    private func command(_ label: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: label, action: action, keyEquivalent: key); item.target = self; return item
    }
    private func makeMenu() {
        let root = NSMenu(); let app = NSMenu(); let file = NSMenu(title: "File"); let edit = NSMenu(title: "Edit")
        app.addItem(command("Settings…", #selector(settings), ",")); app.addItem(.separator()); app.addItem(command("Quit Vellum", #selector(quit), "q"))
        file.addItem(command("New Note", #selector(newNote), "n")); file.addItem(command("Find Notes", #selector(findNotes), "k"))
        file.addItem(command("Find Notes…", #selector(findNotes), "p")); file.addItem(command("Save", #selector(saveCommand), "s"))
        file.addItem(command("Close Quick Note", #selector(closeCommand), "w"))
        file.addItem(command("Minimize Quick Note", #selector(minimizeQuickNote), "m"))
        for (label, sel, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: label, action: Selector(sel), keyEquivalent: key)
        }
        for menu in [app, file, edit] { let item = NSMenuItem(); root.addItem(item); item.submenu = menu }
        NSApp.mainMenu = root
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if window != nil { show() }
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !busy else { return .terminateCancel }
        busy = true
        Task {
            do { try await flush(); sender.reply(toApplicationShouldTerminate: true) }
            catch { busy = false; report(error); sender.reply(toApplicationShouldTerminate: false) }
        }
        return .terminateLater
    }

    private func failTest(_ message: String) -> Never {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1)
    }
    private func smokeTest(screenshot: String?) async throws {
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "Vellum smoke test", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
            print("PASS: \(message)")
        }
        guard let vault, let original = note else { failTest("isolated launch did not create a note") }
        note?.body = String(repeating: "text 中文 ", count: 100_000)
        let countStart = ContinuousClock.now
        updateWordCount()
        let blocked = ContinuousClock.now - countStart
        print("BENCH large word count UI: \(blocked)")
        try check(blocked < .milliseconds(16), "Long documents do not block the main thread for word counts")
        note = original; updateWordCount()
        try await Task.sleep(for: .milliseconds(100))
        try check(noteInfo.stringValue == "0 words", "Late counts cannot leak across switches")
        let leading = try await editor.ask("""
            const api = vellumEditor, m = window.__muya;
            const body = '- [x] First\\n\\t- [ ] Nested';
            api.load({key:'leading-test',body});
            const list = m.getState(), container = document.querySelector('.mu-container');
            const initial = list.map(x=>x.name).join(',');
            const gap = container.querySelector('li p').getBoundingClientRect().top - container.getBoundingClientRect().top;
            const press = (el,key) => {
                el = el.querySelector('[contenteditable=true],.mu-paragraph-content') || el;
                const text = document.createTreeWalker(el,NodeFilter.SHOW_TEXT).nextNode() || el;
                document.getSelection().setBaseAndExtent(text,0,text,0);
                el.dispatchEvent(new KeyboardEvent('keydown',{key,code:key,bubbles:true,cancelable:true}));
                m.flush();
            };
            const check = (selector, key) => {
                m.setContent([{name:'paragraph',text:''},...structuredClone(list)]);
                const target = container.querySelector(selector);
                press(target,key);
                return JSON.stringify(m.getState()) === JSON.stringify(list);
            };
            const first = check(':scope > p','Backspace');
            const second = check('li p','Backspace');
            const forward = check(':scope > p','Delete');
            m.undo(); m.flush();
            const undo = m.getState()[0].name === 'paragraph' && m.getState()[0].text === '' && m.getState().length === 2;
            m.setContent([{name:'paragraph',text:'keep'},...structuredClone(list)]);
            press(container.querySelector(':scope > p'),'Backspace');
            const safe = m.getState()[0].text === 'keep';
            m.setContent([{name:'paragraph',text:''}]);
            press(container.querySelector(':scope > p'),'Backspace');
            const single = m.getState().length === 1;
            return {initial,gap,first,second,forward,undo,safe,single};
            """) as? [String:Any] ?? [:]
        print("LEADING",leading)
        try check(leading["undo"] as? Bool == true && leading["safe"] as? Bool == true && leading["single"] as? Bool == true,
                  "Blank removal supports undo and leaves a nonempty or sole paragraph intact")
        try check((leading["gap"] as? Double ?? 100) <= 11, "First task starts at the normal editor inset")
        try check(leading["first"] as? Bool == true && leading["second"] as? Bool == true && leading["forward"] as? Bool == true,
                  "Deleting an empty first paragraph preserves the checked list and nested items")
        try await present(original, inTitle: true)
        title.stringValue = "中文 title — only in frontmatter"
        textDidChange(Notification(name: NSText.didChangeNotification, object: title.text))
        try check(title.text.focusRingType == .none && !title.text.drawsBackground && title.text.isEditable,
                  "Title remains editable without a highlighted input area")
        window.contentView?.layoutSubtreeIfNeeded()
        func titlePosition() -> [NSRect] {
            [title, title.text, startButton!, endButton!, editor.view].map { $0.convert($0.bounds, to: nil) }
        }
        let initial = titlePosition()
        title.focusAtEnd(in: window)
        window.contentView?.layoutSubtreeIfNeeded()
        try check(window.firstResponder === title.text && initial == titlePosition(), "Focusing the title leaves its text origin, chips and editor fixed")
        let caretAtEnd = NSRange(location: title.stringValue.utf16.count, length: 0)
        title.text.insertText(" ✓", replacementRange: caretAtEnd)
        try check(title.stringValue.hasSuffix(" ✓") && note?.title == title.stringValue, "The focused inline title accepts TextKit edits")
        window.makeFirstResponder(nil)
        try await flush()
        let saved = try vault.list().first { $0.id == original.id }
        try check(saved?.title == title.stringValue && saved?.body.isEmpty == true, "Native title changes never enter the Markdown body")

        let fresh = try vault.create(template: .quick)
        let oldKey = key
        try await present(fresh, inTitle: true)
        received(.init(key: oldKey, body: "late message from previous editor"))
        try await flush()
        let freshSnapshot = try await editor.snapshot()
        try check(freshSnapshot?.body.isEmpty == true && note?.body.isEmpty == true && note?.title.isEmpty == true,
                  "New note is blank; stale edits cannot cross note switches")

        var bodyMatch = original; bodyMatch.body = "Field notes about acoustics"
        var titleMatch = fresh; titleMatch.title = "Acoustics"; titleMatch.body = "Studio measurements"
        titleMatch.created = bodyMatch.created.addingTimeInterval(-86_400)
        library.notes = [bodyMatch, titleMatch]
        _ = library.view
        library.search.stringValue = "acoustics"
        library.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: library.search))
        let navigator = NSTextView()
        var openedID: String?
        let open = library.open
        library.open = { openedID = $0.id }
        _ = library.control(library.search, textView: navigator, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try check(openedID == fresh.id, "Search prioritizes title matches; Return opens the selected note")
        _ = library.control(library.search, textView: navigator, doCommandBy: #selector(NSResponder.moveDown(_:)))
        _ = library.control(library.search, textView: navigator, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try check(openedID == original.id, "Down and Return can open a body-only match")
        let remove = library.remove
        var removedID: String?
        library.remove = { removedID = $0.id }
        popover.animates = false
        popover.show(relativeTo: notesButton.bounds, of: notesButton, preferredEdge: .minY)
        guard let searchWindow = library.view.window,
              let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                             windowNumber: searchWindow.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51) else {
            throw NSError(domain: "Library shortcut smoke test setup", code: 1)
        }
        searchWindow.makeFirstResponder(library.search)
        NSApp.sendEvent(shortcut)
        try check(removedID == original.id && library.search.stringValue == "acoustics", "Command-Backspace requests Trash for the selected note, not search text")
        removedID = nil
        searchWindow.makeFirstResponder(library.table)
        NSApp.sendEvent(shortcut)
        try check(removedID == original.id, "Command-Backspace works with the results table focused")
        library.search.stringValue = "no such note xyz"
        library.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: library.search))
        try check(library.numberOfRows(in: library.table) == 0 && !library.empty.isHidden, "Search shows an explicit no-results state")
        removedID = nil
        NSApp.sendEvent(shortcut)
        try check(removedID == nil, "Command-Backspace with no matching note does not request Trash")
        popover.performClose(nil)
        library.remove = remove
        library.open = open

        let realScan = scanNotes
        // Keep the read pending until the real AppKit close/reopen cycle finishes.
        let resumeScan = DispatchSemaphore(value: 0)
        scanNotes = { vault, cached in
            guard resumeScan.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileReadUnknown) }
            return try realScan(vault, cached)
        }
        findNotes()
        try check(popover.animates == !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  "Command-K uses native motion unless Reduce Motion is enabled")
        try check(library.view.window?.firstResponder === library.search.currentEditor() && library.search.currentEditor() != nil,
                  "Search accepts text before the opening animation completes")
        try check(popover.isShown, "Command-K opens the picker immediately without awaiting a save or vault scan")
        try await Task.sleep(nanoseconds: 70_000_000)
        try check(library.notice == "Refreshing notes…", "Picker is interactive while its background scan is pending")
        findNotes()
        for _ in 0..<160 where popover.isShown { try await Task.sleep(for: .milliseconds(5)) }
        try check(!popover.isShown && libraryRefresh != nil, "Command-K closes the picker while a slow disk read is pending")
        findNotes()
        guard let field = library.search.currentEditor() as? NSTextView else { failTest("Picker did not restore focus") }
        field.insertText("no such note xyz", replacementRange: field.selectedRange())
        resumeScan.signal()
        await libraryRefresh?.task.value
        try check(library.search.stringValue == "no such note xyz" && library.numberOfRows(in: library.table) == 0,
                  "Background refresh respects the current search query")
        library.focusSearch()
        try check(library.notice == nil && library.numberOfRows(in: library.table) > 0, "Background scan populates the open picker")
        popover.performClose(nil)
        scanNotes = realScan

        let nested = """
            Small ideas to carry into next week.

            ### Before Friday

            - [ ] Review the recording setup
            \t- [x] Check microphone levels
            \t\t- [ ] Level three
            - [ ] Next task

            - References
              - [ ] Read the field notes

            """
        var sample = fresh; sample.title = "Studio notebook"; sample.body = nested; sample.location = "Edinburgh"
        try vault.save(&sample)
        try await present(sample, inTitle: false)
        let layout = try await editor.ask("""
            return Array.from(document.querySelectorAll('li.mu-task-list-item')).map(li => {
                const p = li.querySelector(':scope > p') || li;
                const marker = li.querySelector(':scope > .mu-task-list-checkbox');
                return { label: p.textContent.trim(), x: p.getBoundingClientRect().left,
                    markerX: marker.getBoundingClientRect().right, markerW: marker.getBoundingClientRect().width,
                    radius: getComputedStyle(marker).borderTopLeftRadius,
                    before: getComputedStyle(marker, '::before').display,
                    strike: getComputedStyle(p).textDecorationLine };
            });
            """) as? [[String: Any]] ?? []
        try check(layout.count == 5, "WebKit renders five TODOs, including a TODO below an ordinary bullet")
        try check(layout.allSatisfy { $0["radius"] as? String == "5px" && $0["before"] as? String == "none" }, "TODOs use the React version’s 5 px corner radius and no Muya dot")
        try check(layout[1]["strike"] as? String == "line-through" && layout[0]["strike"] as? String == "none", "Only completed TODO text is struck through")
        let xs = layout.compactMap { $0["x"] as? Double }
        let gutter = layout.allSatisfy { ($0["markerW"] as? Double ?? 0) >= 15 && ($0["markerX"] as? Double ?? 999) < ($0["x"] as? Double ?? 0) }
        try check(xs.count == 5 && xs[0] < xs[1] && xs[1] < xs[2] && xs[0] == xs[3] && gutter,
                  "TODO text indents by depth with a separate checkbox gutter: \(xs)")
        try await flush()
        let untouched = try vault.list().first { $0.id == fresh.id }
        try check(untouched?.body == nested, "Unedited mixed indentation is preserved on disk")
        _ = try await editor.ask("document.querySelectorAll('li.mu-task-list-item > .mu-task-list-checkbox')[2].click(); return true")
        try await flush()
        let updated = try vault.list().first { $0.id == fresh.id }
        try check(updated?.body.contains("\t\t- [x] Level three") == true, "Checking an indented TODO saves one tab per nesting level")
        func indent(shift: Bool) async throws {
            _ = try await editor.ask("""
                const p = [...document.querySelectorAll('li.mu-task-list-item > p')].find(p => p.textContent === 'Next task');
                const text = document.createTreeWalker(p, NodeFilter.SHOW_TEXT).nextNode();
                const selection = document.getSelection();
                selection.setBaseAndExtent(text, 0, text, 0);
                p.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', code: 'Tab', shiftKey: shift, bubbles: true, cancelable: true }));
                return true;
                """, arguments: ["shift": shift])
            try await flush()
        }
        try await indent(shift: false)
        try check(note?.body.contains("\n\t- [ ] Next task") == true, "Tab indents a TODO and saves it as Markdown")
        try await indent(shift: true)
        try check(note?.body.contains("\n- [ ] Next task") == true, "Shift-Tab restores the outer level")
        func capture(_ number: Int, _ path: String) async throws {
            try await Task.sleep(nanoseconds: 450_000_000)
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-l", String(number), path]
            try process.run(); process.waitUntilExit()
            try check(process.terminationStatus == 0 && FileManager.default.fileExists(atPath: path), "Captured \(URL(fileURLWithPath: path).lastPathComponent)")
        }
        let directory = screenshot.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
        preferences.theme = "light"; updateAppearance()
        try check(window.standardWindowButton(.closeButton)?.isHidden != false && window.standardWindowButton(.zoomButton)?.isHidden != false && window.standardWindowButton(.miniaturizeButton)?.isHidden != false,
                  "Traffic lights are hidden")
        try check(minimizeButton.window === window && minimizeButton.frame.width >= 38, "Minimize has a larger, accessible hit target")
        toggleBackground(); try check(editor.view.alphaValue == 1, "Reader can turn off editor translucency")
        toggleBackground()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            try check(editor.view.alphaValue < 0.75 && backdrop.alphaValue == 1, "Editor and system blur composite separately over the actual backdrop")
        }
        let windowCount = NSApp.windows.filter(\.isVisible).count
        editEnd()
        try check(timeEditor.edge == .end && timeEditor.window === window && NSApp.windows.filter(\.isVisible).count == windowCount,
                  "End date opens inline, without another window")
        timeEditor.dateValue = sample.created.addingTimeInterval(-600); timeEditor.commit()
        try check(timeEditor.edge == .end && note?.ended == nil, "Invalid end time keeps the editor open without writing")
        let endDate = sample.created.addingTimeInterval(1_800)
        timeEditor.dateValue = endDate; timeEditor.commit()
        try await flush()
        try check(abs(note?.ended?.timeIntervalSince(endDate) ?? 10) < 0.002 && timeEditor.isHidden, "Editing the end time saves and collapses inline controls")
        let dated = try vault.list().first(where: { $0.id == sample.id })
        try check(abs(dated?.ended?.timeIntervalSince(endDate) ?? 10) < 0.002, "Edited end time survives a vault read-back")
        editEnd(); timeEditor.clear()
        try await flush()
        try check(note?.ended == nil, "End time can be cleared explicitly")
        let previousStart = note!.created
        editStart()
        try check(timeEditor.edge == .start && timeEditor.window === window && NSApp.windows.filter(\.isVisible).count == windowCount,
                  "Start date opens inline, without another window")
        timeEditor.dateValue = previousStart.addingTimeInterval(-120)
        timeEditor.cancel()
        try check(note?.created == previousStart && timeEditor.isHidden, "Cancel closes the time editor without writing")
        editStart()
        let nextStart = previousStart.addingTimeInterval(-3_600)
        timeEditor.dateValue = nextStart; timeEditor.commit()
        try await flush()
        if let renamed = try vault.list().first(where: { $0.id == sample.id }) {
            try check(abs(renamed.created.timeIntervalSince(nextStart)) < 0.002 && renamed.url.lastPathComponent != sample.url.lastPathComponent,
                      "Edited start date persists with the original timestamp-based filename rule")
            sample = renamed
        } else { try check(false, "Edited note exists on disk") }
        if let screenshot {
            var parity = sample
            parity.title = "Home (Study Room)"
            parity.location = "Edinburgh, Scotland, United Kingdom"
            parity.ended = parity.created.addingTimeInterval(3600)
            parity.body = "- [x] Review the final draft\n- [x] Organize research notes\n- [x] Prepare tomorrow’s checklist\n"
            preferences.fontFamily = "serif"; updateAppearance()
            try await present(parity, inTitle: false)
            window.contentView?.layoutSubtreeIfNeeded()
            try check(state.bounds.width + 0.5 >= state.intrinsicContentSize.width, "Saved label fits inside the glass status capsule")
            try check(startButton.frame.maxX < endButton.frame.minX && endButton.completed, "Original-style start and completed end chips do not overlap")
            for chip in [startButton!, endButton!] {
                let icon = chip.chipIconRect(), label = chip.chipLabelRect()
                try check(icon.minX == 10 && label.minX - icon.maxX == 6 && chip.bounds.maxX - label.maxX == 10,
                          "Timestamp chip has 10 pt side insets and a 6 pt icon gap")
            }
            if #available(macOS 26, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                var ancestor = notesButton.superview
                while let candidate = ancestor, !(candidate is NSGlassEffectView) { ancestor = candidate.superview }
                // NSButton's alignment rect is slightly narrower than its frame on macOS 26.
                try check(ancestor is NSGlassEffectView && abs(notesButton.frame.width - 29) < 1 && notesButton.frame.height >= 26,
                          "Toolbar uses native Liquid Glass and retains normal button hit targets")
            }
            try await capture(window.windowNumber, screenshot)
            editEnd()
            if let directory { try await capture(window.windowNumber, directory.appendingPathComponent("dates.png").path) }
            timeEditor.cancel()
            preferences.fontFamily = "sans"; updateAppearance()
            try await present(sample, inTitle: false)
        }
        preferences.theme = "dark"; updateAppearance()
        try await Task.sleep(nanoseconds: 120_000_000)
        let darkPaper = try await editor.ask("return getComputedStyle(document.body).backgroundColor") as? String
        try check(darkPaper == "rgb(28, 28, 32)", "WebKit applies the original graphite palette")
        if let directory { try await capture(window.windowNumber, directory.appendingPathComponent("dark.png").path) }
        var longPaper = sample
        longPaper.body = String(repeating: "Scroll test paragraph.\n\n", count: 90)
        try await present(longPaper, inTitle: false)
        for theme in ["dark", "light", "system"] {
            preferences.theme = theme; updateAppearance()
            try await Task.sleep(for: .milliseconds(100))
            let hidden = try await editor.ask("""
                const root = document.scrollingElement;
                const invisible = () => CSS.supports('scrollbar-width', 'none')
                    ? getComputedStyle(root).scrollbarWidth === 'none'
                    : getComputedStyle(root, '::-webkit-scrollbar').display === 'none';
                root.scrollTop = 0;
                await new Promise(requestAnimationFrame);
                if (!invisible() || root.clientWidth !== innerWidth) return false;
                root.scrollTop = 450;
                await new Promise(requestAnimationFrame);
                return invisible() && root.scrollTop > 0 && root.clientWidth === innerWidth
                    && !['hidden','clip'].includes(getComputedStyle(root).overflowY);
                """) as? Bool
            if let directory { try await capture(window.windowNumber, directory.appendingPathComponent("scroll-\(theme).png").path) }
            try check(hidden == true, "No visible scrollbar or gutter while scrolling in \(theme) mode")
        }
        preferences.theme = "light"; updateAppearance()
        try await present(sample, inTitle: false)
        library.currentID = fresh.id
        var longTitle = titleMatch; longTitle.title = "Acoustics and recording notes with an unusually long title that should truncate"
        library.notes = [bodyMatch, longTitle, note!]
        popover.animates = false
        popover.show(relativeTo: notesButton.bounds, of: notesButton, preferredEdge: .minY)
        library.search.stringValue = "acoustics"
        library.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: library.search))
        try check(popover.isShown, "Native search popover opens at the toolbar button")
        if let directory, let searchWindow = library.view.window {
            try await capture(searchWindow.windowNumber, directory.appendingPathComponent("search.png").path)
        }
        popover.performClose(nil)
        let initialFrame = window.frame
        window.setContentSize(NSSize(width: 380, height: 430))
        var narrow = sample
        narrow.title = "A long note title that should never overlap any of the window controls"
        narrow.body += "\n\n" + String(repeating: "LongUnbrokenWord", count: 14)
        try await present(narrow, inTitle: false)
        let fits = try await editor.ask("return document.documentElement.scrollWidth <= window.innerWidth") as? Bool
        try check(fits == true, "A long unbroken paragraph fits the minimum window width without horizontal scrolling")
        if let directory { try await capture(window.windowNumber, directory.appendingPathComponent("narrow.png").path) }
        window.setFrame(initialFrame, display: true)
        if let directory, let desktop = NSScreen.screens.first,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            // A window-only screenshot omits the desktop. Measure a real screen patch with a controlled backdrop.
            let fixture = NSWindow(contentRect: window.frame, styleMask: .borderless, backing: .buffered, defer: false)
            fixture.level = window.level
            let testView = NSView(); testView.wantsLayer = true; fixture.contentView = testView
            defer { fixture.orderOut(nil) }
            let region = "\(Int(window.frame.midX)-10),\(Int(desktop.frame.maxY - window.frame.minY)-82),20,20"
            func sampleBehind(_ color: NSColor, name: String, striped: Bool = false, expectBlur: Bool = true, seamY: CGFloat? = nil) async throws -> NSColor {
                fixture.backgroundColor = color; testView.layer?.backgroundColor = color.cgColor
                testView.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                if striped {
                    for x in stride(from: 0, to: Int(fixture.frame.width), by: 8) {
                        let stripe = CALayer()
                        stripe.frame = CGRect(x: CGFloat(x), y: 0, width: 4, height: fixture.frame.height)
                        stripe.backgroundColor = NSColor.white.cgColor
                        testView.layer?.addSublayer(stripe)
                    }
                }
                fixture.order(.below, relativeTo: window.windowNumber)
                try await Task.sleep(nanoseconds: 400_000_000)
                let path = directory.appendingPathComponent(name + ".png").path
                let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                let area = seamY.map { "\(Int(window.frame.minX) + 8),\(Int(desktop.frame.maxY - $0)-5),8,10" } ?? region
                process.arguments = ["-x", "-R" + area, path]
                try process.run(); process.waitUntilExit()
                guard let image = NSImage(contentsOfFile: path), let data = image.tiffRepresentation,
                      let bitmap = NSBitmapImageRep(data: data),
                      let pixel = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else {
                    throw NSError(domain: "Glass capture", code: 1)
                }
                if striped {
                    let y = bitmap.pixelsHigh / 2
                    let reds = (0..<bitmap.pixelsWide).compactMap { bitmap.colorAt(x: $0, y: y)?.usingColorSpace(.sRGB)?.redComponent }
                    let spread = (reds.max() ?? 1) - (reds.min() ?? 0)
                    try check(expectBlur ? spread < 0.045 : spread > 0.15,
                              "Stripes with blur \(expectBlur ? "enabled" : "removed") (red range: \(spread))")
                }
                if seamY != nil {
                    let x = bitmap.pixelsWide / 2
                    let top = bitmap.colorAt(x: x, y: 2)?.usingColorSpace(.sRGB) ?? .black
                    let bottom = bitmap.colorAt(x: x, y: bitmap.pixelsHigh - 3)?.usingColorSpace(.sRGB) ?? .white
                    let difference = max(abs(top.redComponent - bottom.redComponent), abs(top.greenComponent - bottom.greenComponent), abs(top.blueComponent - bottom.blueComponent))
                    try check(difference < 0.035, "\(name) uses the same paper color on both sides (RGB delta: \(difference))")
                }
                return pixel
            }
            _ = try await sampleBehind(.black, name: "behind-stripes", striped: true)
            backdrop.isHidden = true
            _ = try await sampleBehind(.black, name: "unblurred-stripes", striped: true, expectBlur: false)
            backdrop.isHidden = false
            let pink = NSColor(srgbRed: 0.88, green: 0.24, blue: 0.43, alpha: 1)
            let blue = NSColor(srgbRed: 0.19, green: 0.44, blue: 0.92, alpha: 1)
            let a = try await sampleBehind(pink, name: "behind-pink")
            let b = try await sampleBehind(blue, name: "behind-blue")
            try check(a.redComponent - b.redComponent > 0.045 && b.blueComponent - a.blueComponent > 0.025,
                      "Screen pixels inside the glass follow the real background (red \(a.redComponent) → \(b.redComponent); blue \(a.blueComponent) → \(b.blueComponent))")
            let frame = window.convertToScreen(editor.view.convert(editor.view.bounds, to: nil))
            _ = try await sampleBehind(blue, name: "title-editor-light", seamY: frame.maxY)
            _ = try await sampleBehind(blue, name: "editor-footer-light", seamY: frame.minY)
            preferences.theme = "dark"; updateAppearance()
            _ = try await sampleBehind(blue, name: "title-editor-dark", seamY: frame.maxY)
            _ = try await sampleBehind(blue, name: "editor-footer-dark", seamY: frame.minY)
            preferences.theme = "light"; updateAppearance()
            toggleBackground()
            let c = try await sampleBehind(pink, name: "solid-pink")
            let d = try await sampleBehind(blue, name: "solid-blue")
            try check(abs(c.redComponent - d.redComponent) < 0.02, "Opaque reading mode blocks the same two backdrops (red \(c.redComponent) → \(d.redComponent))")
            toggleBackground()
        }
        let motion = try await editor.ask("""
            const systemQuery = window.matchMedia;
            try {
                window.matchMedia = () => ({ matches: false });
                vellumEditor.load({ key: 'motion-1', body: 'Test A' });
                const first = document.querySelector('.editor-host').getAnimations()[0];
                vellumEditor.load({ key: 'motion-2', body: 'Test B' });
                const second = document.querySelector('.editor-host').getAnimations()[0];
                window.matchMedia = () => ({ matches: true });
                vellumEditor.load({ key: 'motion-3', body: 'Test C' });
                const frames = first?.effect.getKeyframes();
                return first?.effect.getTiming().duration === 140 && frames?.[0]?.opacity === '0.72' &&
                    frames?.[1]?.opacity === '1' && frames.every(frame => !('transform' in frame)) && second !== first &&
                    document.querySelector('.editor-host').getAnimations().length === 0;
            } finally { window.matchMedia = systemQuery; }
            """) as? Bool
        try check(motion == true, "Notes fade in without moving, rapid switches replace the fade, and Reduce Motion skips it")
        let reuse = try await editor.ask("""
            const muya = window.__muya;
            vellumEditor.load({ key: 'reuse-a', body: '- [ ] Outgoing task' });
            document.querySelector('.mu-task-list-checkbox').click();
            const outgoing = vellumEditor.snapshot();
            vellumEditor.load({ key: 'reuse-b', body: 'Incoming text' });
            window.__muya.undo();
            const incoming = vellumEditor.snapshot();
            return muya === window.__muya && outgoing.body.includes('[x]') && incoming.key === 'reuse-b' && incoming.body === 'Incoming text';
            """) as? Bool
        try check(reuse == true, "The reused editor flushes the old note and has no cross-note undo history")
        try await present(sample, inTitle: false)
        let cacheSafe = try await editor.ask("""
            const api = vellumEditor, muya = window.__muya;
            const original = muya.setContent;
            let cached = false;
            const body = '- [ ] Keep unchecked\\n'.repeat(80);
            try {
                api.load({ key: 'cache-1', body });
                document.querySelector('.mu-task-list-checkbox').click();
                const changed = api.snapshot().body.includes('[x]');
                api.load({ key: 'cache-2', body: 'Another note' });
                muya.setContent = function(input, ...rest) {
                    cached = Array.isArray(input); return original.call(this, input, ...rest);
                };
                api.load({ key: 'cache-3', body });
                return changed && cached && api.snapshot().body === body && !document.querySelector('.mu-task-list-checkbox:checked');
            } finally { muya.setContent = original; }
            """) as? Bool
        try check(cacheSafe == true, "Repeated Markdown reuses parsed blocks without sharing edited state")
        try await present(sample, inTitle: false)
        let destination = try vault.create(template: .quick)
        busy = false // Exercise an early return like cancelling a slow reload.
        let reloadTitle = "Edited during reload"
        run {
            self.note?.title = reloadTitle
            self.title.stringValue = reloadTitle
            self.edit()
            await self.saveTask?.value // Let the debounce expire while still busy.
            return
        }
        let reloadDeadline = ContinuousClock.now + .seconds(2)
        while (busy || dirty) && ContinuousClock.now < reloadDeadline { try await Task.sleep(for: .milliseconds(5)) }
        try check(!busy && !dirty && vault.readNote(at: sample.url)?.title == reloadTitle,
                  "Cancelling a slow reload preserves autosave without another edit")
        let switchTitle = "Saved before switching"
        note?.title = switchTitle
        title.stringValue = switchTitle
        edit()
        let initialReader = readSwitchNote
        readSwitchNote = { _, _ in nil }
        choose(destination)
        let failedReadDeadline = ContinuousClock.now + .seconds(2)
        while pendingSwitch != nil && ContinuousClock.now < failedReadDeadline { try await Task.sleep(for: .milliseconds(5)) }
        try check(state.stringValue == "Note moved or unavailable. Reopen search.", "An unavailable note reports a read error")
        readSwitchNote = { url, vault in
            Thread.sleep(forTimeInterval: 0.3)
            return initialReader(url, vault)
        }
        let switchStart = ContinuousClock.now
        choose(destination)
        try check(state.stringValue == "Opening note…", "Retry immediately replaces stale read-error feedback")
        try await Task.sleep(for: .milliseconds(50))
        try check(pendingSwitch != nil && !busy && !window.committingSwitch, "A slow destination read leaves saving and editing available")
        try check(state.stringValue == "Opening note…" && note?.id == sample.id, "Slow reads keep the current note visible with opening feedback")
        note?.title = switchTitle + " during read"
        title.stringValue = switchTitle + " during read"
        edit()
        while (pendingSwitch != nil || busy) && ContinuousClock.now - switchStart < .seconds(2) { try await Task.sleep(for: .milliseconds(5)) }
        readSwitchNote = initialReader
        try check(note?.id == destination.id, "Picker switches to the destination note")
        try check(state.stringValue == "Saved", "Switch completion restores the normal save status")
        try check(vault.readNote(at: sample.url)?.title == switchTitle + " during read", "Picker saves edits made during a slow read before switching")
        let benchBody = (0..<100).map { "### Item \($0)\n\n- [ ] Review the plans for item \($0).\n\n" }.joined()
        var benchA = try vault.create(template: .quick), benchB = try vault.create(template: .quick)
        benchA.title = "Switch benchmark A"; benchA.body = benchBody
        benchB.title = "Switch benchmark B"; benchB.body = benchBody + "Last paragraph B."
        try vault.save(&benchA); try vault.save(&benchB)
        try await present(benchA, inTitle: false)
        for index in 0..<12 {
            let target = index.isMultiple(of: 2) ? benchB : benchA
            choose(libraryCache?.notes.first { $0.id == target.id } ?? target)
            let deadline = ContinuousClock.now + .seconds(4)
            while (pendingSwitch != nil || busy) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            try check(note?.id == target.id && !busy, "Benchmark switched to the selected note")
        }
        let beforeCreate = note?.id
        scanNotes = { vault, cached in
            let old = try realScan(vault, cached)
            Thread.sleep(forTimeInterval: 0.5)
            return old
        }
        refreshLibrary(in: vault)
        try await Task.sleep(for: .milliseconds(80))
        newNote()
        while busy { try await Task.sleep(for: .milliseconds(2)) }
        try check(note?.id != beforeCreate, "New Note opens its newly created document")
        findNotes()
        try check(library.notes.contains(where: { $0.id == note?.id }), "New Note appears in Command-K before a scan finishes")
        await libraryRefresh?.task.value
        try check(library.notes.contains(where: { $0.id == note?.id }), "An older scan cannot remove a newly created note")
        popover.performClose(nil)
        // NSPopover remains shown until the native closing transition finishes.
        for _ in 0..<100 where popover.isShown { try await Task.sleep(for: .milliseconds(5)) }
        try check(!popover.isShown, "Animated picker closes before the next independent scenario")
        let realWrite = writeNote
        writeNote = { vault, draft, rename in
            Thread.sleep(forTimeInterval: 0.2)
            return try realWrite(vault, draft, rename)
        }
        note?.title = "First revision"; title.stringValue = "First revision"; edit()
        let firstWrite = Task { try await save() }
        try await Task.sleep(for: .milliseconds(50))
        try check(saving != nil, "Background save keeps AppKit available during a slow write")
        note?.title = "Newer revision"; title.stringValue = "Newer revision"; edit()
        try await firstWrite.value
        try check(dirty && note?.title == "Newer revision", "A completed write does not overwrite a newer draft")
        try await flush()
        try check(note.flatMap { vault.readNote(at: $0.url) }?.title == "Newer revision", "Second save uses the latest disk revision and preserves edits")
        writeNote = realWrite
        var cloud = try vault.create(template: .quick)
        cloud.title = "Cloud-only search fixture"; cloud.body = "Cloud text"
        try vault.save(&cloud)
        var simulated = Set([cloud.url.path])
        for i in 0..<7 {
            var extra = try vault.create(template: .quick)
            extra.title = "Remote entry \(i)"
            try vault.save(&extra)
            simulated.insert(extra.url.path)
        }
        let paths = simulated
        let cloudPath = cloud.url.path
        scanNotes = { vault, cached in try vault.index(reusing: cached) { paths.contains($0.path) } }
        readSwitchNote = { entry, vault in
            if entry.needsDownload { Thread.sleep(forTimeInterval: 0.3) }
            return initialReader(entry, vault)
        }
        findNotes()
        await libraryRefresh?.task.value
        guard let placeholder = library.notes.first(where: { $0.url.path == cloudPath }) else { failTest("Cloud-only entry missing in Command-K") }
        try check(placeholder.needsDownload && cloudIndexing != nil && !busy, "Command-K lists cloud-only notes immediately without waiting for their contents")
        library.search.stringValue = "Cloud-only search fixture"
        library.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: library.search))
        let downloadStart = ContinuousClock.now
        await cloudIndexing?.value
        let elapsed = ContinuousClock.now - downloadStart
        print("BENCH simulated 8 cloud notes (300ms each): \(elapsed)")
        try check(elapsed < .seconds(1.6) && !library.notes.contains(where: \.needsDownload), "Independent cloud reads overlap and finish")
        try check(library.search.stringValue == "Cloud-only search fixture" && library.numberOfRows(in: library.table) == 1,
                  "An iCloud title becomes searchable without reopening the picker")
        try check(library.notes.filter { $0.url.path == cloudPath }.count == 1, "Downloaded title replaces the placeholder without duplicates")
        choose(placeholder)
        let cloudDeadline = ContinuousClock.now + .seconds(3)
        while (pendingSwitch != nil || busy) && ContinuousClock.now < cloudDeadline { try await Task.sleep(for: .milliseconds(5)) }
        try check(note?.id == cloud.id && note?.body == "Cloud text", "A cloud-only picker row opens the downloaded note")
        scanNotes = realScan; readSwitchNote = initialReader
        try await present(sample, inTitle: false)
        window.orderOut(nil)
        try check(NSApp.activationPolicy() == .regular, "Vellum registers as a regular Dock app")
        try check(!allowsGlobalShortcut && !hotkeyActive, "Isolated smoke runs keep global hotkeys disabled")
        _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
        try check(window.isVisible, "Dock reopen restores the hidden Quick Note window")
    }
}