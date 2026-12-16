import Foundation
import Darwin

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
    fileprivate var stamp: FileStamp? = nil
    fileprivate var extra: [String] = []
    fileprivate(set) var needsDownload = false
    var hasOnlyFilename: Bool { needsDownload && disk == nil }
    var displayTitle: String { title.isEmpty ? "Untitled" : title }
    func sameRevision(as other: Note) -> Bool {
        stamp != nil && stamp == other.stamp && url == other.url && id == other.id
    }
    mutating func recordWrite(_ saved: Note) {
        url = saved.url; disk = saved.disk; stamp = saved.stamp; updated = saved.updated
    }
}

enum VaultError: LocalizedError {
    case changed, notDownloaded
    var errorDescription: String? {
        switch self {
        case .changed: "This note changed on disk. Your draft was not overwritten. Export a copy before reopening the note."
        case .notDownloaded: "Open the iCloud note before editing or moving it to Trash."
        }
    }
}

fileprivate struct FileStamp: Equatable, Sendable {
    let device: Int32, inode: UInt64, size: Int64
    let mtime: Int, mtimeNS: Int, ctime: Int, ctimeNS: Int
    let dataless: Bool

    init?(_ url: URL) {
        var s = stat()
        guard url.withUnsafeFileSystemRepresentation({ $0.map { lstat($0, &s) } ?? -1 }) == 0,
              s.st_mode & S_IFMT == S_IFREG else { return nil }
        device = s.st_dev; inode = s.st_ino; size = s.st_size
        mtime = s.st_mtimespec.tv_sec; mtimeNS = s.st_mtimespec.tv_nsec
        ctime = s.st_ctimespec.tv_sec; ctimeNS = s.st_ctimespec.tv_nsec
        dataless = s.st_flags & UInt32(SF_DATALESS) != 0
    }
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

    // A hint, never a disk cache. Verify both containment and the on-disk identity.
    func resume(filename: String?, id: String?) -> Note? {
        guard let filename, let id, !filename.contains("/"), !filename.hasPrefix("."),
              let item = readNote(at: root.appendingPathComponent(filename), allowDownload: false),
              item.id == id else { return nil }
        return item
    }

    func list(reusing notes: [Note] = []) throws -> [Note] {
        try index(reusing: notes, localOnly: false).notes
    }

    struct Index: Sendable {
        let notes: [Note]
        let cloudNotes: [Note]
        var awaitingDownload: Int { cloudNotes.count }
    }

    func index(reusing notes: [Note] = [], localOnly: Bool = true,
               simulateDataless: (URL) -> Bool = { _ in false }) throws -> Index {
        let cache = notes.reduce(into: [String: Note]()) { $0[$1.url.path] = $1 }
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var ready: [Note] = [], cloud: [Note] = []
        for url in files where url.pathExtension.lowercased() == "md" {
            guard let stamp = FileStamp(url) else { continue }
            if localOnly && (stamp.dataless || simulateDataless(url)) {
                let date = Date(timeIntervalSince1970: TimeInterval(stamp.mtime))
                var item = cache[url.path] ?? Note(id: "icloud:" + url.path, title: url.deletingPathExtension().lastPathComponent,
                    body: "", created: date, updated: date, ended: nil, location: "", pinned: false, template: nil, url: url, disk: nil)
                item.needsDownload = true
                cloud.append(item)
                continue
            }
            // Directory enumeration supplied a direct child; reuse the lstat above.
            if let note = readRegular(url, stamp, cache[url.path]) { ready.append(note) }
        }
        return Index(notes: ready.sorted { $0.updated > $1.updated }, cloudNotes: cloud.sorted { $0.updated > $1.updated })
    }

    func readNote(at url: URL, reusing cached: Note? = nil, allowDownload: Bool = true) -> Note? {
        guard url.deletingLastPathComponent().standardizedFileURL.path == root.path,
              url.pathExtension.lowercased() == "md",
              let before = FileStamp(url), allowDownload || !before.dataless else { return nil }
        return readRegular(url, before, cached)
    }
    private func readRegular(_ url: URL, _ before: FileStamp, _ cached: Note?) -> Note? {
        if let cached, !cached.needsDownload, cached.url.path == url.path, cached.stamp == before { return cached }
        guard let data = try? Data(contentsOf: url), var note = Self.read(data, url: url) else { return nil }
        if FileStamp(url) == before { note.stamp = before }
        return note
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
        guard !note.needsDownload else { throw VaultError.notDownloaded }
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
        next.url = target; next.disk = data; next.stamp = nil; note = next
    }

    func trash(_ note: Note) throws {
        guard !note.needsDownload else { throw VaultError.notDownloaded }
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
        let fallback = meta["title"] != nil ? "" : body.split(separator: "\n", maxSplits: 1).first.map { String($0.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " #>-*\t")) } ?? ""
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
