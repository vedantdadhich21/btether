import SwiftUI
import AppKit

// MARK: - Design tokens

enum Theme {
    static let accent = Color.accentColor
    static let success = Color.green
    static let warning = Color.orange
    static let danger = Color.red
    static let panelRadius: CGFloat = 18
    static let popoverWidth: CGFloat = 344
}

// MARK: - Card surfaces

struct GlassCard<Content: View>: View {
    var padding: CGFloat = 14
    var radius: CGFloat = Theme.panelRadius
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
            )
            .shadow(color: Color.black.opacity(0.10), radius: 10, x: 0, y: 4)
    }
}

struct CardGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
    }
}

struct InsetDivider: View {
    var leading: CGFloat = 16
    var body: some View {
        Divider()
            .padding(.leading, leading)
    }
}

// MARK: - Buttons

struct GlassCircleButton: View {
    let title: String
    let systemImage: String
    var size: CGFloat = 40
    var tint: Color = Theme.accent
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.40, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(disabled ? Color.secondary : tint)
                    .frame(width: size, height: size)
                    .background(.thinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .help(title)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

struct PillButtonStyle: ButtonStyle {
    var prominent: Bool = false
    var tint: Color = Theme.accent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(prominent ? tint.opacity(configuration.isPressed ? 0.75 : 1) : Color.primary.opacity(configuration.isPressed ? 0.16 : 0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(prominent ? 0 : 0.10), lineWidth: 0.7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct CircleIconButton: View {
    let systemImage: String
    var size: CGFloat = 32
    var tint: Color = Theme.accent
    var filled: Bool = false
    var disabled: Bool = false
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.44, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(filled ? Color.white : (disabled ? Color.secondary.opacity(0.5) : tint))
                .frame(width: size, height: size)
                .background(filled ? AnyShapeStyle(tint) : AnyShapeStyle(Color.primary.opacity(0.07)), in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(filled ? 0 : 0.08), lineWidth: 0.6))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }
}

// MARK: - Pills / badges

struct StatusPill: View {
    let text: String
    var systemImage: String? = nil
    var color: Color = .secondary
    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
            }
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(color.opacity(0.12), in: Capsule())
    }
}

struct SectionHeader: View {
    let title: String
    var trailing: String? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.headline)
            Spacer()
            if let trailing, let action {
                Button(trailing, action: action)
                    .buttonStyle(.plain)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Theme.accent)
            } else if let trailing {
                Text(trailing)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct EmptyStateCard: View {
    let systemImage: String
    let title: String
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .padding(.horizontal, 18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
    }
}

// MARK: - Avatar & app icon

struct InitialsAvatar: View {
    let name: String
    var size: CGFloat = 36

    private var initials: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "?" }
        if trimmed.hasPrefix("+") || trimmed.first?.isNumber == true {
            return String(trimmed.filter { $0.isNumber }.suffix(2))
        }
        let parts = trimmed.split(separator: " ").filter { !$0.isEmpty }
        if parts.count >= 2 {
            return "\(parts[0].prefix(1))\(parts[1].prefix(1))".uppercased()
        }
        return String(trimmed.prefix(2)).uppercased()
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color.gray.opacity(0.55), Color.gray.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(initials)
                .font(.system(size: size * 0.36, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

struct AppIconBadge: View {
    let appName: String
    var size: CGFloat = 34

    private var letter: String {
        String(appName.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }

    private var colors: [Color] {
        let palette: [[Color]] = [
            [Color.blue, Color.cyan], [Color.purple, Color.pink], [Color.green, Color.teal],
            [Color.orange, Color.yellow], [Color.indigo, Color.blue], [Color.pink, Color.red]
        ]
        let sum = appName.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % 997 }
        return palette[sum % palette.count]
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(letter.isEmpty ? "•" : letter)
                .font(.system(size: size * 0.44, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Formatting helpers

enum Format {
    static func bytes(_ raw: String) -> String {
        guard let n = Int64(raw) else { return raw }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: n)
    }

    static func bytes(_ n: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: n)
    }

    static func threadTime(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let cal = Calendar.current
        let fmt = DateFormatter()
        if cal.isDateInToday(date) {
            fmt.dateFormat = "h:mm a"
        } else if cal.isDateInYesterday(date) {
            return "Yesterday"
        } else if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: Date())).day, days < 7 {
            fmt.dateFormat = "EEE"
        } else {
            fmt.dateFormat = "M/d/yy"
        }
        return fmt.string(from: date)
    }

    static func fullTime(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        return fmt.string(from: date)
    }

    static func relative(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .short
        return fmt.localizedString(for: date, relativeTo: Date())
    }

    static func duration(_ ms: Int) -> String {
        let s = max(0, ms / 1000)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
