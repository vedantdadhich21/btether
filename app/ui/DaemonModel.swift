import Foundation
import SwiftUI
import AppKit
import Combine

// MARK: - Daemon socket client

enum DaemonClient {
    static func request(_ req: String, timeout: TimeInterval = 2.0) -> String? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(17416).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return nil }

        let bytes = Array((req + "\n").utf8)
        var sent = 0
        while sent < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base.advanced(by: sent), bytes.count - sent, 0)
            }
            if n <= 0 { return nil }
            sent += n
        }

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else {
                break
            }
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Models

enum AppSection: String, CaseIterable, Identifiable {
    case overview, messages, notifications, files, commands, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .messages: return "Messages"
        case .notifications: return "Notifications"
        case .files: return "Files"
        case .commands: return "Commands"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .messages: return "message.fill"
        case .notifications: return "bell.fill"
        case .files: return "folder.fill"
        case .commands: return "terminal.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct Contact: Identifiable, Equatable {
    let uid: String
    let name: String
    let phone: String
    var id: String { uid }
}

struct SMSThread: Identifiable, Equatable {
    let id: String
    let address: String
    let dateMs: Int64
    let type: Int
    let body: String
    var displayName: String
}

struct SMSLine: Identifiable, Equatable {
    let id = UUID()
    let tid: String
    let address: String
    let dateMs: Int64
    let type: Int
    let body: String
}

struct PhoneNotification: Identifiable, Equatable {
    let id: String
    let app: String
    let title: String
    let text: String
    let replyId: String
    let timeMs: Int64
    var heading: String {
        if !title.isEmpty { return title }
        return app.isEmpty ? "Notification" : app
    }
}

struct TransferItem: Identifiable, Equatable {
    let id = UUID()
    let ts: Int64
    let direction: String
    let name: String
    let size: String
    let status: String
}

struct RemoteCommand: Identifiable, Equatable {
    var id: String
    var name: String
    var command: String
}

struct RunLogEntry: Identifiable, Equatable {
    let id = UUID()
    let ts: Int64
    let key: String
    let exitCode: Int
}

struct PhoneSink: Identifiable, Equatable {
    let name: String
    let description: String
    let volume: Int
    let maxVolume: Int
    let muted: Bool
    var id: String { name }
}

// MARK: - Daemon model

final class DaemonModel: ObservableObject {
    static let shared = DaemonModel()

    // Connection / presence
    @Published var daemonUp: Bool = true
    @Published var connected: Bool = false
    @Published var peerIP: String = ""
    @Published var state: [String: String] = [:]
    @Published var about: [String: String] = [:]

    // Data
    @Published var contacts: [Contact] = []
    @Published var threads: [SMSThread] = []
    @Published var notifications: [PhoneNotification] = []
    @Published var transfers: [TransferItem] = []
    @Published var commands: [RemoteCommand] = []
    @Published var runLog: [RunLogEntry] = []
    @Published var sinks: [PhoneSink] = []
    @Published var messagesByThread: [String: [SMSLine]] = [:]
    @Published var mediaArt: NSImage? = nil
    @Published var sendingFile: String? = nil
    @Published var lastMessage: String? = nil
    @Published var selectedSection: AppSection = .overview
    @Published var messagesLoaded: Bool = false

    // MARK: Computed status

    var peerName: String {
        let n = state["peer_name"] ?? ""
        if !n.isEmpty { return n }
        return connected ? "Phone" : "No phone connected"
    }

    var batteryPercent: Int? {
        guard let raw = state["battery"], let pct = raw.split(separator: "%").first, let n = Int(pct.trimmingCharacters(in: .whitespaces)) else { return nil }
        return n
    }

    var charging: Bool {
        (state["battery"] ?? "").contains("charging=true")
    }

    var batteryRaw: String { state["battery"] ?? "" }

    var signalNetwork: String {
        let raw = state["signal"] ?? ""
        let first = raw.split(separator: " ").first.map(String.init) ?? ""
        if first.isEmpty || first == "Unknown" { return "Cellular" }
        return first
    }

    var signalStrength: Int {
        guard let raw = state["signal"], let range = raw.range(of: "strength=") else { return 0 }
        let rest = raw[range.upperBound...]
        return Int(rest.split(separator: "/").first ?? "0") ?? 0
    }

