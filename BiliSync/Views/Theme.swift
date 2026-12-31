import SwiftUI

/** iOS 深色影院风主题（iPad 适配定稿 v1.0：Apple TV 式纯黑 + 白色主操作，见《iPad 适配设计规格》§6） */
enum Theme {
    /// 纯黑影院底（定稿 §6.1）
    static var bg = Color(red: 0, green: 0, blue: 0)
    /// 当前是否深色主题（applyTheme 更新，HomeView 用于切换图标/主题色）
    static var isDark = true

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
    static var surface = Color(red: 0.090, green: 0.090, blue: 0.102)      // #17171A
    /// 三级表面：描边 / 分隔线（规范 §6.1）
    static var surface3 = Color(red: 0.165, green: 0.165, blue: 0.184)     // #2A2A2F
    /// 主操作统一白色（深色）/ 深墨（浅色）
    static var primary = Color.white
    static var onPrimary = Color(red: 0.04, green: 0.04, blue: 0.04)
    static var text1 = Color.white
    static var text2 = Color(red: 0.678, green: 0.678, blue: 0.729)        // #ADADB5
    static var text3 = Color(red: 0.541, green: 0.541, blue: 0.576)        // #8A8A93
    /// 强调/选中态：深色亮银蓝、浅色 #828282；状态色 success
    static var accent = Color(red: 0.714, green: 0.729, blue: 0.784)       // #B6BAC8
    static var surface2 = Color(red: 0.106, green: 0.106, blue: 0.118)     // #1B1B1E
    /// 他人消息气泡底色。不能直接用 surface：浅色主题下 surface=白、bg=#F4F4F7，
    /// 白气泡贴白底几乎看不出边界；深色才用 surface。
    static var bubbleOther: Color { isDark ? surface : surface3 }
    /// 状态色（规范 §6.1）
    static var success = Color(red: 0.188, green: 0.82, blue: 0.345)       // #30D158
    static var warning = Color(red: 1.0, green: 0.706, blue: 0.329)        // #FFB454

    /// 按手动偏好应用主题：0 跟随系统 / 1 深色 / 2 浅色
    static func applyTheme(mode: Int, systemDark: Bool) {
        isDark = mode == 1 || (mode == 0 && systemDark)
        if isDark { applyDark() } else { applyLight() }
    }

    /// 深色（影院定稿色板）
    static func applyDark() {
        bg = Color(red: 0.055, green: 0.055, blue: 0.063)
        surface = Color(red: 0.090, green: 0.090, blue: 0.102)
        surface2 = Color(red: 0.106, green: 0.106, blue: 0.118)
        surface3 = Color(red: 0.165, green: 0.165, blue: 0.184)
        primary = Color.white
        onPrimary = Color(red: 0.04, green: 0.04, blue: 0.04)
        text1 = Color.white
        text2 = Color(red: 0.678, green: 0.678, blue: 0.729)
        text3 = Color(red: 0.541, green: 0.541, blue: 0.576)
        accent = Color(red: 0.714, green: 0.729, blue: 0.784)
    }

    /// 浅色（iOS 原生观感 + Clean 中性色）
    static func applyLight() {
        bg = Color(red: 0.957, green: 0.957, blue: 0.969)   // #F4F4F7
        surface = Color.white
        surface2 = Color(red: 0.976, green: 0.976, blue: 0.984)  // #F9F9FB
        surface3 = Color(red: 0.918, green: 0.918, blue: 0.937)  // #EAEAEF
        primary = Color(red: 0.114, green: 0.114, blue: 0.122)   // #1D1D1F
        onPrimary = Color.white
        text1 = Color(red: 0.114, green: 0.114, blue: 0.122)
        text2 = Color(red: 0.369, green: 0.369, blue: 0.388)     // #5E5E64
        // 浅色次要文字 #6E6E73：于白底/分组底对比度 ≥4.6:1（原 #85858C 仅 3.7:1，不达 AA）
        text3 = Color(red: 110.0 / 255.0, green: 110.0 / 255.0, blue: 115.0 / 255.0)   // #6E6E73
        accent = Color(red: 0.510, green: 0.510, blue: 0.510)    // #828282
    }
}

