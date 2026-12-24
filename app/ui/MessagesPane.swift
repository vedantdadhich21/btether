import SwiftUI
import AppKit

struct MessagesPane: View {
    @EnvironmentObject var model: DaemonModel
    @State private var searchText = ""
    @State private var selectedThreadId: String? = nil
    @State private var composerText = ""
    @State private var showNewMessage = false

    private var selectedThread: SMSThread? {
        guard let id = selectedThreadId else { return nil }
        return model.threads.first { $0.id == id }
    }

    private var filteredThreads: [SMSThread] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return model.threads }
        return model.threads.filter {
            $0.displayName.localizedCaseInsensitiveContains(q) ||
            $0.address.localizedCaseInsensitiveContains(q) ||
            $0.body.localizedCaseInsensitiveContains(q)
        }
    }

    private var messages: [SMSLine] {
        guard let id = selectedThreadId else { return [] }
        return model.messagesByThread[id] ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Messages", subtitle: headerSubtitle) {
                HStack(spacing: 8) {
                    Button {
                        model.perform("syncsms")
                    } label: {
                        Label("Sync", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(PillButtonStyle())
                    Button {
                        showNewMessage = true
                    } label: {
                        Label("New Message", systemImage: "square.and.pencil")
                    }
                    .buttonStyle(PillButtonStyle(prominent: true))
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 24)
            .padding(.bottom, 12)

            Divider()

            if model.threads.isEmpty {
                Spacer()
                EmptyStateCard(systemImage: "message", title: "No Conversations", message: "Text messages from your phone appear here. Make sure KDE Connect has SMS permission on your phone.", actionTitle: "Sync Messages") {
                    model.perform("syncsms")
                }
                .frame(maxWidth: 420)
                Spacer()
            } else {
                HStack(spacing: 0) {
                    threadList
                        .frame(width: 300)
                    Divider()
                    conversationPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onAppear {
            if selectedThreadId == nil, let first = model.threads.first {
                select(first)
            }
        }
        .onChange(of: model.threads.count) { _ in
            if selectedThreadId == nil, let first = model.threads.first {
                select(first)
            }
        }
        .sheet(isPresented: $showNewMessage) {
            NewMessageSheet()
                .environmentObject(model)
        }
    }

    private var headerSubtitle: String {
        if model.threads.isEmpty { return "Texts sync from \(model.peerName)" }
        return "\(model.threads.count) conversations synced from \(model.peerName)"
    }

    private func select(_ thread: SMSThread) {
        selectedThreadId = thread.id
        composerText = ""
        model.loadMessages(thread.id)
    }

    // MARK: Thread list

    private var threadList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(filteredThreads) { thread in
                        ThreadRow(thread: thread, selected: selectedThreadId == thread.id) {
                            select(thread)
                        }
                    }
                    if filteredThreads.isEmpty {
                        Text("No matching conversations")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 28)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }
        }
        .background(.regularMaterial)
    }

    // MARK: Conversation

    @ViewBuilder
    private var conversationPane: some View {
        if let thread = selectedThread {
            VStack(spacing: 0) {
                HStack(spacing: 11) {
                    InitialsAvatar(name: thread.displayName, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(thread.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Text(thread.address)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        model.requestHistory(thread.id)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            model.loadMessages(thread.id)
                        }
                    } label: {
                        Label("Load Earlier", systemImage: "arrow.up.circle")
                    }
                    .buttonStyle(PillButtonStyle())
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 11)

                Divider()

                if messages.isEmpty {
                    Spacer()
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading conversation…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                } else {
                    MessageScrollView(messages: messages)
                }

                Divider()
                composer(for: thread)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        } else {
            VStack(spacing: 10) {
                Image(systemName: "message")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.secondary)
                Text("Select a conversation")
                    .font(.headline)
                Text("Choose a thread on the left to read and reply.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func composer(for thread: SMSThread) -> some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Text Message", text: $composerText)
                .textFieldStyle(.plain)
                .font(.body)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7)
                )
                .onSubmit { send(to: thread) }

            CircleIconButton(systemImage: "arrow.up.circle.fill", size: 34, filled: true,
                             disabled: composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                             help: "Send") {
                send(to: thread)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.regularMaterial)
    }

    private func send(to thread: SMSThread) {
        let text = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.sendSMS(threadId: thread.id, address: thread.address, text: text)
        composerText = ""
    }
}

struct ThreadRow: View {
    let thread: SMSThread
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                InitialsAvatar(name: thread.displayName, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(thread.displayName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Format.threadTime(thread.dateMs))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Text(thread.body.isEmpty ? "No message text" : thread.body)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? Theme.accent.opacity(0.15) : (hovering ? Color.primary.opacity(0.05) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct MessageScrollView: View {
    let messages: [SMSLine]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(messages) { msg in
                        MessageBubble(message: msg)
                            .id(msg.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .onAppear {
                if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
            .onChange(of: messages.count) { _ in
                if let last = messages.last {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MessageBubble: View {
    let message: SMSLine
    private var outgoing: Bool { message.type == 2 }

    var body: some View {
        HStack {
            if outgoing { Spacer(minLength: 80) }
            VStack(alignment: outgoing ? .trailing : .leading, spacing: 3) {
                Text(message.body)
                    .font(.body)
                    .foregroundStyle(outgoing ? Color.white : Color.primary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(outgoing ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.08)))
                    )
                Text(Format.fullTime(message.dateMs))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            if !outgoing { Spacer(minLength: 80) }
        }
        .frame(maxWidth: .infinity)
    }
}

struct NewMessageSheet: View {
    @EnvironmentObject var model: DaemonModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var text = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("New Message")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("TO")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("Name or phone number", text: $address)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .focused($addressFocused)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("MESSAGE")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("Message", text: $text, axis: .vertical)
                    .lineLimit(3...6)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(PillButtonStyle())
                Button("Send") {
                    let a = address.trimmingCharacters(in: .whitespacesAndNewlines)
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !a.isEmpty, !t.isEmpty else { return }
                    model.sendNewSMS(address: a, text: t)
                    dismiss()
                }
                .buttonStyle(PillButtonStyle(prominent: true))
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear { addressFocused = true }
    }
}
