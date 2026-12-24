import SwiftUI
import AppKit

struct MainWindowView: View {
    @EnvironmentObject var model: DaemonModel

    var body: some View {
        HStack(spacing: 0) {
            SidebarView()
                .frame(width: 236)
            Divider()
            DetailContainerView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct DetailContainerView: View {
    @EnvironmentObject var model: DaemonModel

    var body: some View {
        Group {
            switch model.selectedSection {
            case .overview: OverviewPane()
            case .messages: MessagesPane()
            case .notifications: NotificationsPane()
            case .files: FilesPane()
            case .commands: CommandsPane()
            case .settings: SettingsPane()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject var model: DaemonModel

    private let mainSections: [AppSection] = [.overview, .messages, .notifications, .files, .commands]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brand
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

            deviceCard
                .padding(.horizontal, 12)
                .padding(.bottom, 14)

            Text("DEVICE")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
                .padding(.bottom, 6)

            VStack(spacing: 3) {
                ForEach(mainSections) { section in
                    SidebarRow(section: section,
                               selected: model.selectedSection == section,
                               badge: badge(for: section)) {
                        model.selectedSection = section
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 16)

            VStack(spacing: 3) {
                SidebarRow(section: .settings, selected: model.selectedSection == .settings, badge: nil) {
                    model.selectedSection = .settings
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            Divider()
                .padding(.horizontal, 14)

            footer
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .background(.regularMaterial)
    }

    private var brand: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 28, height: 28)
            Text("btether")
                .font(.title3.weight(.bold))
            Spacer()
        }
    }

    private var deviceCard: some View {
        GlassCard(padding: 10, radius: 14) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Theme.accent.opacity(0.13))
                    Image(systemName: model.connected ? "iphone.gen3" : "iphone.slash")
                        .font(.system(size: 17, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(model.connected ? Theme.accent : Color.secondary)
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 2) {
                    Text(model.peerName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(model.connected ? Theme.success : Color.secondary.opacity(0.5))
                            .frame(width: 6, height: 6)
                        Text(model.connected ? "Connected" : (model.daemonUp ? "Waiting for phone" : "Daemon down"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func badge(for section: AppSection) -> String? {
        switch section {
        case .messages:
            return model.threads.isEmpty ? nil : "\(model.threads.count)"
        case .notifications:
            return model.notifications.isEmpty ? nil : "\(model.notifications.count)"
        case .files:
            return model.sendingFile == nil ? nil : "…"
        case .commands:
            return nil
        default:
            return nil
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.connected {
                HStack(spacing: 6) {
                    if let pct = model.batteryPercent {
                        StatusPill(text: "\(pct)%", systemImage: model.charging ? "bolt.fill" : "battery.75percent",
                                   color: pct < 20 && !model.charging ? Theme.danger : (model.charging ? Theme.success : .secondary))
                    }
                    if model.state["signal"] != nil {
                        StatusPill(text: model.signalNetwork, systemImage: "cellularbars", color: .secondary)
                    }
                    Spacer(minLength: 0)
                }
                if !model.peerIP.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "wifi")
                            .font(.caption)
                        Text(model.peerIP)
                            .font(.caption)
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }
            } else if !model.daemonUp {
                Button("Restart btether") { model.restartDaemon() }
                    .buttonStyle(PillButtonStyle(prominent: true))
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Looking for your phone…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 4) {
                Text("TLS pinned")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Image(systemName: "checkmark.shield.fill")
                    .font(.caption2)
                    .foregroundStyle(Theme.success)
            }
        }
    }
}

struct SidebarRow: View {
    let section: AppSection
    let selected: Bool
    let badge: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: 20)
                Text(section.title)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(selected ? Color.white.opacity(0.22) : Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(selected ? Theme.accent : (hovering ? Color.primary.opacity(0.07) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Page scaffolding

struct PageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 24, weight: .bold))
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.bottom, 4)
    }
}

extension PageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String) {
        self.init(title: title, subtitle: subtitle) { EmptyView() }
    }
}

struct PageScaffold<Content: View>: View {
    let maxWidth: CGFloat
    @ViewBuilder var content: () -> Content

    init(maxWidth: CGFloat = 760, @ViewBuilder content: @escaping () -> Content) {
        self.maxWidth = maxWidth
        self.content = content
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                content()
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 26)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(
            LinearGradient(colors: [Color.primary.opacity(0.025), Color.clear], startPoint: .top, endPoint: .bottom)
        )
    }
}
