import SwiftUI
import AppKit

extension Notification.Name {
    /// Posted when the user clicks a native banner: expand the newest OTP notification.
    static let btetherExpandLatestCode = Notification.Name("btetherExpandLatestCode")
}

struct NotificationsPane: View {
    @EnvironmentObject var model: DaemonModel
    @State private var expandedId: String? = nil
    @State private var expandedReplyId: String? = nil
    @State private var replyText = ""
    @FocusState private var replyFocused: String?

    private struct AppGroup: Identifiable {
        let app: String
        let items: [PhoneNotification]
        var id: String { app }
        var latest: Int64 { items.map { $0.timeMs }.max() ?? 0 }
    }

    private var groups: [AppGroup] {
        let dict = Dictionary(grouping: model.notifications) { item in
            item.app.isEmpty ? "Notifications" : item.app
        }
        return dict.map { AppGroup(app: $0.key, items: $0.value.sorted { $0.timeMs > $1.timeMs }) }
            .sorted { $0.latest > $1.latest }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                PageHeader(title: "Notifications", subtitle: subtitle) {
                    HStack(spacing: 8) {
                        Button {
                            model.perform("syncnotifs")
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(PillButtonStyle())
                        if !model.notifications.isEmpty {
                            Button {
                                expandedId = nil
                                expandedReplyId = nil
                                model.dismissAllNotifications()
                            } label: {
                                Label("Clear All", systemImage: "trash")
                            }
                            .buttonStyle(PillButtonStyle())
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 12)

            Divider()

            if model.notifications.isEmpty {
                VStack {
                    Spacer()
                    EmptyStateCard(systemImage: "bell.slash", title: "No Notifications",
                                   message: "Notifications on \(model.peerName) show up here. Make sure notification sync is enabled in KDE Connect on your phone.")
                        .frame(maxWidth: 440)
                    Spacer()
                }
                .padding(28)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Text(group.app)
                                        .font(.headline)
                                    Text("\(group.items.count)")
                                        .font(.caption.weight(.semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                CardGroup {
                                    ForEach(Array(group.items.enumerated()), id: \.element.id) { index, item in
                                        notificationRow(item)
                                        if index < group.items.count - 1 {
                                            InsetDivider(leading: 60)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 680, alignment: .leading)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 22)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .background(LinearGradient(colors: [Color.primary.opacity(0.025), Color.clear], startPoint: .top, endPoint: .bottom))
                .onAppear {
                    // Surface the newest verification code right away: expand its notification
                    // so the Copy Code dropdown is visible without hunting for it.
                    if expandedId == nil,
                       let coded = model.notifications.first(where: { !$0.code.isEmpty }) {
                        expandedId = coded.id
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .btetherExpandLatestCode)) { _ in
                    if let coded = model.notifications.first(where: { !$0.code.isEmpty }) {
                        withAnimation(.easeInOut(duration: 0.2)) { expandedId = coded.id }
                    }
                }
            }
        }
    }

    private var subtitle: String {
        let n = model.notifications.count
        if n == 0 { return "Nothing active on \(model.peerName)" }
        return "\(n) active on \(model.peerName)"
    }

    @ViewBuilder
    private func notificationRow(_ item: PhoneNotification) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                AppIconBadge(appName: item.app, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.heading)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        if item.timeMs > 0 {
                            Text(Format.relative(item.timeMs))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .help(Format.fullTime(item.timeMs))
                        }
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expandedId == item.id ? 180 : 0))
                    }
                    if !item.text.isEmpty {
                        Text(item.text)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .lineLimit(expandedId == item.id ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if expandedId == item.id {
                        if !item.code.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(Theme.accent)
                                Text(item.code)
                                    .font(.system(.title3, design: .monospaced).weight(.semibold))
                                    .textSelection(.enabled)
                                Spacer()
                                Button {
                                    model.copyText(item.code)
                                } label: {
                                    Label("Copy Code", systemImage: "doc.on.doc")
                                }
                                .buttonStyle(PillButtonStyle(prominent: true))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .padding(.top, 6)
                        }
                        HStack(spacing: 14) {
                            if !item.replyId.isEmpty {
                                Button {
                                    expandedReplyId = item.id
                                    replyText = ""
                                    DispatchQueue.main.async { replyFocused = item.id }
                                } label: {
                                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                                }
                                .buttonStyle(.plain)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Theme.accent)
                            }
                            Button {
                                if expandedId == item.id { expandedId = nil }
                                model.dismissNotification(item.id)
                            } label: {
                                Label("Dismiss", systemImage: "xmark.circle")
                            }
                            .buttonStyle(.plain)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            if !item.text.isEmpty {
                                Button {
                                    model.copyText(item.text)
                                } label: {
                                    Label("Copy Text", systemImage: "doc.on.doc")
                                }
                                .buttonStyle(.plain)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Theme.accent)
                            }
                            Spacer()
                        }
                        .padding(.top, 2)
                    } else if !item.code.isEmpty {
                        Label("Code detected — click notification for code", systemImage: "key.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.top, 2)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { toggleExpanded(item) }

            if expandedReplyId == item.id {
                HStack(spacing: 8) {
                    TextField("Reply to \(item.heading)", text: $replyText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .focused($replyFocused, equals: item.id)
                        .onSubmit { sendReply(item) }
                    Button("Cancel") {
                        expandedReplyId = nil
                        replyText = ""
                    }
                    .buttonStyle(PillButtonStyle())
                    Button("Send") { sendReply(item) }
                        .buttonStyle(PillButtonStyle(prominent: true))
                        .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.leading, 48)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func toggleExpanded(_ item: PhoneNotification) {
        withAnimation(.easeInOut(duration: 0.2)) {
            if expandedId == item.id {
                expandedId = nil
                if expandedReplyId == item.id {
                    expandedReplyId = nil
                    replyText = ""
                }
            } else {
                expandedId = item.id
                expandedReplyId = nil
                replyText = ""
            }
        }
    }

    private func sendReply(_ item: PhoneNotification) {
        let text = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.replyNotification(item.id, text: text)
        expandedReplyId = nil
        replyText = ""
    }
}
