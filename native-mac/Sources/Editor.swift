import AppKit
import WebKit
import UniformTypeIdentifiers

private final class BundleFiles: NSObject, WKURLSchemeHandler {
    let root: URL
    let assetOnly: Bool
    init(_ root: URL, assetOnly: Bool = false) {
        self.root = root.resolvingSymlinksInPath(); self.assetOnly = assetOnly
    }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        let name = assetOnly ? (url.host ?? "") : url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let destination = root.appendingPathComponent(name).resolvingSymlinksInPath()
        let ext = destination.pathExtension.lowercased()
        let imageTypes = ["png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "heic", "avif"]
        guard !name.isEmpty, destination.path.hasPrefix(root.path + "/"),
              !assetOnly || (url.path.isEmpty && imageTypes.contains(ext)),
              let data = try? Data(contentsOf: destination) else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
        let mime = ["js": "text/javascript", "css": "text/css", "html": "text/html", "woff2": "font/woff2"][ext]
            ?? UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mime, "Access-Control-Allow-Origin": "*"])!
        task.didReceive(response); task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

@MainActor final class Editor: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    struct Snapshot { let key: String; let body: String }
    let view: WKWebView
    var onReady: (() -> Void)?
    var onChange: ((Snapshot) -> Void)?
    var onEscape: (() -> Void)?
    var onError: ((String) -> Void)?
    private(set) var ready = false
    static let entry = URL(string: "vellum-editor://local/index.html")!
    init(assets: URL) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let editor = Bundle.main.resourceURL!.appendingPathComponent("editor", isDirectory: true)
        config.setURLSchemeHandler(BundleFiles(editor), forURLScheme: "vellum-editor")
        config.setURLSchemeHandler(BundleFiles(assets, assetOnly: true), forURLScheme: "asset")
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(self, name: "vellum")
        view.navigationDelegate = self
        view.setAccessibilityLabel("Markdown body")
        view.underPageBackgroundColor = .textBackgroundColor
        view.load(URLRequest(url: Self.entry))
    }
    func ask(_ code: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await view.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .page)
    }
    func select(key: String, body: String) async throws {
        _ = try await ask("return vellumEditor.load(doc)", arguments: ["doc": ["key": key, "body": body]])
    }
    func snapshot() async throws -> Snapshot? {
        guard ready else { return nil }
        return snapshot(awaiting: try await ask("return vellumEditor.snapshot()"))
    }
    private func snapshot(awaiting value: Any?) -> Snapshot? {
        guard let data = value as? [String: Any], let key = data["key"] as? String, let body = data["body"] as? String else { return nil }
        return Snapshot(key: key, body: body)
    }
    func configure(_ p: Preferences) {
        guard ready else { return }
        let values: [String: Any] = ["theme": p.theme, "fontSize": p.fontSize, "fontFamily": p.fontFamily]
        Task { _ = try? await ask("vellumEditor.configure(next); return true", arguments: ["next": values]) }
    }
    func focus(in window: NSWindow) {
        window.makeFirstResponder(view)
        Task { _ = try? await ask("vellumEditor.focus(); return true") }
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url == Self.entry,
              let payload = message.body as? [String: Any] else { return }
        switch payload["kind"] as? String {
        case "ready": ready = true; onReady?()
        case "change": if let value = snapshot(awaiting: payload) { onChange?(value) }
        case "escape": onEscape?()
        case "link":
            if let raw = payload["url"] as? String, let url = URL(string: raw),
               ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        default: break
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.request.url == Self.entry, action.targetFrame?.isMainFrame == true { decisionHandler(.allow) }
        else {
            if action.navigationType == .linkActivated, let url = action.request.url,
               ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false; onError?("The editor stopped. Reopening with your latest draft…")
        view.load(URLRequest(url: Self.entry))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        onError?(error.localizedDescription)
    }
}
