import SwiftUI
import UIKit

/**
 * iPad 版式断点
 * - 必须同时是真 iPad 设备（userInterfaceIdiom == .pad）且窗口宽度 ≥768pt 才走 iPad 版式
 *   （HomePadView / PlayerView.padLandscapeLayout）。
 * - 之前只按宽度判断，横屏 iPhone 宽度同样 ≥768pt，会被误判成 iPad 而进入
 *   padLandscapeLayout → 右侧常驻一条白色「聊天」栏，突兀遮挡画面。
 * - 现在 iPhone 无论横竖屏都只走 iPhone 版式：横屏默认纯视频沉浸，
 *   聊天入口嵌入顶栏评论按钮（点击才浮出浮层），不再常驻侧栏。
 * - 真 iPad 分屏 / Slide Over 窄窗口（<768pt）自动退回 compact，全屏横竖切换自然生效。
 */
enum LayoutMetrics {
    static let regularThreshold: CGFloat = 768

    static var isPadDevice: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    static func isRegular(_ width: CGFloat) -> Bool {
        isPadDevice && width >= regularThreshold
    }
}

extension View {
    /// iPad regular 分支视图选择器：compact 用现有 iPhone 视图，regular 用 iPad 视图
    @ViewBuilder
    func adaptiveHome<Compact: View, Regular: View>(
        _ width: CGFloat,
        compact: () -> Compact,
        regular: () -> Regular
    ) -> some View {
        if LayoutMetrics.isRegular(width) {
            regular()
        } else {
            compact()
        }
    }
}
