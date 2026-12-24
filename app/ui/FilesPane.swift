import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct FilesPane: View {
    @EnvironmentObject var model: DaemonModel
    @State private var isDropTargeted = false

    var body: some View {
        PageScaffold(maxWidth: 720) {
            PageHeader(title: "Files", subtitle: "Send files to \(model.peerName), or drop them anywhere in this window.") {
                Button {
                    chooseFiles()
                } label: {
                    Label("Choose Files…", systemImage: "arrow.up.doc")
                }
                .buttonStyle(PillButtonStyle(prominent: true))
                .disabled(!model.connected || model.daemonUp == false)
            }

            sendCard

            SectionHeader(title: "Transfers", trailing: "Open Downloads") {
                model.openDownloads()
            }

            if model.transfers.isEmpty {
                EmptyStateCard(systemImage: "arrow.up.arrow.down", title: "No Transfers Yet",
                               message: "Files you send or receive are saved to your Downloads folder and listed here.")
            } else {
                CardGroup {
                    ForEach(Array(model.transfers.enumerated()), id: \.element.id) { index, item in
                        TransferRow(item: item, deviceName: model.peerName)
                        if index < model.transfers.count - 1 {
                            InsetDivider(leading: 58)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundStyle(Theme.success)
                Text("Files travel over a separate TLS connection pinned to your phone's certificate. Received files are saved to ~/Downloads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        }
        .overlay {
            if isDropTargeted && model.connected {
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
            guard model.connected else { return false }
            handleDrop(providers)
            return true
        }
    }

    private var sendCard: some View {
        GlassCard(padding: 18, radius: 20) {
            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Theme.accent.opacity(0.13))
                    Image(systemName: "arrow.up.doc.fill")
                        .font(.system(size: 24, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Theme.accent)
                }
                .frame(width: 54, height: 54)

                VStack(alignment: .leading, spacing: 3) {
                    if let sending = model.sendingFile {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Sending \(sending)…")
                                .font(.headline)
                                .lineLimit(1)
                        }
                        Text("Waiting for your phone to accept the transfer.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Send Files to \(model.peerName)")
                            .font(.headline)
                        Text("Choose one or more files, or drag them onto this window. Large files stream over a pinned TLS side channel.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    chooseFiles()
                } label: {
                    Label("Choose Files…", systemImage: "folder")
                }
                .buttonStyle(PillButtonStyle())
                .disabled(!model.connected || model.sendingFile != nil)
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

struct TransferRow: View {
    let item: TransferItem
    let deviceName: String

    private var isOutgoing: Bool { item.direction == "outgoing" }
    private var failed: Bool { item.status == "failed" }

    private var icon: String {
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "heic", "gif", "webp": return "photo.fill"
        case "pdf": return "doc.richtext.fill"
        case "zip", "rar", "7z", "tar", "gz": return "archivebox.fill"
        case "mp3", "m4a", "wav", "flac": return "music.note"
        case "mp4", "mov", "mkv": return "film.fill"
        case "txt", "md": return "doc.text.fill"
        default: return "doc.fill"
        }
    }

    private var tint: Color {
        if failed { return Theme.warning }
        switch item.direction {
        case "outgoing": return Theme.accent
        case "incoming": return Theme.success
        default: return .purple
        }
    }

    private var directionLabel: String {
        switch item.direction {
        case "outgoing": return "To \(deviceName)"
        case "incoming": return "From \(deviceName)"
        default: return "Attachment from \(deviceName)"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(tint.opacity(0.12))
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Text("\(directionLabel) · \(Format.bytes(item.size))")
                    if item.ts > 0 {
                        Text("·")
                        Text(Format.relative(item.ts))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 8)
            if failed {
                Label("Failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.warning)
            } else {
                Image(systemName: isOutgoing ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 17))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isOutgoing ? Theme.success : Theme.accent)
                    .help(isOutgoing ? "Sent" : "Saved to Downloads")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}