/// 语义字阶（Apple HIG + Clean 约定：5 档，禁止散填裸字号，字重作为可选参数）
extension Theme {
    enum Typo {
        /// 浮层/页面大标题：20pt（强调时显式传 .bold / .semibold）
        static func title(_ weight: Font.Weight = .regular) -> Font { .system(size: 20, weight: weight) }
        /// 行主标题 / 正文：16pt
        static func body(_ weight: Font.Weight = .regular) -> Font { .system(size: 16, weight: weight) }
        /// 副标题 / 右侧值 / 按钮：14pt
        static func sub(_ weight: Font.Weight = .regular) -> Font { .system(size: 14, weight: weight) }
        /// 分组标题 / 脚注 / 辅助说明：12pt
        static func caption(_ weight: Font.Weight = .regular) -> Font { .system(size: 12, weight: weight) }
        /// 关键值（口令 / 房间码）：26pt Bold
        static func value(_ weight: Font.Weight = .bold) -> Font { .system(size: 26, weight: weight) }
        /// 等宽代码（反馈码等）
        static func mono(_ weight: Font.Weight = .medium) -> Font { .system(size: 12, weight: weight, design: .monospaced) }
    }
}

/// 流体动效参数（Apple Fluid Interfaces：默认临界弹簧，可打断，从当前值起播）
extension Theme {
    enum Motion {
        /// 控件显隐 / 面板切换：默认弹簧（bounce 0，response 0.35s）
        static let ui = Animation.spring(response: 0.35, dampingFraction: 1.0)
        /// 浮层 / 抽屉：略带动量（response 0.30s，damping 0.85）
        static let sheet = Animation.spring(response: 0.30, dampingFraction: 0.85)
    }
}

/// 按下即反馈（不等松手）：0.97 缩放 + 轻微压暗，替代 .plain 抹掉系统高亮的零反馈
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
}

struct PrimaryButton: View {
    let title: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Typo.body(.semibold))
                .foregroundColor(Theme.onPrimary)
                .frame(maxWidth: .infinity, minHeight: 52)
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
                .font(Theme.Typo.body(.semibold))
                .foregroundColor(Theme.text1)
                .frame(maxWidth: .infinity, minHeight: 52)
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
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(Theme.Typo.body(.medium)).foregroundColor(Theme.text1)
                    if let s = subtitle {
                        Text(s).font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                    }
                }
                Spacer()
                // 尾随箭头给固定槽位：ASCII ">" 的字宽/基线随字体变化，不锁槽位就会出现
                // 「同行箭头比上下行的箭头左右跳、垂直偏上」的对不齐问题
                if chevron {
                    Text(Theme.sym("chevron.right"))
                        .font(Theme.Typo.caption(.medium)).foregroundColor(Theme.text3)
                        .frame(width: 12, alignment: .trailing)
                }
            }
            // 8pt 网格：左右 16 / 垂直 8，行高 52（HIG 44pt 热区之上留足呼吸）
            .padding(.vertical, 8)
            .padding(.leading, 16)
            .padding(.trailing, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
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
                .font(Theme.Typo.caption(selected ? .semibold : .regular))
                // 容器染色选中态：选中标签保持可读墨色文字，用强调色容器底标记（定稿 §2.2）
                .foregroundColor(selected ? Theme.text1 : Theme.text3)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(selected ? Theme.accent.opacity(0.28) : Theme.surface)
                .cornerRadius(16)
                // 胶囊视觉不变，热区补到 44pt（原 ~32pt 低于 HIG 下限）
                .frame(minHeight: 44)
                .contentShape(Rectangle())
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
