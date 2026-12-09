import Foundation

struct Template: Codable {
    let id: String
    let name: String
    let title: String?
    let content: String
    static let quick = Self(id: "default", name: "Quick note", title: "", content: "")

    func render(now: Date, location: String) -> (title: String, body: String) {
        func date(_ format: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            return formatter.string(from: now)
        }
        let values = ["title": name, "date": date("yyyy/MM/dd"), "time": date("HH:mm"),
                      "datetime": date("MMMM d, yyyy 'at' HH:mm"), "weekday": date("EEEE"), "location": location]
        func expand(_ source: String) -> String {
            let pattern = try! NSRegularExpression(pattern: #"\{\{\s*([a-z_]+)\s*\}\}"#, options: .caseInsensitive)
            let result = NSMutableString(string: source)
            for match in pattern.matches(in: source, range: NSRange(location: 0, length: result.length)).reversed() {
                let key = (source as NSString).substring(with: match.range(at: 1)).lowercased()
                result.replaceCharacters(in: match.range, with: values[key] ?? "")
            }
            return result as String
        }
        let old = "# {{title}}\n\n{{date}} {{time}}\n📍 {{location}}\n"
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        let body = normalized == old ? "" : normalized.replacingOccurrences(of: #"\A[\t \n]*#[\t ]+\{\{\s*title\s*\}\}[\t ]*(?:\n+|\z)"#, with: "", options: [.regularExpression, .caseInsensitive])
        return (expand(title ?? "").trimmingCharacters(in: .whitespacesAndNewlines), expand(body))
    }
}

struct Note: Sendable {
    let id: String
    var title: String
    var body: String
    var created: Date
    var updated: Date
    var ended: Date?
    var location: String
    var pinned: Bool
    var template: String?
    var url: URL
    fileprivate var disk: Data?
    fileprivate var extra: [String] = []
    var displayTitle: String { title.isEmpty ? "Untitled" : title }
}

enum VaultError: LocalizedError {
    case changed
    var errorDescription: String? { "This note changed on disk. Your draft was not overwritten. Export a copy before reopening the note." }
}

struct Vault: Sendable {
    let root: URL
    private var fm: FileManager { .default }
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let shortISO = ISO8601DateFormatter()
    private static let keys: Set<String> = ["id", "title", "created", "updated", "ended", "location", "pinned", "template"]

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
    }

    func list() throws -> [Note] {
        try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "md" }
            .compactMap { readNote(at: $0) }.sorted { $0.updated > $1.updated }
    }

    func readNote(at url: URL) -> Note? {
        guard url.deletingLastPathComponent().standardizedFileURL.path == root.path,
              url.pathExtension.lowercased() == "md",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let data = try? Data(contentsOf: url) else { return nil }
        return Self.read(data, url: url)
    }

    func create(template: Template, now: Date = Date(), location: String = "") throws -> Note {
        let rendered = template.render(now: now, location: location)
        var note = Note(id: "note_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""), title: rendered.title,
                        body: rendered.body, created: now, updated: now, ended: nil, location: location, pinned: false,
                        template: template.id, url: available(now), disk: nil)
        try save(&note)
        return note
    }

    func save(_ note: inout Note, rename: Bool = false) throws {
        let old = note.url
        if let disk = note.disk, (try? Data(contentsOf: old)) != disk { throw VaultError.changed }
        let target = rename ? available(note.created, retaining: old) : old
        var next = note
        next.title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        next.updated = Date()
        let data = Self.serialize(next)
        if old == target && next.disk != nil {
            try data.write(to: target, options: .atomic)
        } else {
            // Foundation does not support combining .atomic and .withoutOverwriting.
            // Write a complete sibling first; moveItem refuses to replace a destination.
            let temp = root.appendingPathComponent(".vellum-\(UUID()).tmp")
            defer { try? fm.removeItem(at: temp) }
            try data.write(to: temp)
            try fm.moveItem(at: temp, to: target)
            if old != target {
                do { try fm.removeItem(at: old) }
                catch { try? fm.removeItem(at: target); throw error }
            }
        }
        next.url = target; next.disk = data; note = next
    }

    func trash(_ note: Note) throws {
        if let disk = note.disk, (try? Data(contentsOf: note.url)) != disk { throw VaultError.changed }
        try fm.trashItem(at: note.url, resultingItemURL: nil)
    }

    private func available(_ date: Date, retaining: URL? = nil) -> URL {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd_HH-mm"
        let base = f.string(from: date)
        var n = 1
        while true {
            let file = root.appendingPathComponent(base + (n == 1 ? "" : "-\(n)") + ".md")
            if let retaining, file.lastPathComponent == retaining.lastPathComponent { return retaining }
            if !fm.fileExists(atPath: file.path) { return file }
            n += 1
        }
    }

    private static func read(_ disk: Data, url: URL) -> Note? {
        guard let text = String(data: disk, encoding: .utf8) else { return nil }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.indices.dropFirst().first(where: { lines[$0].trimmingCharacters(in: .whitespaces) == "---" }) else { return nil }
        var meta = [String: String](), extra = [String]()
        for line in lines[1..<end] {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].lowercased()
                if keys.contains(key) { meta[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces); continue }
            }
            extra.append(line)
        }
        guard let id = meta["id"], !id.isEmpty else { return nil }
        func parseDate(_ key: String) -> Date? { meta[key].flatMap { iso.date(from: $0) ?? shortISO.date(from: $0) } }
        func value(_ key: String) -> String {
            guard let string = meta[key] else { return "" }
            return (try? JSONDecoder().decode(String.self, from: Data(string.utf8))) ?? string
        }
        let body = lines[(end + 1)...].drop(while: \.isEmpty).joined(separator: "\n")
        let created = parseDate("created") ?? Date()
        let fallback = body.split(separator: "\n").first.map { String($0.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " #>-*\t")) } ?? ""
        return Note(id: id, title: meta["title"] == nil ? fallback : value("title"), body: body,
                    created: created, updated: parseDate("updated") ?? created, ended: parseDate("ended"), location: value("location"),
                    pinned: meta["pinned"] == "true", template: value("template").isEmpty ? nil : value("template"), url: url, disk: disk, extra: extra)
    }

    private static func serialize(_ n: Note) -> Data {
        func quoted(_ value: String) -> String {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
            return String(decoding: try! encoder.encode(value), as: UTF8.self)
        }
        let head = ["---", "id: \(n.id)", "title: \(quoted(n.title))", "created: \(iso.string(from: n.created))",
                    "updated: \(iso.string(from: n.updated))", "ended: \(n.ended.map(iso.string(from:)) ?? "")",
                    "location: \(quoted(n.location))", "pinned: \(n.pinned)", "template: \(n.template ?? "")"]
        let body = n.body.drop(while: { $0 == "\n" || $0 == "\r\n" })
        return Data(((head + n.extra + ["---", "", ""]).joined(separator: "\n") + body).utf8)
    }
}