    var locked: Bool { state["locked"] == "true" }
    var lockedKnown: Bool { !(state["locked"] ?? "").isEmpty }
    var callState: String { state["call"] ?? "" }

    // Media
    var mediaTitle: String { state["media_title"] ?? "" }
    var mediaArtist: String { state["media_artist"] ?? "" }
    var mediaAlbum: String { state["media_album"] ?? "" }
    var mediaPlaying: Bool { state["media_playing"] == "true" }
    var mediaVolume: Int { Int(state["media_volume"] ?? "") ?? 0 }
    var mediaPos: Int { Int(state["media_pos"] ?? "") ?? 0 }
    var mediaLength: Int { Int(state["media_length"] ?? "") ?? 0 }
    var mediaPlayer: String { state["media_player"] ?? "" }
    var mediaPlayers: [String] { (state["media_players"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    var hasMedia: Bool { !mediaTitle.isEmpty }
    var canMediaNext: Bool { state["media_can_next"] != "false" }
    var canMediaPrev: Bool { state["media_can_prev"] != "false" }
    var canMediaSeek: Bool { state["media_can_seek"] == "true" }

    var menuBarSymbol: String {
        if !daemonUp { return "exclamationmark.triangle" }
        return connected ? "iphone.gen3" : "iphone.slash"
    }

    // MARK: Private

    private let pollQueue = DispatchQueue(label: "com.vedantdadhich.btether.poll", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var tick = 0
    private var polling = false
    private var started = false
    private var lastArtPath = ""
    private var lastConnectedForPoll = false
    private var failedStatusTicks = 0
    private var historyRequested: Set<String> = []
    private var contactIndex: [Contact] = []

    private init() {}

    // MARK: Polling

    func startPolling() {
        guard !started else { return }
        started = true
        let t = DispatchSource.makeTimerSource(queue: pollQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(900), leeway: .milliseconds(150))
        t.setEventHandler { [weak self] in self?.pollOnce() }
        t.resume()
        timer = t
        refreshSoon()
    }

    func refreshSoon() {
        pollQueue.async { [weak self] in
            self?.tick = 0
            self?.pollOnce()
        }
    }

    private func pollOnce() {
        if polling { return }
        polling = true
        defer { polling = false }
        tick += 1

        guard let statusRaw = DaemonClient.request("status", timeout: 1.4) else {
            failedStatusTicks += 1
            if failedStatusTicks >= 2 {
                DispatchQueue.main.async {
                    self.daemonUp = false
                    self.connected = false
                }
            }
            return
        }
        failedStatusTicks = 0

        let lines = statusRaw.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        var isConnected = false
        var ip = ""
        var statusKV: [String: String] = [:]
        if let first = lines.first {
            if first.hasPrefix("connected peer=") {
                isConnected = true
                ip = String(first.dropFirst("connected peer=".count))
            }
            for line in lines.dropFirst() {
                if let idx = line.firstIndex(of: "=") {
                    statusKV[String(line[..<idx])] = String(line[line.index(after: idx)...])
                }
            }
        }

        let stateRaw = DaemonClient.request("state", timeout: 1.4)
        let stateKV = Self.parseState(stateRaw ?? "")

        let artPath = stateKV["media_art"] ?? ""
        if artPath != lastArtPath {
            lastArtPath = artPath
            var image: NSImage? = nil
            if !artPath.isEmpty, let img = NSImage(contentsOfFile: artPath) {
                image = img
            }
            DispatchQueue.main.async { self.mediaArt = image }
        }

        // Medium-frequency data
        var newNotifs: [PhoneNotification]? = nil
        var newThreads: [SMSThread]? = nil
        var newTransfers: [TransferItem]? = nil
        var newRunLog: [RunLogEntry]? = nil
        var newSinks: [PhoneSink]? = nil

        if tick % 2 == 1 {
            newNotifs = Self.parseNotifications(DaemonClient.request("notifs", timeout: 1.4) ?? "")
            newTransfers = Self.parseTransfers(DaemonClient.request("transfers", timeout: 1.4) ?? "")
            newRunLog = Self.parseRunLog(DaemonClient.request("runlog", timeout: 1.4) ?? "")
            newSinks = Self.parseSinks(DaemonClient.request("sinks", timeout: 1.4) ?? "")
        }
        if tick % 2 == 0 || !isConnected {
            let threadsRaw = DaemonClient.request("threads", timeout: 1.4) ?? ""
            newThreads = Self.parseThreads(threadsRaw, contacts: contactIndex)
        }
        if tick % 4 == 0 || (isConnected && !lastConnectedForPoll) {
            let contactsRaw = DaemonClient.request("contacts", timeout: 1.4) ?? ""
            let parsedContacts = Self.parseContacts(contactsRaw)
            contactIndex = parsedContacts
            DispatchQueue.main.async {
                if self.contacts != parsedContacts { self.contacts = parsedContacts }
            }
            if let threadsRaw = DaemonClient.request("threads", timeout: 1.4), !threadsRaw.isEmpty {
                newThreads = Self.parseThreads(threadsRaw, contacts: parsedContacts)
            }
            let cmdsRaw = DaemonClient.request("commands", timeout: 1.4) ?? ""
            let parsedCmds = Self.parseCommands(cmdsRaw)
            DispatchQueue.main.async {
                if self.commands != parsedCmds { self.commands = parsedCmds }
            }
            let aboutRaw = DaemonClient.request("about", timeout: 1.4) ?? ""
            let parsedAbout = Self.parseKV(aboutRaw)
            DispatchQueue.main.async {
                if self.about != parsedAbout { self.about = parsedAbout }
            }
        }

        lastConnectedForPoll = isConnected

        DispatchQueue.main.async {
            self.daemonUp = true
            self.connected = isConnected
            self.peerIP = ip
            if self.state != stateKV { self.state = stateKV }
            if let n = newNotifs, n != self.notifications { self.notifications = n }
            if let t = newThreads, t != self.threads { self.threads = t }
            if let t = newTransfers, t != self.transfers { self.transfers = t }
            if let l = newRunLog, l != self.runLog { self.runLog = l }
            if let s = newSinks, s != self.sinks { self.sinks = s }
        }
    }

    // MARK: Parsers

    static func parseKV(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let s = String(line)
            if let idx = s.firstIndex(of: "=") {
                out[String(s[..<idx])] = String(s[s.index(after: idx)...])
            }
        }
        return out
    }

    static func parseState(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let s = String(line)
            guard let idx = s.firstIndex(of: "\t") else { continue }
            out[String(s[..<idx])] = String(s[s.index(after: idx)...])
        }
        return out
    }

    static func parseContacts(_ raw: String) -> [Contact] {
        var out: [Contact] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            if parts.count >= 3 {
                out.append(Contact(uid: parts[0], name: parts[1], phone: parts[2]))
            }
        }
        return out
    }

    static func parseThreads(_ raw: String, contacts: [Contact]) -> [SMSThread] {
        var out: [SMSThread] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 5 else { continue }
            let tid = parts[0]
            let address = parts[1]
            let dateMs = Int64(parts[2]) ?? 0
            let type = Int(parts[3]) ?? 1
            let body = parts[4]
            out.append(SMSThread(id: tid, address: address, dateMs: dateMs, type: type, body: body, displayName: contactName(for: address, contacts: contacts) ?? address))
        }
        out.sort { $0.dateMs > $1.dateMs }
        return out
    }

