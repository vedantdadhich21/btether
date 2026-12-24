import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct OverviewPane: View {
    @EnvironmentObject var model: DaemonModel
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            if !model.daemonUp {
                offlineState(title: "Daemon Unavailable", message: "The background btether daemon is not answering.", showRestart: true)
            } else if !model.connected {
                offlineState(title: "Waiting for \(model.about["device_name"] ?? "your Mac")'s phone", message: "Make sure KDE Connect is open on your phone and both devices are on the same Wi-Fi network. btether also tries the last known address.", showRestart: false)
            } else {
                connectedOverview
            }
        }
    }

    private func offlineState(title: String, message: String, showRestart: Bool) -> some View {
        VStack(spacing: 18) {
            Spacer()
            GlassCard(padding: 26, radius: 22) {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Theme.accent.opacity(0.12))
                        if showRestart {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(Theme.warning)
                        } else {
                            ProgressView()
                                .controlSize(.regular)
                        }
                    }
                    .frame(width: 72, height: 72)
                    Text(title)
                        .font(.title3.weight(.semibold))
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 420)
                    HStack(spacing: 10) {
                        if showRestart {
                            Button("Restart btether") { model.restartDaemon() }
                                .buttonStyle(PillButtonStyle(prominent: true))
                        }
                        Button("Refresh") { model.refreshSoon() }
                            .buttonStyle(PillButtonStyle(prominent: false))
                    }
                }
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: 540)
            Spacer()
        }
        .padding(32)
    }

    private var connectedOverview: some View {
        PageScaffold(maxWidth: 760) {
            PageHeader(title: "Overview", subtitle: "\(model.peerName) · \(model.peerIP)") {
                CircleIconButton(systemImage: "arrow.clockwise", size: 32, help: "Refresh") {
                    model.refreshSoon()
                }
            }

            heroCard

            if model.callState == "ringing" {
                callCard
            }

            NowPlayingCard()
                .environmentObject(model)

            HStack(alignment: .top, spacing: 14) {
                statBattery
                statSignal
                statConnection
            }

            SectionHeader(title: "Quick Actions")
            quickActions

            if !model.notifications.isEmpty {
                SectionHeader(title: "Notifications", trailing: "Show All") {
                    model.selectedSection = .notifications
                }
                notificationsPreview
            }

            if !model.transfers.isEmpty {
                SectionHeader(title: "Recent Files", trailing: "Show All") {
                    model.selectedSection = .files
                }
                transfersPreview
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        Label("Drop to send to \(model.peerName)", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
            return true
        }
    }

    // MARK: Hero

    private var heroCard: some View {
        GlassCard(padding: 18, radius: 22) {
            VStack(spacing: 16) {
                HStack(spacing: 16) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "iphone.gen3")
                            .font(.system(size: 31, weight: .light))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 68, height: 68)
                    .shadow(color: Theme.accent.opacity(0.28), radius: 10, x: 0, y: 4)

                    VStack(alignment: .leading, spacing: 7) {
                        Text(model.peerName)
                            .font(.title2.weight(.bold))
                            .lineLimit(1)
                        HStack(spacing: 7) {
                            StatusPill(text: "Connected", systemImage: "circle.fill", color: Theme.success)
                            if model.lockedKnown {
                                StatusPill(text: model.locked ? "Locked" : "Unlocked", systemImage: model.locked ? "lock.fill" : "lock.open.fill", color: model.locked ? Theme.accent : .secondary)
                            }
                            if !model.callState.isEmpty && model.callState != "talking" {
                                StatusPill(text: model.callState == "ringing" ? "Incoming call" : "Missed call", systemImage: "phone.fill", color: Theme.warning)
                            }
                        }
                        Text(model.peerIP)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    BatteryGauge(percent: model.batteryPercent, charging: model.charging)
                }

                Divider()

                HStack(spacing: 4) {
                    GlassCircleButton(title: "Find", systemImage: "speaker.wave.3.fill") { model.ring() }
                    GlassCircleButton(title: "Clipboard", systemImage: "doc.on.clipboard") { model.sendClipboard() }
                    GlassCircleButton(title: "Send Files", systemImage: "arrow.up.doc") { chooseFiles() }
                    if model.supportsLock {
                        GlassCircleButton(title: "Lock", systemImage: "lock.fill") { model.lockPhone() }
                    }
                    if model.callState == "ringing" {
                        GlassCircleButton(title: "Mute", systemImage: "speaker.slash.fill") { model.muteRinger() }
                    }
                }
            }
        }
    }

    private var callCard: some View {
        GlassCard(padding: 14, radius: 18) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Theme.warning.opacity(0.18))
                    Image(systemName: "phone.arrow.down.left.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.warning)
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Incoming call")
                        .font(.subheadline.weight(.semibold))
                    Text(model.state["call_who"]?.isEmpty == false ? (model.state["call_who"] ?? "") : "Your phone is ringing")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    model.muteRinger()
                } label: {
                    Label("Mute Ringer", systemImage: "speaker.slash.fill")
                }
                .buttonStyle(PillButtonStyle(prominent: true))
            }
        }
    }

    // MARK: Stats

    private var statBattery: some View {
        StatCard(title: "Battery", icon: model.charging ? "bolt.fill" : "battery.75percent", tint: model.charging ? Theme.success : ((model.batteryPercent ?? 100) < 20 ? Theme.danger : Theme.accent)) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(model.batteryPercent.map { "\($0)%" } ?? "—")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                if model.charging {
                    Image(systemName: "bolt.fill")
                        .font(.callout)
                        .foregroundStyle(Theme.success)
                }
            }
            Text(model.batteryPercent == nil ? "Not reported yet" : (model.charging ? "Charging" : "On battery"))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let pct = model.batteryPercent {
                ProgressView(value: Double(pct), total: 100)
                    .tint(model.charging ? Theme.success : (pct < 20 ? Theme.danger : Theme.accent))
            } else {
                ProgressView(value: 0, total: 100).tint(Theme.accent)
            }
        }
    }

    private var statSignal: some View {
        StatCard(title: "Cellular", icon: "cellularbars", tint: Theme.accent) {
            Text(model.state["signal"] == nil ? "—" : model.signalNetwork)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .lineLimit(1)
            HStack(spacing: 4) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule()
                        .fill(i < model.signalStrength ? Theme.accent : Color.primary.opacity(0.12))
                        .frame(width: 14, height: 7)
                }
            }
            Text(model.state["signal"] == nil ? "Not reported yet" : "Signal \(model.signalStrength) of 4")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statConnection: some View {
        StatCard(title: "Connection", icon: "checkmark.shield.fill", tint: Theme.success) {
            Text(model.connected ? "TLS pinned" : "Offline")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .lineLimit(1)
            Text(model.peerIP.isEmpty ? "No peer address" : model.peerIP)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text("Port 1716 · AES-GCM")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Quick actions

    private var quickActions: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            QuickActionTile(title: "Find Phone", subtitle: "Ring at full volume", systemImage: "speaker.wave.3.fill", tint: Theme.accent) {
                model.ring()
            }
            if model.supportsLock {
                QuickActionTile(title: "Lock Phone", subtitle: "Lock it now", systemImage: "lock.fill", tint: Theme.accent) {
                    model.lockPhone()
                }
            }
            if model.callState == "ringing" {
                QuickActionTile(title: "Mute Ringer", subtitle: "Silence incoming call", systemImage: "speaker.slash.fill", tint: Theme.warning) {
                    model.muteRinger()
                }
            }
            QuickActionTile(title: "Send Clipboard", subtitle: "Mac to phone", systemImage: "doc.on.clipboard", tint: Theme.accent) {
                model.sendClipboard()
            }
            QuickActionTile(title: "Send File", subtitle: "Pick files to send", systemImage: "arrow.up.doc.fill", tint: Theme.accent) {
                chooseFiles()
            }
            QuickActionTile(title: "Ping Phone", subtitle: "Send a notification", systemImage: "bell.fill", tint: Theme.accent) {
                model.ping("Hello from your Mac")
            }
        }
    }

    // MARK: Previews

    private var notificationsPreview: some View {
        CardGroup {
            ForEach(Array(model.notifications.prefix(3).enumerated()), id: \.element.id) { index, item in
                HStack(alignment: .top, spacing: 12) {
                    AppIconBadge(appName: item.app, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(item.app)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if item.timeMs > 0 {
                                Text(Format.relative(item.timeMs))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack(spacing: 8) {
                            Text(item.heading)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if !item.code.isEmpty {
                                Button {
                                    model.copyText(item.code)
                                } label: {
                                    Text("Copy \(item.code)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if !item.text.isEmpty {
                            Text(item.text)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                if index < min(3, model.notifications.count) - 1 {
                    InsetDivider(leading: 60)
                }
            }
        }
    }

    private var transfersPreview: some View {
        CardGroup {
            ForEach(Array(model.transfers.prefix(3).enumerated()), id: \.element.id) { index, item in
                OverviewTransferRow(item: item, deviceName: model.peerName)
                if index < min(3, model.transfers.count) - 1 {
                    InsetDivider(leading: 56)
                }
            }
        }
    }

    private func chooseFiles() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Send"
        panel.message = "Choose files to send to \(model.peerName)"
        if panel.runModal() == .OK {
            model.sendFiles(panel.urls.map { $0.path })
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    url = u
                } else if let s = item as? String {
                    url = URL(string: s)
                }
                if let url, url.isFileURL {
                    DispatchQueue.main.async { model.sendFile(url.path) }
                }
            }
        }
    }
}

// MARK: - Components

struct BatteryGauge: View {
    let percent: Int?
    let charging: Bool

    private var tint: Color {
        if charging { return Theme.success }
        if let p = percent, p < 20 { return Theme.danger }
        return Theme.accent
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.08), lineWidth: 7)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, min(100, percent ?? 0))) / 100.0)
                .stroke(tint, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 1) {
                if charging {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                        .foregroundStyle(tint)
                }
                Text(percent.map { "\($0)%" } ?? "—")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .frame(width: 68, height: 68)
    }
}

