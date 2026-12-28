import SwiftUI
import UIKit

/**
 * iPad 外接键盘快捷键（定稿 §8.4）
 * - 空格 = 播放/暂停；← / → = ±10s；[ / ] = 上一P / 下一P
 * - 聊天输入框聚焦（键盘可见）时全部快捷键失效，避免打字误触
 * - 隐藏按钮实现：iOS 15 无全局快捷键 API，SwiftUI .keyboardShortcut 在任意层级生效
 */
struct PadKeyboardShortcuts: View {
    var keyboardVisible: Bool
    var onPause: () -> Void
    var onSeek: (Double) -> Void
    var onPage: (Int) -> Void

    var body: some View {
        Group {
            Button("", action: guardInput(onPause))
                .keyboardShortcut(.space, modifiers: [])
            Button("", action: guardInput { onSeek(-10) })
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("", action: guardInput { onSeek(10) })
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("", action: guardInput { onPage(-1) })
                .keyboardShortcut("[", modifiers: [])
            Button("", action: guardInput { onPage(1) })
                .keyboardShortcut("]", modifiers: [])
        }
        .opacity(0)
        .frame(width: 1, height: 1)
        .accessibilityHidden(true)
        .disabled(keyboardVisible)
    }

    private func guardInput(_ action: @escaping () -> Void) -> () -> Void {
        { if !keyboardVisible { action() } }
    }
}

/**
 * iPad 键盘快捷键提示条（外接键盘时显示在社交栏底部）
 */
struct PadShortcutHint: View {
    var body: some View {
        Text("⌨ 空格 播放暂停 · ←/→ ±10s · [ ] 上一P/下一P")
            .font(.system(size: 10))
            .foregroundColor(Theme.text3)
    }
}
