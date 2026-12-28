import SwiftUI

/**
 * iPad 版式断点（定稿 §2）
 * - compact（< 768pt）：完全沿用现有 iPhone 版式与代码路径
 * - regular（≥ 768pt）：iPad 版式（HomePadView / PlayerView.padLandscapeLayout）
 * - 不使用 UIDevice.userInterfaceIdiom 逐处判断：以窗口宽度为准，
 *   分屏 / Slide Over 窄窗口自动退回 compact，全屏横竖切换自然生效
 */
enum LayoutMetrics {
    static let regularThreshold: CGFloat = 768

    static func isRegular(_ width: CGFloat) -> Bool {
        width >= regularThreshold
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
