import AppKit
@main struct Responsiveness {
    @MainActor static func main() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = try Vault(root: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try vault.create(template: .quick)
        let text = String(repeating: "Essay notes 文本 résumé test. ", count: 64)
        for i in 0..<3000 {
            let content = "---\nid: x\(i)\ntitle: Note \(i)\ncreated: 2026-01-01T00:00:00Z\n---\n" + text + (i == 999 ? "needle" : "")
            try Data(content.utf8).write(to: folder.appendingPathComponent("n\(i).md"))
        }
        let start = ContinuousClock.now
        let notes = try vault.index().notes
        let end = ContinuousClock.now
        let target = notes[1000]
        let restored = vault.resume(filename: target.url.lastPathComponent, id: target.id)
        print("resume=\(ContinuousClock.now-end)")
        precondition(restored?.id == target.id && vault.resume(filename: target.url.lastPathComponent, id: "wrong") == nil)
        precondition(vault.resume(filename: "../outside.md", id: target.id) == nil)
        let picker = Library()
        _ = picker.view
        let show = ContinuousClock.now
        picker.notes = notes; picker.notice = "Refreshing"; picker.focusSearch()
        let typed = ContinuousClock.now
        picker.search.stringValue = "needle"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        let returned = ContinuousClock.now
        var opened: String?
        picker.open = { opened = $0.id }
        let field = NSTextView()
        _ = picker.control(picker.search, textView: field, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        while picker.numberOfRows(in: picker.table) != 1 && ContinuousClock.now - returned < .seconds(4) { try await Task.sleep(for: .milliseconds(1)) }
        let done = ContinuousClock.now
        print("rows=\(notes.count) index=\(end-start) setup=\(typed-show) input=\(returned-typed) result=\(done-typed)")
        guard opened == "x999" else { print("FAIL: quick Return lost the search"); exit(1) }
        guard picker.numberOfRows(in: picker.table) == 1, returned-typed < .milliseconds(16) else { print("FAIL: search blocked or returned wrong results"); exit(1) }
    }
}
