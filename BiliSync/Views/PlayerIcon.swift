import SwiftUI
import Foundation

/**
 * 播放器图标：Google Material Symbols Rounded（与 Android res/drawable/ms_*.xml 完全一致）
 * 路径见 PlayerSymbol.swift，由安卓矢量资源精确转换；iDroid 等环境不含 SF Symbols 字体，
 * 用 Path 填充保证任何环境可见，双端图标观感统一。
 */
enum PlayerIcon: String {
    case back, share, chat, more, play, pause, backward, forward
    case sync, fullscreen, portrait, switchSource, speed, quality, check, close
    // 对齐 Android PlayerActivity 按钮分布所需图标
    case prev, next, back10, fwd10, users, pip, gear, danmaku, comment
    case lock, unlock
}

struct IconView: View {
    let icon: PlayerIcon
    var size: CGFloat = 20
    var color: Color = .white
    var lineWidth: CGFloat = 2.0
    /// 无障碍语义名；纯装饰图标传 nil 时对 VoiceOver 隐藏，避免误读
    var label: String? = nil

    var body: some View {
        // PlayerSymbol 为 24×24 坐标系，按 size 等比缩放
        let glyph = (PlayerSymbol(rawValue: icon.rawValue) ?? .play).path
            .fill(color)
            .frame(width: 24, height: 24)
            .scaleEffect(size / 24)
            .frame(width: size, height: size)
        if let label {
            glyph.accessibilityLabel(Text(label))
        } else {
            glyph.accessibilityHidden(true)
        }
    }
}
