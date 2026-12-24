import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct MenuBarPopover: View {
    @EnvironmentObject var model: DaemonModel
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if !model.daemonUp {
                daemonDownCard
            } else if model.connected {
                deviceCard
                if model.hasMedia {
                    nowPlayingCard
                }
            } else {
                disconnectedCard
            }

            menuRows
        }
        .padding(12)
        .frame(width: Theme.popoverWidth)
        .overlay {
            if isDropTargeted && model.connected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .overlay {
                        Label("Send to \(model.peerName)", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTargeted) { providers in
            guard model.connected else { return false }
            handleDrop(providers)
            return true
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Text("btether")
                .font(.title3.weight(.bold))
            Spacer()
            HStack(spacing: 5) {
                Circle()
                    .fill(model.connected ? Theme.success : Color.secondary.opacity(0.5))
                    .frame(width: 7, height: 7)
                Text(model.connected ? "Connected" : (model.daemonUp ? "Not Connected" : "Daemon Unavailable"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 2)
    }

    // MARK: Device card

    private var deviceCard: some View {
        GlassCard(padding: 12, radius: 20) {
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 26, weight: .light))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Theme.accent)
                        .frame(width: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.peerName)
                            .font(.headline)
                            .lineLimit(1)
                        HStack(spacing: 10) {
                            if let pct = model.batteryPercent {
                                Label("\(pct)%", systemImage: batterySymbol(pct, charging: model.charging))
                            }
                            if !model.signalNetwork.isEmpty && model.state["signal"] != nil {
                                Label(model.signalNetwork, systemImage: "cellularbars")
                            }
                            if model.charging {
                                Label("Charging", systemImage: "bolt.fill")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if model.lockedKnown {
                        Image(systemName: model.locked ? "lock.fill" : "lock.open.fill")
                            .font(.callout)
                            .foregroundStyle(model.locked ? Theme.accent : Color.secondary)
                            .help(model.locked ? "Phone locked" : "Phone unlocked")
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)

                HStack(spacing: 4) {
                    GlassCircleButton(title: "Find", systemImage: "speaker.wave.3.fill") { model.ring() }
                    if model.supportsLock {
                        GlassCircleButton(title: "Lock", systemImage: "lock.fill") { model.lockPhone() }
                    }
                    GlassCircleButton(title: "Clipboard", systemImage: "doc.on.clipboard") { model.sendClipboard() }
                    GlassCircleButton(title: "Send Files", systemImage: "arrow.up.doc") { chooseFiles() }
                }
            }
        }
    }

    private var disconnectedCard: some View {
        GlassCard(padding: 16, radius: 20) {
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not Connected")
                        .font(.subheadline.weight(.semibold))
                    Text("Looking for your phone on Wi-Fi and the last known address…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var daemonDownCard: some View {
        GlassCard(padding: 16, radius: 20) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Daemon unavailable")
                            .font(.subheadline.weight(.semibold))
                        Text("The background btether daemon is not answering.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button("Restart btether") { model.restartDaemon() }
                    .buttonStyle(PillButtonStyle(prominent: true))
            }
        }
    }

    // MARK: Now Playing

    private var nowPlayingCard: some View {
        GlassCard(padding: 10, radius: 16) {
            HStack(spacing: 10) {
                Group {
                    if let art = model.mediaArt {
                        Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "music.note")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.primary.opacity(0.06))
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.mediaTitle)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(model.mediaArtist.isEmpty ? model.mediaPlayer : model.mediaArtist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 10) {
                    CircleIconButton(systemImage: model.mediaPlaying ? "pause.fill" : "play.fill",
                                     size: 30, filled: true, help: model.mediaPlaying ? "Pause" : "Play") {
                        model.mediaToggle()
                    }
                    CircleIconButton(systemImage: "forward.fill", size: 28, help: "Next") {
                        model.mediaNext()
                    }
                }
            }
        }
    }

    // MARK: Menu rows

    private var menuRows: some View {
        VStack(spacing: 2) {
            MenuRow(title: "Open btether", systemImage: "macwindow") {
                model.showMainWindow()
            }
            MenuRow(title: "Settings…", systemImage: "gearshape") {
                model.showMainWindow(section: .settings)
            }
            MenuRow(title: "Quit btether", systemImage: "power") {
                model.quitApp()
            }
        }
        .padding(.top, 2)
    }

    private func batterySymbol(_ pct: Int, charging: Bool) -> String {
        if charging { return "battery.100percent.bolt" }
        if pct <= 10 { return "battery.0percent" }
        if pct <= 30 { return "battery.25percent" }
        if pct <= 55 { return "battery.50percent" }
        if pct <= 80 { return "battery.75percent" }
        return "battery.100percent"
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
                    DispatchQueue.main.async {
                        model.sendFile(url.path)
                    }
                }
            }
        }
    }
}

struct MenuRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: systemImage)
                    .font(.system(size: 13.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 13.5))
                Spacer()
            }
            .foregroundStyle(hovering ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hovering ? Theme.accent : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
