import AppKit

@main struct VellumNative {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = VellumApp(args: CommandLine.arguments)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
