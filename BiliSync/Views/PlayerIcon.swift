import SwiftUI
import Foundation

/**
 * 自绘矢量图标（24×24 坐标系，苹果播放器线条风格）
 * iDroid 等环境不含 SF Symbols 字体，用 Path 绘制保证任何环境可见，
 * 不依赖文字/emoji，避免中文字符替代图标的观感。
 */
enum PlayerIcon {
    case back, share, chat, more, play, pause, backward, forward
    case sync, fullscreen, portrait, switchSource, speed, quality, check, close
    // 对齐 Android PlayerActivity 按钮分布所需图标
    case prev, next, back10, fwd10, users, pip, gear, danmaku, comment
    case lock
}

struct IconView: View {
    let icon: PlayerIcon
    var size: CGFloat = 20
    var color: Color = .white
    var lineWidth: CGFloat = 2.0

    var body: some View {
        shape
            .frame(width: 24, height: 24)
            .scaleEffect(size / 24)
            .frame(width: size, height: size)
    }

    @ViewBuilder
    private var shape: some View {
        // 关键：同一图标的多段 Path 必须用 ZStack 叠加在同一个 24×24 坐标系里。
        // 直接用 switch 返回多个视图会被 SwiftUI 当成 TupleView 横向平铺，
        // 结果一个图标（上一P/下一P/评论/弹幕/齿轮/观众）被拆成两个“占位符”，看起来像重复按钮。
        ZStack {
        switch icon {
        case .back:
            Path { p in
                p.move(to: CGPoint(x: 15, y: 4)); p.addLine(to: CGPoint(x: 7, y: 12)); p.addLine(to: CGPoint(x: 15, y: 20))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .share:
            Path { p in
                p.move(to: CGPoint(x: 12, y: 15)); p.addLine(to: CGPoint(x: 12, y: 3))
                p.move(to: CGPoint(x: 7.5, y: 7.5)); p.addLine(to: CGPoint(x: 12, y: 3)); p.addLine(to: CGPoint(x: 16.5, y: 7.5))
                p.move(to: CGPoint(x: 6, y: 11)); p.addLine(to: CGPoint(x: 4, y: 11)); p.addLine(to: CGPoint(x: 4, y: 20)); p.addLine(to: CGPoint(x: 20, y: 20)); p.addLine(to: CGPoint(x: 20, y: 11)); p.addLine(to: CGPoint(x: 18, y: 11))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .chat:
            Path { p in
                p.addRoundedRect(in: CGRect(x: 3, y: 4, width: 18, height: 13), cornerSize: CGSize(width: 3, height: 3))
                p.move(to: CGPoint(x: 8, y: 17)); p.addLine(to: CGPoint(x: 6, y: 21)); p.addLine(to: CGPoint(x: 11, y: 17))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .more:
            ForEach([5.0, 12.0, 19.0], id: \.self) { x in
                Path { p in p.addEllipse(in: CGRect(x: x - 1.6, y: 10.4, width: 3.2, height: 3.2)) }
                    .fill(color)
            }
        case .play:
            Path { p in
                p.move(to: CGPoint(x: 7, y: 4)); p.addLine(to: CGPoint(x: 20, y: 12)); p.addLine(to: CGPoint(x: 7, y: 20)); p.closeSubpath()
            }.fill(color)
        case .pause:
            Path { p in
                p.addRoundedRect(in: CGRect(x: 6, y: 4, width: 4, height: 16), cornerSize: CGSize(width: 1, height: 1))
                p.addRoundedRect(in: CGRect(x: 14, y: 4, width: 4, height: 16), cornerSize: CGSize(width: 1, height: 1))
            }.fill(color)
        case .backward:
            Path { p in
                p.move(to: CGPoint(x: 12, y: 6)); p.addLine(to: CGPoint(x: 4, y: 12)); p.addLine(to: CGPoint(x: 12, y: 18)); p.closeSubpath()
                p.move(to: CGPoint(x: 21, y: 6)); p.addLine(to: CGPoint(x: 13, y: 12)); p.addLine(to: CGPoint(x: 21, y: 18)); p.closeSubpath()
            }.fill(color)
        case .forward:
            Path { p in
                p.move(to: CGPoint(x: 12, y: 6)); p.addLine(to: CGPoint(x: 20, y: 12)); p.addLine(to: CGPoint(x: 12, y: 18)); p.closeSubpath()
                p.move(to: CGPoint(x: 3, y: 6)); p.addLine(to: CGPoint(x: 11, y: 12)); p.addLine(to: CGPoint(x: 3, y: 18)); p.closeSubpath()
            }.fill(color)
        case .sync:
            Path { p in
                p.addArc(center: CGPoint(x: 12, y: 12), radius: 7.5, startAngle: .degrees(-140), endAngle: .degrees(120), clockwise: false)
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 16.5, y: 3.5)); p.addLine(to: CGPoint(x: 17.8, y: 7.5)); p.addLine(to: CGPoint(x: 13.5, y: 7.2))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .fullscreen:
            Path { p in
                p.move(to: CGPoint(x: 4, y: 9)); p.addLine(to: CGPoint(x: 4, y: 4)); p.addLine(to: CGPoint(x: 9, y: 4))
                p.move(to: CGPoint(x: 15, y: 4)); p.addLine(to: CGPoint(x: 20, y: 4)); p.addLine(to: CGPoint(x: 20, y: 9))
                p.move(to: CGPoint(x: 20, y: 15)); p.addLine(to: CGPoint(x: 20, y: 20)); p.addLine(to: CGPoint(x: 15, y: 20))
                p.move(to: CGPoint(x: 9, y: 20)); p.addLine(to: CGPoint(x: 4, y: 20)); p.addLine(to: CGPoint(x: 4, y: 15))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .portrait:
            Path { p in
                p.move(to: CGPoint(x: 9, y: 4)); p.addLine(to: CGPoint(x: 4, y: 4)); p.addLine(to: CGPoint(x: 4, y: 9))
                p.move(to: CGPoint(x: 20, y: 9)); p.addLine(to: CGPoint(x: 20, y: 4)); p.addLine(to: CGPoint(x: 15, y: 4))
                p.move(to: CGPoint(x: 15, y: 20)); p.addLine(to: CGPoint(x: 20, y: 20)); p.addLine(to: CGPoint(x: 20, y: 15))
                p.move(to: CGPoint(x: 4, y: 15)); p.addLine(to: CGPoint(x: 4, y: 20)); p.addLine(to: CGPoint(x: 9, y: 20))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .switchSource:
            Path { p in
                p.move(to: CGPoint(x: 5, y: 7)); p.addLine(to: CGPoint(x: 19, y: 7))
                p.move(to: CGPoint(x: 15.5, y: 3.5)); p.addLine(to: CGPoint(x: 19, y: 7)); p.addLine(to: CGPoint(x: 15.5, y: 10.5))
                p.move(to: CGPoint(x: 19, y: 17)); p.addLine(to: CGPoint(x: 5, y: 17))
                p.move(to: CGPoint(x: 8.5, y: 13.5)); p.addLine(to: CGPoint(x: 5, y: 17)); p.addLine(to: CGPoint(x: 8.5, y: 20.5))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .speed:
            Path { p in
                p.addArc(center: CGPoint(x: 12, y: 14), radius: 8, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 12, y: 14)); p.addLine(to: CGPoint(x: 16.5, y: 8.5))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Path { p in p.addEllipse(in: CGRect(x: 10.7, y: 12.7, width: 2.6, height: 2.6)) }.fill(color)
        case .quality:
            Path { p in
                p.addRoundedRect(in: CGRect(x: 3.5, y: 5, width: 17, height: 14), cornerSize: CGSize(width: 2.5, height: 2.5))
            }.stroke(color, lineWidth: lineWidth)
            Path { p in
                p.move(to: CGPoint(x: 7, y: 15)); p.addLine(to: CGPoint(x: 10, y: 10)); p.addLine(to: CGPoint(x: 13, y: 13)); p.addLine(to: CGPoint(x: 15, y: 11)); p.addLine(to: CGPoint(x: 17.5, y: 15))
            }.stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        case .check:
            Path { p in
                p.move(to: CGPoint(x: 5, y: 12)); p.addLine(to: CGPoint(x: 10, y: 17)); p.addLine(to: CGPoint(x: 19, y: 7))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
        case .close:
            Path { p in
                p.move(to: CGPoint(x: 6, y: 6)); p.addLine(to: CGPoint(x: 18, y: 18))
                p.move(to: CGPoint(x: 18, y: 6)); p.addLine(to: CGPoint(x: 6, y: 18))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        case .prev:
            // 上一P：左三角 + 竖线
            Path { p in
                p.move(to: CGPoint(x: 18, y: 5)); p.addLine(to: CGPoint(x: 8, y: 12)); p.addLine(to: CGPoint(x: 18, y: 19)); p.closeSubpath()
            }.fill(color)
            Path { p in p.move(to: CGPoint(x: 5.5, y: 5)); p.addLine(to: CGPoint(x: 5.5, y: 19)) }
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth + 0.5, lineCap: .round))
        case .next:
            // 下一P：右三角 + 竖线
            Path { p in
                p.move(to: CGPoint(x: 6, y: 5)); p.addLine(to: CGPoint(x: 16, y: 12)); p.addLine(to: CGPoint(x: 6, y: 19)); p.closeSubpath()
            }.fill(color)
            Path { p in p.move(to: CGPoint(x: 18.5, y: 5)); p.addLine(to: CGPoint(x: 18.5, y: 19)) }
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth + 0.5, lineCap: .round))
        case .back10, .fwd10:
            // 带 10 的快退/快进圆弧箭头（对齐安卓 back10 / fwd10）
            let isFwd: Bool = { if case .fwd10 = icon { return true }; return false }()
            ZStack {
                Path { p in
                    if isFwd {
                        p.addArc(center: CGPoint(x: 12, y: 12), radius: 8.5, startAngle: .degrees(-70), endAngle: .degrees(200), clockwise: false)
                    } else {
                        p.addArc(center: CGPoint(x: 12, y: 12), radius: 8.5, startAngle: .degrees(250), endAngle: .degrees(20), clockwise: false)
                    }
                }.stroke(color, style: StrokeStyle(lineWidth: lineWidth - 0.2, lineCap: .round))
                Path { p in
                    if isFwd {
                        p.move(to: CGPoint(x: 17.5, y: 3)); p.addLine(to: CGPoint(x: 20, y: 6.5)); p.addLine(to: CGPoint(x: 15.5, y: 7))
                    } else {
                        p.move(to: CGPoint(x: 6.5, y: 3)); p.addLine(to: CGPoint(x: 4, y: 6.5)); p.addLine(to: CGPoint(x: 8.5, y: 7))
                    }
                }.stroke(color, style: StrokeStyle(lineWidth: lineWidth - 0.2, lineCap: .round, lineJoin: .round))
                Text("10").font(.system(size: 8.5, weight: .bold)).foregroundColor(color)
                    .offset(y: 1)
            }
        case .users:
            // 观众：双人头像
            Path { p in p.addEllipse(in: CGRect(x: 8, y: 4, width: 7, height: 7)) }.stroke(color, style: StrokeStyle(lineWidth: 1.8))
            Path { p in
                p.addArc(center: CGPoint(x: 11.5, y: 20), radius: 6.5, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            }.stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            Path { p in p.addEllipse(in: CGRect(x: 15.5, y: 5.5, width: 5.5, height: 5.5)) }.stroke(color, style: StrokeStyle(lineWidth: 1.6))
            Path { p in
                p.addArc(center: CGPoint(x: 18.2, y: 19), radius: 4.8, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            }.stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        case .pip:
            // 小窗：外框 + 右下小画中画
            Path { p in p.addRoundedRect(in: CGRect(x: 3, y: 4.5, width: 18, height: 15), cornerSize: CGSize(width: 2.5, height: 2.5)) }
                .stroke(color, style: StrokeStyle(lineWidth: 1.8))
            Path { p in p.addRoundedRect(in: CGRect(x: 12.5, y: 12, width: 7, height: 5.5), cornerSize: CGSize(width: 1, height: 1)) }
                .fill(color)
        case .gear:
            // 更多设置：齿轮
            Path { p in p.addEllipse(in: CGRect(x: 9, y: 9, width: 6, height: 6)) }.stroke(color, style: StrokeStyle(lineWidth: 1.8))
            Path { p in
                for a in [0.0, 45.0, 90.0, 135.0, 180.0, 225.0, 270.0, 315.0] {
                    let r = a * Double.pi / 180
                    let x1 = CGFloat(12 + 5.5 * cos(r)), y1 = CGFloat(12 + 5.5 * sin(r))
                    let x2 = CGFloat(12 + 8.2 * cos(r)), y2 = CGFloat(12 + 8.2 * sin(r))
                    p.move(to: CGPoint(x: x1, y: y1)); p.addLine(to: CGPoint(x: x2, y: y2))
                }
            }.stroke(color, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
        case .danmaku:
            // 弹幕：对话框 + 两条文字线
            Path { p in
                p.addRoundedRect(in: CGRect(x: 3, y: 4.5, width: 18, height: 12), cornerSize: CGSize(width: 2.5, height: 2.5))
                p.move(to: CGPoint(x: 8, y: 16.5)); p.addLine(to: CGPoint(x: 6, y: 20)); p.addLine(to: CGPoint(x: 11, y: 16.5))
            }.stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 6.5, y: 9)); p.addLine(to: CGPoint(x: 13, y: 9))
                p.move(to: CGPoint(x: 6.5, y: 12.5)); p.addLine(to: CGPoint(x: 17, y: 12.5))
            }.stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
        case .lock:
            // 锁定屏幕：挂锁（锁体 + 锁梁 + 锁孔）
            Path { p in
                p.addRoundedRect(in: CGRect(x: 5.5, y: 11, width: 13, height: 9.5), cornerSize: CGSize(width: 2.2, height: 2.2))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 8.5, y: 11))
                p.addCurve(to: CGPoint(x: 15.5, y: 11),
                           control1: CGPoint(x: 8.5, y: 3.5), control2: CGPoint(x: 15.5, y: 3.5))
            }.stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            Path { p in p.addEllipse(in: CGRect(x: 10.8, y: 14.2, width: 2.4, height: 2.4)) }.fill(color)
        case .comment:
            // 发评论：气泡 + 铅笔
            Path { p in
                p.addRoundedRect(in: CGRect(x: 3, y: 4, width: 14, height: 11), cornerSize: CGSize(width: 2.5, height: 2.5))
                p.move(to: CGPoint(x: 7, y: 15)); p.addLine(to: CGPoint(x: 5.5, y: 19)); p.addLine(to: CGPoint(x: 10, y: 15))
            }.stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 14, y: 18)); p.addLine(to: CGPoint(x: 20, y: 12)); p.addLine(to: CGPoint(x: 21.5, y: 13.5)); p.addLine(to: CGPoint(x: 15.5, y: 19.5)); p.addLine(to: CGPoint(x: 13.5, y: 20))
            }.stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
        }
    }
}
