import SwiftUI
import AppKit

struct CommandsPane: View {
    @EnvironmentObject var model: DaemonModel
    @State private var drafts: [RemoteCommand] = []
    @State private var dirty = false
    @State private var loaded = false

    var body: some View {
        PageScaffold(maxWidth: 720) {
            PageHeader(title: "Commands", subtitle: "\(model.peerName) can run these on this Mac from Run Command in KDE Connect.") {
                HStack(spacing: 8) {
                    Button {
                        let id = "cmd_\(Int(Date().timeIntervalSince1970 * 1000))"
                        drafts.append(RemoteCommand(id: id, name: "", command: ""))
                        dirty = true
                    } label: {
                        Label("Add Command", systemImage: "plus")
                    }
                    .buttonStyle(PillButtonStyle())
                    Button {
                        model.saveCommands(drafts)
                        dirty = false
                    } label: {
                        Label("Save & Share", systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(!dirty)
                }
            }

            GlassCard(padding: 12, radius: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Theme.accent)
                    Text("Commands run as your user account with /bin/sh. Only add commands you trust. Changes are shared with your phone when you save.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SectionHeader(title: "On this Mac", trailing: dirty ? "Unsaved changes" : "\(drafts.count) command\(drafts.count == 1 ? "" : "s")")

            if drafts.isEmpty {
                EmptyStateCard(systemImage: "terminal", title: "No Commands", message: "Add a command above and it will appear on your phone under Run Command.", actionTitle: "Add Command") {
                    let id = "cmd_\(Int(Date().timeIntervalSince1970 * 1000))"
                    drafts.append(RemoteCommand(id: id, name: "", command: ""))
                    dirty = true
                }
            } else {
                CardGroup {
                    ForEach(Array(drafts.enumerated()), id: \.element.id) { index, _ in
                        commandRow(index: index)
                        if index < drafts.count - 1 {
                            InsetDivider(leading: 52)
                        }
                    }
                }
            }

            SectionHeader(title: "Recent Runs", trailing: model.runLog.isEmpty ? nil : "\(model.runLog.count)")
            if model.runLog.isEmpty {
                EmptyStateCard(systemImage: "clock.arrow.circlepath", title: "No Runs Yet", message: "When your phone triggers a command, its result appears here.")
            } else {
                CardGroup {
                    ForEach(Array(model.runLog.enumerated()), id: \.element.id) { index, entry in
                        runRow(entry)
                        if index < model.runLog.count - 1 {
                            InsetDivider(leading: 52)
                        }
                    }
                }
            }
        }
        .onAppear {
            if !loaded {
                drafts = model.commands
                loaded = true
            }
        }
        .onChange(of: model.commands) { newValue in
            if !dirty && loaded {
                drafts = newValue
            } else if !loaded && !newValue.isEmpty {
                drafts = newValue
                loaded = true
            }
        }
    }

    @ViewBuilder
    private func commandRow(index: Int) -> some View {
        if index < drafts.count {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.accent.opacity(0.12))
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                .frame(width: 32, height: 32)
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    TextField("Name", text: Binding(
                        get: { index < drafts.count ? drafts[index].name : "" },
                        set: { if index < drafts.count { drafts[index].name = $0; dirty = true } }
                    ))
                    .textFieldStyle(.plain)
                    .font(.subheadline.weight(.semibold))

                    TextField("Command (runs with /bin/sh)", text: Binding(
                        get: { index < drafts.count ? drafts[index].command : "" },
                        set: { if index < drafts.count { drafts[index].command = $0; dirty = true } }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                CircleIconButton(systemImage: "trash", size: 28, tint: Theme.danger, help: "Delete command") {
                    if index < drafts.count {
                        drafts.remove(at: index)
                        dirty = true
                    }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func runRow(_ entry: RunLogEntry) -> some View {
        let name = model.commands.first { $0.id == entry.key }?.name ?? entry.key
        return HStack(spacing: 11) {
            Image(systemName: entry.exitCode == 0 ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .font(.system(size: 17))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(entry.exitCode == 0 ? Theme.success : Theme.danger)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text("Exit code \(entry.exitCode) · \(Format.relative(entry.ts))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(entry.exitCode == 0 ? "Succeeded" : "Failed")
                .font(.caption.weight(.semibold))
                .foregroundStyle(entry.exitCode == 0 ? Theme.success : Theme.danger)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