struct StatCard<Content: View>: View {
    let title: String
    let icon: String
    let tint: Color
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Text(title.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
    }
}

struct QuickActionTile: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(tint.opacity(0.13))
                    Image(systemName: systemImage)
                        .font(.system(size: 15, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(tint)
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(hovering ? tint.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: hovering ? 1.2 : 0.7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct NowPlayingCard: View {
    @EnvironmentObject var model: DaemonModel
    @State private var volumeDraft: Double = 0
    @State private var volumeEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "Now Playing", trailing: model.mediaPlayer.isEmpty ? nil : model.mediaPlayer)
            GlassCard(padding: 16, radius: 20) {
                if model.hasMedia {
                    VStack(spacing: 14) {
                        HStack(spacing: 14) {
                            artwork
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.mediaTitle)
                                    .font(.headline)
                                    .lineLimit(1)
                                let sub = [model.mediaArtist, model.mediaAlbum].filter { !$0.isEmpty }.joined(separator: " · ")
                                Text(sub.isEmpty ? "Unknown artist" : sub)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text(model.mediaPlaying ? "Playing on your phone" : "Paused on your phone")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            HStack(spacing: 12) {
                                CircleIconButton(systemImage: "backward.fill", size: 34, disabled: !model.canMediaPrev, help: "Previous") {
                                    model.mediaPrev()
                                }
                                CircleIconButton(systemImage: model.mediaPlaying ? "pause.fill" : "play.fill", size: 46, filled: true, help: model.mediaPlaying ? "Pause" : "Play") {
                                    model.mediaToggle()
                                }
                                CircleIconButton(systemImage: "forward.fill", size: 34, disabled: !model.canMediaNext, help: "Next") {
                                    model.mediaNext()
                                }
                            }
                        }

                        if model.mediaLength > 0 {
                            VStack(spacing: 4) {
                                ProgressView(value: Double(min(max(model.mediaPos, 0), model.mediaLength)), total: Double(max(1, model.mediaLength)))
                                    .tint(Theme.accent)
                                HStack {
                                    Text(Format.duration(model.mediaPos))
                                    Spacer()
                                    HStack(spacing: 12) {
                                        if model.canMediaSeek {
                                            Button { model.seek(-15000) } label: {
                                                Label("15 sec back", systemImage: "gobackward.15")
                                                    .labelStyle(.iconOnly)
                                            }
                                            .buttonStyle(.plain)
                                            .foregroundStyle(.secondary)
                                            .help("Back 15 seconds")
                                            Button { model.seek(15000) } label: {
                                                Label("15 sec forward", systemImage: "goforward.15")
                                                    .labelStyle(.iconOnly)
                                            }
                                            .buttonStyle(.plain)
                                            .foregroundStyle(.secondary)
                                            .help("Forward 15 seconds")
                                        }
                                    }
                                    Spacer()
                                    Text(Format.duration(model.mediaLength))
                                }
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            }
                        }

                        Divider()

                        HStack(spacing: 10) {
                            Image(systemName: "speaker.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(value: $volumeDraft, in: 0...100, onEditingChanged: { editing in
                                volumeEditing = editing
                                if !editing {
                                    model.setPlayerVolume(Int(volumeDraft.rounded()))
                                }
                            })
                            .tint(Theme.accent)
                            .disabled(model.mediaPlayer.isEmpty)
                            Image(systemName: "speaker.wave.3.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(Int(volumeDraft.rounded()))")
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(width: 26, alignment: .trailing)
                        }
                    }
                } else {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                            Image(systemName: "music.note")
                                .font(.system(size: 20, weight: .light))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: 52, height: 52)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Nothing playing")
                                .font(.subheadline.weight(.semibold))
                            Text("Start music or a video on your phone to control it here.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
        }
        .onAppear { volumeDraft = Double(model.mediaVolume) }
        .onChange(of: model.mediaVolume) { newValue in
            if !volumeEditing { volumeDraft = Double(newValue) }
        }
    }

    private var artwork: some View {
        Group {
            if let art = model.mediaArt {
                Image(nsImage: art)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(colors: [Theme.accent.opacity(0.35), Color.purple.opacity(0.3)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
        }
        .frame(width: 76, height: 76)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
    }
}

struct OverviewTransferRow: View {
    let item: TransferItem
    let deviceName: String

    private var icon: String {
        switch item.direction {
        case "outgoing": return "arrow.up.circle.fill"
        case "incoming": return "arrow.down.circle.fill"
        default: return "paperclip.circle.fill"
        }
    }

    private var tint: Color {
        if item.status == "failed" { return Theme.warning }
        switch item.direction {
        case "outgoing": return Theme.accent
        case "incoming": return Theme.success
        default: return .purple
        }
    }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 19))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(item.direction == "outgoing" ? "To" : "From") \(deviceName) · \(Format.bytes(item.size))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(item.status == "sent" || item.status == "saved" ? "Done" : "Failed")
                .font(.caption.weight(.semibold))
                .foregroundStyle(item.status == "failed" ? Theme.warning : Theme.success)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
