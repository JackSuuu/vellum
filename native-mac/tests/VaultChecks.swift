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
        let cached = try vault.list()
        let originalStamp = try edited.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        let diskText = try String(contentsOf: edited.url, encoding: .utf8)
        try diskText.replacingOccurrences(of: "Externally edited", with: "Externally pasted").write(to: edited.url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: originalStamp], ofItemAtPath: edited.url.path)
        precondition(vault.readNote(at: edited.url, reusing: cached.first { $0.id == edited.id })?.body == "Externally pasted")
        try FileManager.default.removeItem(at: second.url)
        let reindexed = try vault.list(reusing: cached)
        precondition(!reindexed.contains { $0.id == second.id } && reindexed.first { $0.id == edited.id }?.body == "Externally pasted")
        let custom = Template(id: "custom", name: "Journal", title: "{{weekday}}", content: "# {{title}}\n\n- [ ] First\n\t- [ ] Nested\n")
        let third = try vault.create(template: custom, now: now)
        precondition(third.body == "- [ ] First\n\t- [ ] Nested\n")
        print("PASS: title/body isolation, legacy/custom templates, tab Markdown, timestamps, filenames, conflict protection")
        let scanVault = try Vault(root: root.appendingPathComponent("benchmark"))
        let body = String(repeating: "- [ ] Test task for the indexing benchmark.\n", count: 350)
        let scanTemplate = Template(id: "benchmark", name: "Benchmark", title: nil, content: body)
        for index in 0..<35 { _ = try scanVault.create(template: scanTemplate, now: now.addingTimeInterval(Double(index * 60))) }
        let snapshot = try scanVault.list()
        let cloudOnly = snapshot[0]
        let partlyOnline = try scanVault.index { $0 == cloudOnly.url }
        precondition(partlyOnline.awaitingDownload == 1 && partlyOnline.notes.count == 34 && !partlyOnline.notes.contains { $0.id == cloudOnly.id })
        var placeholder = partlyOnline.cloudNotes[0]
        precondition(placeholder.needsDownload && placeholder.hasOnlyFilename && placeholder.url == cloudOnly.url)
        do { try scanVault.save(&placeholder); preconditionFailure("wrote placeholder") } catch VaultError.notDownloaded {}
        do { try scanVault.trash(placeholder); preconditionFailure("trashed placeholder") } catch VaultError.notDownloaded {}
        let fullyOffline = try scanVault.index { _ in true }
        precondition(fullyOffline.notes.isEmpty && fullyOffline.awaitingDownload == 35)
        print("PASS: mixed and cloud-only indices skip deferred downloads")
        var decoded = [Duration](), reused = [Duration]()
        for _ in 0..<12 {
            let cold = ContinuousClock.now
            let coldRows = try scanVault.list()
            decoded.append(ContinuousClock.now - cold)
            let warm = ContinuousClock.now
            let warmRows = try scanVault.list(reusing: snapshot)
            reused.append(ContinuousClock.now - warm)
            precondition(coldRows.map(\.id) == warmRows.map(\.id) && zip(coldRows, warmRows).allSatisfy { $0.body == $1.body })
        }
        print("BENCH vault-index samples: full=\(decoded) incremental=\(reused)")
    }
}
