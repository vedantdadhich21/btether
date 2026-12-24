import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppDelegate?

    var window: NSWindow?
    private var daemonProcess: Process?
    private var logHandle: FileHandle?
    private var isTerminating = false

    func daemonPath() -> String {
        if let p = Bundle.main.path(forResource: "btether", ofType: nil),
           FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        let local = FileManager.default.currentDirectoryPath + "/btether"
        if FileManager.default.isExecutableFile(atPath: local) { return local }
        return "/Users/vedantdadhich/btether/btether"
    }

    func startDaemon() {
        let path = daemonPath()
        guard FileManager.default.isExecutableFile(atPath: path) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.currentDirectoryURL = URL(fileURLWithPath: (path as NSString).deletingLastPathComponent)
        let fm = FileManager.default
        if !fm.fileExists(atPath: "/tmp/btether.log") {
            fm.createFile(atPath: "/tmp/btether.log", contents: nil, attributes: nil)
        }
        if let fh = FileHandle(forWritingAtPath: "/tmp/btether.log") {
            fh.seekToEndOfFile()
            p.standardOutput = fh
            p.standardError = fh
            self.logHandle = fh
        }
        do {
            try p.run()
            self.daemonProcess = p
        } catch {
            self.daemonProcess = nil
        }
    }

    func ensureDaemon() {
        for _ in 0..<3 {
            if DaemonClient.request("status", timeout: 0.4) != nil { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
        startDaemon()
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.15)
            if DaemonClient.request("status", timeout: 0.4) != nil { return }
        }
    }

    func showMainWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if window == nil {
            let root = MainWindowView().environmentObject(DaemonModel.shared)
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
            w.delegate = self
            w.toolbarStyle = .unified
            w.collectionBehavior = [.fullScreenPrimary]
            w.center()
            window = w
        }
        DaemonModel.shared.windowDidOpen()
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true {
            window?.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        // Menu-bar-only accessory app: no Dock icon and no window until requested.
        NSApp.setActivationPolicy(.accessory)
        if let iconPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns"), let icon = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = icon
        }
        NotificationsBridge.shared.configure()
        ensureDaemon()
        DaemonModel.shared.startPolling()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        closing.delegate = nil
        // Drop the window (and its SwiftUI hosting hierarchy) so closing the
        // window actually frees memory; reopen lazily via the menu-bar popover.
        window = nil
        NSApp.setActivationPolicy(.accessory)
        DaemonModel.shared.windowDidClose()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !isTerminating {
            isTerminating = true
            _ = DaemonClient.request("stop", timeout: 0.6)
        }
    }
}

@main
struct BtetherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = DaemonModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopover()
                .environmentObject(model)
        } label: {
            Image(systemName: model.menuBarSymbol)
                .accessibilityLabel("btether")
        }
        .menuBarExtraStyle(.window)
    }
}
