import SwiftUI
import AppKit

struct SettingsPane: View {
    @EnvironmentObject var model: DaemonModel
    @State private var adbStatus: String = ""

    private var deviceName: String { model.about["device_name"] ?? "Mac" }
    private var deviceID: String { model.about["device_id"] ?? "—" }
    private var peerID: String { model.about["peer_id"] ?? "—" }
    private var peerFP: String { model.about["peer_fp"] ?? "—" }

    var body: some View {
        PageScaffold(maxWidth: 720) {
            PageHeader(title: "Settings", subtitle: "Device identity, connection, and local data")

            SectionHeader(title: "Devices")
            CardGroup {
                settingsRow(icon: "laptopcomputer", tint: Theme.accent, title: "This Mac", subtitle: deviceName)
                InsetDivider(leading: 52)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 11) {
                        iconBox("number", tint: .secondary)
                        Text("Device ID")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button("Copy") { model.copyText(deviceID) }
                            .buttonStyle(PillButtonStyle())
                    }
                    Text(deviceID)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(.leading, 43)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                InsetDivider(leading: 52)
                settingsRow(icon: "iphone.gen3", tint: Theme.accent, title: "Paired Phone", subtitle: model.peerName)
                InsetDivider(leading: 52)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 11) {
                        iconBox("checkmark.shield.fill", tint: Theme.success)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Pinned Certificate")
                                .font(.subheadline.weight(.medium))
                            Text("SHA-256 fingerprint verified on every connection")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Copy") { model.copyText(peerFP) }
                            .buttonStyle(PillButtonStyle())
                    }
                    Text(peerFP)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 43)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            SectionHeader(title: "Connection")
            CardGroup {
                settingsRow(icon: model.connected ? "wifi" : "wifi.slash", tint: model.connected ? Theme.success : .secondary,
                            title: "Status", subtitle: model.connected ? "Connected to \(model.peerIP)" : (model.daemonUp ? "Waiting for phone" : "Daemon unavailable"))
                InsetDivider(leading: 52)
                settingsRow(icon: "dot.radiowaves.left.and.right", tint: Theme.accent, title: "Discovery",
                            subtitle: "UDP broadcast on 1716, direct discovery, and outbound dial to \(model.peerIP.isEmpty ? "the saved address" : model.peerIP)")
                InsetDivider(leading: 52)
                settingsRow(icon: "lock.fill", tint: Theme.accent, title: "Protocol",
                            subtitle: "KDE Connect v8 · TLS 1.2+ with mutual certificates · port 1716 · control 17416")
                InsetDivider(leading: 52)
                HStack(spacing: 8) {
                    Button("Restart btether") { model.restartDaemon() }
                        .buttonStyle(PillButtonStyle())
                    Button("Pair New Phone") { model.perform("pair") }
                        .buttonStyle(PillButtonStyle())
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            SectionHeader(title: "Local Data")
            CardGroup {
                settingsRow(icon: "message.fill", tint: Theme.accent, title: "Messages", subtitle: "\(model.threads.count) conversations cached · \(model.contacts.count) contacts")
                InsetDivider(leading: 52)
                settingsRow(icon: "bell.fill", tint: Theme.warning, title: "Notifications", subtitle: "\(model.notifications.count) active")
                InsetDivider(leading: 52)
                settingsRow(icon: "terminal.fill", tint: .secondary, title: "Run Commands", subtitle: "\(model.commands.count) configured · ~/.config/btether/commands")
                InsetDivider(leading: 52)
                settingsRow(icon: "folder.fill", tint: Theme.accent, title: "Folders", subtitle: "Received files go to ~/Downloads")
                InsetDivider(leading: 52)
                HStack(spacing: 8) {
                    Button("Open Downloads") { model.openDownloads() }
                        .buttonStyle(PillButtonStyle())
                    Button("Config Folder") { model.openConfigFolder() }
                        .buttonStyle(PillButtonStyle())
                    Button("Cache Folder") { model.openCacheFolder() }
                        .buttonStyle(PillButtonStyle())
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            SectionHeader(title: "Phone Notes")
            GlassCard(padding: 12, radius: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "doc.on.clipboard").foregroundStyle(Theme.accent).frame(width: 18)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Android 10+ blocks background clipboard reads. Mac → phone copies sync automatically; phone → Mac needs either Send Clipboard in KDE Connect's notification / Quick Settings tile, or the one-time adb workaround below for true automatic sync.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Button("Run ADB Auto-Sync Setup") { runAdbSetup() }
                                    .buttonStyle(PillButtonStyle(prominent: true))
                                Button("Copy Commands") {
                                    model.copyText("adb -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS\nadb -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow\nadb -d shell am force-stop org.kde.kdeconnect_tp")
                                }
                                .buttonStyle(PillButtonStyle())
                            }
                            if !adbStatus.isEmpty {
                                Text(adbStatus)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text("Requires USB debugging / wireless adb authorized once on the phone.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "lock.fill").foregroundStyle(model.supportsLock ? Theme.accent : .secondary).frame(width: 18)
                        Text(model.supportsLock ? "Remote lock is supported by this phone." : "Remote lock is not supported by this phone: KDE Connect Android does not advertise the lock capability on this device.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SectionHeader(title: "Permissions")
            CardGroup {
                HStack(spacing: 11) {
                    iconBox("bell.badge.fill", tint: Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Notifications")
                            .font(.subheadline.weight(.medium))
                        Text("Phone notifications, pings and file alerts are shown as native btether notifications.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(PillButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                InsetDivider(leading: 52)
                HStack(spacing: 11) {
                    iconBox("cursorarrow.motionlines", tint: Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Accessibility")
                            .font(.subheadline.weight(.medium))
                        Text("Needed only if you use your phone as a trackpad or keyboard for this Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(PillButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }

            SectionHeader(title: "About")
            GlassCard(padding: 18, radius: 20) {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("btether")
                            .font(.headline)
                        Text("Version 0.2.0 · Blood daemon + native SwiftUI")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Uses your existing Tether pairing identity. GPL-2.0.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    private func runAdbSetup() {
        adbStatus = "Running adb…"
        let cmd = "export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; adb devices; adb -d shell pm grant org.kde.kdeconnect_tp android.permission.READ_LOGS && adb -d shell appops set org.kde.kdeconnect_tp SYSTEM_ALERT_WINDOW allow && adb -d shell am force-stop org.kde.kdeconnect_tp"
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", cmd]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
                p.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: data, encoding: .utf8) ?? ""
                let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    if p.terminationStatus == 0 {
                        adbStatus = "Granted. KDE Connect restarted — phone → Mac clipboard sync is now automatic.\n" + String(trimmed.suffix(200))
                    } else {
                        adbStatus = "adb failed (is USB debugging enabled and the phone authorized?):\n" + String(trimmed.suffix(240))
                    }
                }
            } catch {
                DispatchQueue.main.async { adbStatus = "Could not run adb: \(error.localizedDescription)" }
            }
        }
    }

    private func iconBox(_ symbol: String, tint: Color) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.12))
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
        }
        .frame(width: 32, height: 32)
    }

    private func settingsRow(icon: String, tint: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 11) {
            iconBox(icon, tint: tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