    static func contactName(for address: String, contacts: [Contact]) -> String? {
        let digits = address.filter { $0.isNumber }
        if digits.isEmpty { return nil }
        for c in contacts {
            let cd = c.phone.filter { $0.isNumber }
            if cd.isEmpty { continue }
            if digits.count >= 10 && cd.count >= 10 {
                if digits.suffix(10) == cd.suffix(10) { return c.name }
            } else if digits == cd {
                return c.name
            }
        }
        return nil
    }

    func contactName(for address: String, contacts: [Contact]) -> String? {
        Self.contactName(for: address, contacts: contacts.isEmpty ? contactIndex : contacts)
    }

    static func parseNotifications(_ raw: String) -> [PhoneNotification] {
        var out: [PhoneNotification] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { continue }
            let id = parts[0]
            let app = parts[1]
            let title = parts[2]
            let text = parts[3]
            let replyId = parts.count > 4 ? parts[4] : ""
            let timeMs = parts.count > 5 ? (Int64(parts[5]) ?? 0) : 0
            out.append(PhoneNotification(id: id, app: app, title: title, text: text, replyId: replyId, timeMs: timeMs))
        }
        out.sort { $0.timeMs > $1.timeMs }
        return out
    }

    static func parseTransfers(_ raw: String) -> [TransferItem] {
        var out: [TransferItem] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 5 else { continue }
            out.append(TransferItem(ts: Int64(parts[0]) ?? 0, direction: parts[1], name: parts[2], size: parts[3], status: parts[4]))
        }
        out.sort { $0.ts > $1.ts }
        return Array(out.prefix(120))
    }

    static func parseRunLog(_ raw: String) -> [RunLogEntry] {
        var out: [RunLogEntry] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3 else { continue }
            out.append(RunLogEntry(ts: Int64(parts[0]) ?? 0, key: parts[1], exitCode: Int(parts[2]) ?? -1))
        }
        out.sort { $0.ts > $1.ts }
        return Array(out.prefix(30))
    }

    static func parseSinks(_ raw: String) -> [PhoneSink] {
        var out: [PhoneSink] = []
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        for chunk in trimmed.split(separator: ";") {
            let parts = chunk.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 5 else { continue }
            out.append(PhoneSink(name: parts[0], description: parts[1], volume: Int(parts[2]) ?? 0, maxVolume: max(1, Int(parts[3]) ?? 100), muted: parts[4] == "true"))
        }
        return out
    }

    static func parseCommands(_ raw: String) -> [RemoteCommand] {
        var out: [RemoteCommand] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3 else { continue }
            out.append(RemoteCommand(id: parts[0], name: parts[1], command: parts[2]))
        }
        return out
    }

    static func parseMessages(_ raw: String, contacts: [Contact]) -> [SMSLine] {
        var out: [SMSLine] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 5 else { continue }
            out.append(SMSLine(tid: parts[0], address: parts[1], dateMs: Int64(parts[2]) ?? 0, type: Int(parts[3]) ?? 1, body: parts[4]))
        }
        out.sort { $0.dateMs < $1.dateMs }
        return out
    }

    // MARK: Actions

    func perform(_ req: String, timeout: TimeInterval = 4.0, completion: ((String?) -> Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            let resp = DaemonClient.request(req, timeout: timeout)
            DispatchQueue.main.async {
                if let r = resp?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
                    self.lastMessage = r
                }
                completion?(resp)
                self.refreshSoon()
            }
        }
    }

    private func safe(_ text: String) -> String {
        text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
    }

    func ping(_ text: String) {
        perform("ping\t\(safe(text))")
    }

    func ring() { perform("ring") }
    func lockPhone() { perform("lock") }
    func muteRinger() { perform("mute") }

    func sendClipboard() {
        let pb = NSPasteboard.general
        guard let text = pb.string(forType: .string), !text.isEmpty else {
            lastMessage = "Clipboard is empty"
            return
        }
        // Bump the change count so the daemon's auto-sync bridge picks it up without truncating multiline text.
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastMessage = "Sending clipboard to phone"
        refreshSoon()
    }

    func copyText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastMessage = "Copied"
    }

    func mediaToggle() { perform("media\ttoggle") }
    func mediaNext() { perform("media\tnext") }
    func mediaPrev() { perform("media\tprev") }
    func mediaPlay() { perform("media\tplay") }
    func mediaPause() { perform("media\tpause") }
    func seek(_ deltaMs: Int) { perform("seek\t\(deltaMs)") }
    func setPlayerVolume(_ volume: Int) {
        let clamped = max(0, min(100, volume))
        perform("playervol\t\(clamped)")
    }

    func sendFile(_ path: String) {
        let name = URL(fileURLWithPath: path).lastPathComponent
        DispatchQueue.main.async { self.sendingFile = name }
        perform("sendfile\t\(path)", timeout: 65.0) { _ in
            DispatchQueue.main.async { self.sendingFile = nil }
            self.refreshSoon()
        }
    }

    func sendFiles(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            for path in paths {
                let name = URL(fileURLWithPath: path).lastPathComponent
                DispatchQueue.main.async { self.sendingFile = name }
                _ = DaemonClient.request("sendfile\t\(path)", timeout: 65.0)
            }
            DispatchQueue.main.async { self.sendingFile = nil }
            self.refreshSoon()
        }
    }

    func requestHistory(_ threadId: String) {
        perform("smshistory\t\(threadId)")
    }

    func loadMessages(_ threadId: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let raw = DaemonClient.request("smsget\t\(threadId)", timeout: 2.0) ?? ""
            let lines = Self.parseMessages(raw, contacts: [])
            DispatchQueue.main.async {
                var copy = self.messagesByThread
                copy[threadId] = lines
                self.messagesByThread = copy
            }
        }
        if !historyRequested.contains(threadId) {
            historyRequested.insert(threadId)
            requestHistory(threadId)
        }
    }

    func sendSMS(threadId: String, address: String, text: String) {
        let addr = safe(address)
        let msg = safe(text)
        let optimistic = SMSLine(tid: threadId, address: address, dateMs: Int64(Date().timeIntervalSince1970 * 1000), type: 2, body: text)
        perform("sms\t\(addr)\t\(msg)", timeout: 5.0) { resp in
            if let r = resp, r.hasPrefix("sent") {
                var copy = self.messagesByThread
                var list = copy[threadId] ?? []
                list.append(optimistic)
                copy[threadId] = list
                self.messagesByThread = copy
            }
        }
    }

    func sendNewSMS(address: String, text: String) {
        perform("sms\t\(safe(address))\t\(safe(text))")
    }

    func replyNotification(_ id: String, text: String) {
        perform("notifreply\t\(safe(id))\t\(safe(text))")
    }

    func dismissNotification(_ id: String) {
        perform("notifdismiss\t\(safe(id))")
    }

    func dismissAllNotifications() {
        let ids = notifications.map { $0.id }
        DispatchQueue.global(qos: .userInitiated).async {
            for id in ids {
                _ = DaemonClient.request("notifdismiss\t\(id.replacingOccurrences(of: "\t", with: " "))", timeout: 2.0)
            }
            self.refreshSoon()
        }
    }

    func saveCommands(_ list: [RemoteCommand]) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent(".config/btether", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cleaned: [RemoteCommand] = list.map { c in
            RemoteCommand(id: c.id.replacingOccurrences(of: "|", with: "_").replacingOccurrences(of: "\n", with: " "),
                          name: c.name.replacingOccurrences(of: "|", with: " ").replacingOccurrences(of: "\n", with: " "),
                          command: c.command.replacingOccurrences(of: "\n", with: " "))
        }.filter { !$0.id.isEmpty && !$0.name.isEmpty && !$0.command.isEmpty }
        let text = cleaned.map { "\($0.id)|\($0.name)|\($0.command)" }.joined(separator: "\n") + (cleaned.isEmpty ? "" : "\n")
        try? text.write(to: dir.appendingPathComponent("commands"), atomically: true, encoding: .utf8)
        DispatchQueue.main.async { self.commands = cleaned }
        perform("reloadcommands")
    }

    func openDownloads() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        NSWorkspace.shared.open(url)
    }

    func openConfigFolder() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/btether")
        NSWorkspace.shared.open(url)
    }

    func openCacheFolder() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/btether")
        NSWorkspace.shared.open(url)
    }

    func reveal(path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func restartDaemon() {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = DaemonClient.request("stop", timeout: 0.8)
            Thread.sleep(forTimeInterval: 0.4)
            AppDelegate.shared?.startDaemon()
            Thread.sleep(forTimeInterval: 0.8)
            self.refreshSoon()
        }
    }

    func quitApp() {
        _ = DaemonClient.request("stop", timeout: 0.6)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.terminate(nil)
        }
    }

    func showMainWindow(section: AppSection? = nil) {
        if let section {
            selectedSection = section
        }
        NSApp.activate(ignoringOtherApps: true)
        AppDelegate.shared?.showMainWindow()
    }
}

private extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool {
        guard let s = self else { return true }
        return s.isEmpty
    }
}
