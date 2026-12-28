import SwiftUI

/** iOS 深色影院风主题（iPad 适配定稿 v1.0：Apple TV 式纯黑 + 白色主操作，见《iPad 适配设计规格》§6） */
enum Theme {
    /// 纯黑影院底（定稿 §6.1）
    static let bg = Color(red: 0, green: 0, blue: 0)

    /// iDroid 等模拟 iOS 环境不含 Apple SF Symbols 字体，统一用中文/ASCII 字符画图标，确保任何环境可见
    static func sym(_ name: String) -> String {
        switch name {
        case "chevron.left": return "<"
        case "chevron.right": return ">"
        case "ellipsis": return "..."
        case "square.and.arrow.up": return "分享"
        case "number": return "#"
        case "trash": return "删除"
        case "play.circle": return ">"
        case "play.fill": return "播"
        case "pause.fill": return "停"
        case "backward.fill": return "-10"
        case "forward.fill": return "+10"
        case "captions.bubble", "captions.bubble.fill": return "弹"
        case "house": return "房"
        case "clock.arrow.circlepath", "calendar": return "源"
        case "link": return "链"
        case "bubble.left.and.bubble.right": return "聊"
        case "person.crop.circle": return "我"
        case "checkmark": return "√"
        case "folder": return "目"
        case "arrow.clockwise": return "刷"
        default: return "●"
        }
    }
    static let surface = Color(red: 0.078, green: 0.078, blue: 0.094)      // #141418
    static let surface2 = Color(red: 0.114, green: 0.114, blue: 0.133)     // #1D1D22
    /// 三级表面：描边 / 分隔线（定稿 §6.1 新增）
    static let surface3 = Color(red: 0.149, green: 0.149, blue: 0.180)     // #26262E
    /// 主操作统一白色（Apple TV 式：白主按钮 / 白进度滑块 / 自己的气泡）
    static let primary = Color.white
    static let onPrimary = Color(red: 0.04, green: 0.04, blue: 0.04)       // 白底上的深色文字
    static let text1 = Color.white
    static let text2 = Color(red: 0.62, green: 0.62, blue: 0.675)          // #9E9EAC
    static let text3 = Color(red: 0.369, green: 0.369, blue: 0.424)        // #5E5E6C
    /// 强调/选中态统一白色；状态色（在线/放映中/同步正常）用 success
    static let accent = Color.white
    /// 状态色（定稿 §6.1）
    static let success = Color(red: 0.188, green: 0.82, blue: 0.345)       // #30D158
    static let warning = Color(red: 1.0, green: 0.706, blue: 0.329)        // #FFB454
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
                if chevron { Text(Theme.sym("chevron.right")).font(.system(size: 12)).foregroundColor(Theme.text3) }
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
