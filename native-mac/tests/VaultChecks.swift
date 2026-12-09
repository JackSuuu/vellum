import Foundation

@main struct VaultChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vellum-vault-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try Vault(root: root)
        let now = Date(timeIntervalSince1970: 1792588166.614)
        let legacy = Template(id: "default", name: "Quick note", title: "专注 {{time}}", content: "# {{title}}\n\n{{date}} {{time}}\n📍 {{location}}\n")
        let first = try vault.create(template: legacy, now: now)
        precondition(first.title.hasPrefix("专注 ") && first.body.isEmpty, "legacy title/date leaked into body")
        let second = try vault.create(template: .quick, now: now)
        precondition(first.id != second.id && second.url.lastPathComponent.hasSuffix("-2.md"))
        let tasks = "- [ ] Parent\n\t- [x] Child\n\t\t- [ ] Grandchild\n- [ ] Sibling\n"
        var draft = first
        draft.title = "标题 \"quote\" / 今日"
        draft.body = tasks
        draft.ended = now.addingTimeInterval(600)
        draft.location = "Edinburgh"
        try vault.save(&draft)
        let reopened = try vault.list().first { $0.id == first.id }!
        precondition(reopened.title == draft.title, "title: \(reopened.title.debugDescription)")
        precondition(reopened.body == tasks, "body: \(reopened.body.debugDescription)")
        precondition(reopened.url.lastPathComponent == first.url.lastPathComponent, "title changed filename")
        precondition(reopened.ended == draft.ended && reopened.location == draft.location && reopened.template == "default")
        let raw = try String(contentsOf: reopened.url, encoding: .utf8)
        precondition(raw.contains("title: \"标题 \\\"quote\\\" / 今日\"") && raw.hasSuffix("---\n\n" + tasks))
        let old = reopened.url
        var edited = reopened
        edited.created = now.addingTimeInterval(3_600)
        try vault.save(&edited, rename: true)
        precondition(edited.url != old && !FileManager.default.fileExists(atPath: old.path))
        var stale = edited
        edited.body = "Externally edited"
        try vault.save(&edited)
        do { try vault.save(&stale); preconditionFailure("external edit overwritten") } catch VaultError.changed {}
        let read = try vault.list().first { $0.id == edited.id }
        precondition(read?.body == "Externally edited")
        let custom = Template(id: "custom", name: "Journal", title: "{{weekday}}", content: "# {{title}}\n\n- [ ] First\n\t- [ ] Nested\n")
        let third = try vault.create(template: custom, now: now)
        precondition(third.body == "- [ ] First\n\t- [ ] Nested\n")
        print("PASS: title/body isolation, legacy/custom templates, tab Markdown, timestamps, filenames, conflict protection")
    }
}
