import SwiftUI
import AppKit

/// On-demand main-window helper. The menu-bar daemon app launches this bundle
/// when the user opens the full window; closing it terminates only this helper.
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppDelegate?

    var window: NSWindow?

    func startDaemon() {
        let helper = URL(fileURLWithPath: Bundle.main.bundlePath)
        let mainApp = helper
            .deletingLastPathComponent() // Helpers
            .deletingLastPathComponent() // Library
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // btether.app
        NSWorkspace.shared.openApplication(at: mainApp, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    func showMainWindow() {
        window?.makeKeyAndOrderFront(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.regular)
        if let iconPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns"), let icon = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = icon
        }
        let model = DaemonModel.shared
        if let idx = CommandLine.arguments.firstIndex(of: "--section"), idx + 1 < CommandLine.arguments.count,
           let parsed = AppSection(rawValue: CommandLine.arguments[idx + 1]) {
            model.selectedSection = parsed
        }
        let root = MainWindowView().environmentObject(model)
        let hosting = NSHostingController(rootView: root)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.contentViewController = hosting
        w.title = "btether"
        w.minSize = NSSize(width: 900, height: 580)
        w.isReleasedWhenClosed = false
        w.toolbarStyle = .unified
        w.collectionBehavior = [.fullScreenPrimary]
        w.delegate = self
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate(ignoringOtherApps: true)
        model.startPolling()
        model.windowDidOpen()
    }

    func windowWillClose(_ notification: Notification) {
        DaemonModel.shared.windowDidClose()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct BtetherWindowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}
