import SwiftUI

/** iOS 深色卡片风主题（对齐 Android AppUi / IosUi 配色） */
enum Theme {
    static let bg = Color(red: 0.09, green: 0.09, blue: 0.12)
    static let surface = Color(red: 0.14, green: 0.14, blue: 0.18)
    static let surface2 = Color(red: 0.19, green: 0.19, blue: 0.24)
    static let primary = Color(red: 0.36, green: 0.45, blue: 0.98)
    static let onPrimary = Color.white
    static let text1 = Color(red: 0.96, green: 0.96, blue: 0.98)
    static let text2 = Color(red: 0.72, green: 0.72, blue: 0.80)
    static let text3 = Color(red: 0.52, green: 0.52, blue: 0.60)
    static let accent = Color(red: 0.29, green: 0.56, blue: 1.0)
}

struct PrimaryButton: View {
    let title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.onPrimary)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Theme.primary)
                .cornerRadius(16)
        }
    }
}

struct SecondaryButton: View {
    let title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.text1)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(Theme.surface2)
                .cornerRadius(16)
        }
    }
}

struct SettingRow: View {
    let title: String
    let subtitle: String?
    var chevron: Bool = true
    var action: (() -> Void)? = nil
    var body: some View {
        Button(action: { action?() }) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1)
                    if let s = subtitle {
                        Text(s).font(.system(size: 11)).foregroundColor(Theme.text3)
                    }
                }
                Spacer()
                if chevron { Image(systemName: "chevron.right").font(.system(size: 12)).foregroundColor(Theme.text3) }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 4)
        }
        .disabled(action == nil)
    }
}

struct Chip: View {
    let text: String
    let selected: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? Theme.onPrimary : Theme.text1)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(selected ? Theme.primary : Theme.surface2)
                .cornerRadius(14)
        }
    }
}

func fmtSize(_ bytes: Int64) -> String {
    let d = Double(bytes)
    if d >= 1024 * 1024 * 1024 { return String(format: "%.1fGB", d / (1024 * 1024 * 1024)) }
    if d >= 1024 * 1024 { return String(format: "%.0fMB", d / (1024 * 1024)) }
    if d >= 1024 { return String(format: "%.0fKB", d / 1024) }
    return "\(bytes) B"
}

func fmtTime(_ sec: Double) -> String {
    if sec < 0 || !sec.isFinite { return "0:00" }
    let s = Int(sec)
    let h = s / 3600, m = (s % 3600) / 60, ss = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, ss) : String(format: "%d:%02d", m, ss)
}
