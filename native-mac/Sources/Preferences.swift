import AppKit
import Carbon

final class Preferences {
    private let defaults = UserDefaults.standard
    private var transient: [String: Any] = [:]
    let isolated: Bool
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let iCloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    static let defaultVault = home.appendingPathComponent("Documents/Vellum", isDirectory: true)
    let legacyRoot: URL
    let legacy: [String: Any]
    let oldSettings: [String: Any]
    var vaultPath: String? { get { read("vault") as? String } set { write(newValue, for: "vault") } }
    var suggested: URL { (oldSettings["vaultPath"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultVault }
    var currentFile: String? { get { read("currentFile") as? String } set { write(newValue, for: "currentFile") } }
    var current: String? { get { (read("current") ?? legacy["currentNoteId"]) as? String } set { write(newValue, for: "current") } }
    var pinned: Bool { get { bool("alwaysOnTop", true) } set { write(newValue, for: "alwaysOnTop") } }
    var newOnHotkey: Bool { get { bool("newNoteOnHotkey", true) } set { write(newValue, for: "newNoteOnHotkey") } }
    var showBackground: Bool { get { bool("showBackground", true) } set { write(newValue, for: "showBackground") } }
    var theme: String { get { string("theme", "system") } set { write(newValue, for: "theme") } }
    var fontFamily: String { get { string("fontFamily", "sans") } set { write(newValue, for: "fontFamily") } }
    var fontSize: Int { get { min(24, max(11, read("fontSize") as? Int ?? 15)) } set { write(min(24, max(11, newValue)), for: "fontSize") } }
    var hotkey: String { get { string("hotkey", "CommandOrControl+.") } set { write(newValue, for: "hotkey") } }
    var template: Template {
        guard let entries = oldSettings["templates"], let data = try? JSONSerialization.data(withJSONObject: entries),
              let options = try? JSONDecoder().decode([Template].self, from: data) else { return .quick }
        return options.first { $0.id == oldSettings["defaultTemplateId"] as? String } ?? options.first ?? .quick
    }
    var location: String {
        guard !isolated, bool("locationEnabled", true), let data = try? Data(contentsOf: legacyRoot.appendingPathComponent("location-cache.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        return ["city", "region", "country"].compactMap { json[$0] as? String }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
    init(isolated: Bool) {
        self.isolated = isolated
        let support = Self.home.appendingPathComponent("Library/Application Support")
        let roots = [support.appendingPathComponent("vellum"), support.appendingPathComponent("Vellum")]
        legacyRoot = roots.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("vellum-data.json").path) } ?? roots[0]
        if !isolated, let data = try? Data(contentsOf: legacyRoot.appendingPathComponent("vellum-data.json")),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { legacy = json }
        else { legacy = [:] }
        oldSettings = legacy["settings"] as? [String: Any] ?? [:]
    }
    private func read(_ key: String) -> Any? { (isolated ? transient[key] : defaults.object(forKey: key)) ?? oldSettings[key] }
    private func write(_ value: Any?, for key: String) {
        if isolated { transient[key] = value }
        else { defaults.set(value, forKey: key) }
    }
    private func string(_ key: String, _ defaultValue: String) -> String { read(key) as? String ?? defaultValue }
    private func bool(_ key: String, _ defaultValue: Bool) -> Bool { read(key) as? Bool ?? defaultValue }
}

final class GlobalHotkey {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    var action: (() -> Void)?
    init() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, pointer in
            guard let pointer else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<GlobalHotkey>.fromOpaque(pointer).takeUnretainedValue()
            DispatchQueue.main.async { owner.action?() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
    deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
    func set(_ value: String) -> Bool {
        let parts = value.lowercased().split(separator: "+").map(String.init)
        let keys: [String: Int] = [".": kVK_ANSI_Period, ",": kVK_ANSI_Comma, "/": kVK_ANSI_Slash, "space": kVK_Space,
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
            "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
            "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z]
        guard let last = parts.last, let key = keys[last] else { return false }
        var mask: Int = 0
        for component in parts.dropLast() {
            switch component {
            case "commandorcontrol", "command", "cmd", "cmdorctrl": mask |= cmdKey
            case "control", "ctrl": mask |= controlKey
            case "option", "alt": mask |= optionKey
            case "shift": mask |= shiftKey
            default: return false
            }
        }
        guard mask != 0 else { return false }
        var next: EventHotKeyRef?
        let code = RegisterEventHotKey(UInt32(key), UInt32(mask), EventHotKeyID(signature: 0x56454C4D, id: 1), GetApplicationEventTarget(), 0, &next)
        guard code == noErr, let next else { return false }
        if let registration { UnregisterEventHotKey(registration) }
        registration = next
        return true
    }
}
