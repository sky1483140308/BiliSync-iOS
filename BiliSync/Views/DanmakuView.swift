import SwiftUI
import UIKit

/** 弹幕滚动视图（对应 Android DanmakuView）：覆盖区域 20%/50%/全屏、不遮挡底部字幕、字体缩放 */
final class DanmakuCanvas: UIView {
    struct DItem {
        var timeMs: Int64
        var mode: Int
        var color: Int
        var fontSize: Int
        var text: String
    }
    struct Active {
        var item: DItem
        var x: CGFloat
        var y: CGFloat
        var speed: CGFloat
        var width: CGFloat
        var fixedUntil: TimeInterval
    }

    var items: [DItem] = []
    var coverage: CGFloat = 1.0
    var bottomReserve: Bool = true
    var fontScale: CGFloat = 1.0
    // 弹幕外观（SyncWe 式）：不透明度 / 滚动时长（秒）/ 描边粗细（0=无）/ 按类型隐藏
    var opacity: CGFloat = 1.0
    var scrollDuration: CGFloat = 7.0
    var stroke: CGFloat = 1.0
    var hideScroll: Bool = false
    var hideTop: Bool = false
    var hideBottom: Bool = false
    var positionMs: Int64 = 0
    var playing: Bool = false

    private var active: [Active] = []
    private var cursor = 0
    /// 上次 tick 的播放位置：位置跳变（拖动/纠偏 seek）时重定位游标并清空残影
    private var lastPosMs: Int64 = -1
    private var displayLink: CADisplayLink?
    private var laneY: [CGFloat] = []
    private let font = UIFont.systemFont(ofSize: 17, weight: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        displayLink = CADisplayLink(target: self, selector: #selector(tick))
        displayLink?.add(to: .main, forMode: .common)
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    deinit { displayLink?.invalidate() }

    func clear() {
        items = []
        active = []
        cursor = 0
        positionMs = 0
        lastPosMs = -1
    }

    func setItems(_ list: [DItem]) {
        items = list.sorted { $0.timeMs < $1.timeMs }
        active = []
        // 直接定位到当前播放位置：自动匹配弹幕常在起播几秒后才返回，若 cursor 归 0，
        // 下一帧会把「从 0 到当前位置」的全部弹幕一次性发射（满屏爆弹 + 车道瞬间占满）
        cursor = lowerBound(positionMs)
        lastPosMs = positionMs
    }

    /// 按类型隐藏：4=底部固定 5=顶部固定 其余=滚动（含 6 逆向）
    private func isHidden(_ mode: Int) -> Bool {
        if mode == 4 { return hideBottom }
        if mode == 5 { return hideTop }
        return hideScroll
    }

    /// 第一个 timeMs >= ms 的下标（seek 重定位用）
    private func lowerBound(_ ms: Int64) -> Int {
        var lo = 0, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if items[mid].timeMs < ms { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func rebuildLanes() {
        let topInset: CGFloat = 8
        let bottomInset: CGFloat = bottomReserve ? bounds.height * 0.18 : 0
        let usable = (bounds.height - topInset - bottomInset) * coverage
        let laneH: CGFloat = max(26, 22 * fontScale)
        let count = max(1, Int(usable / laneH))
        laneY = (0..<count).map { topInset + CGFloat($0) * laneH }
    }

    @objc private func tick() {
        guard playing && !items.isEmpty else { return }
        if laneY.isEmpty || abs(laneY.count - Int((bounds.height * coverage) / max(26, 22 * fontScale))) > 2 {
            rebuildLanes()
        }
        let now = Date().timeIntervalSince1970
        // 位置跳变（拖动 / 纠偏 seek / 回顾）：游标重定位到新位置并清空屏幕残影，
        // 否则游标停在旧位置：向后拖会长期不出弹幕、向前拖会把整段弹幕一次性喷出来（爆屏重叠）
        if lastPosMs >= 0 && (positionMs < lastPosMs - 300 || positionMs - lastPosMs > 2000) {
            active = []
            cursor = lowerBound(positionMs)
        }
        lastPosMs = positionMs
        // 发射到点的弹幕
        while cursor < items.count && items[cursor].timeMs <= positionMs + 120 {
            let item = items[cursor]
            if isHidden(item.mode) { cursor += 1; continue }
            let size = (item.text as NSString).size(withAttributes: [.font: font])
            let w = size.width * fontScale + 12
            let speed: CGFloat = (bounds.width + w) / max(3.0, scrollDuration)
            if item.mode == 4 || item.mode == 5 {
                // 顶部/底部固定弹幕：独占槽位错层（3 槽），槽满留到下一帧再试——不叠也不丢
                let baseY: CGFloat = item.mode == 4 ? bounds.height - bottomInsetOffset() - 32 : 12
                let dir: CGFloat = item.mode == 4 ? -1 : 1
                var placed = false
                for k in 0..<3 {
                    let y = baseY + dir * CGFloat(k) * 26
                    if !active.contains(where: { $0.speed == 0 && abs($0.y - y) < 20 }) {
                        active.append(Active(item: item, x: (bounds.width - w) / 2, y: y, speed: 0, width: w, fixedUntil: now + 4))
                        placed = true
                        break
                    }
                }
                if !placed { break }
                cursor += 1
                continue
            }
            // 滚动弹幕：按车道占用挑空闲车道（上一辆尾部完全进入屏幕 24pt 以上才放行）；
            // 原实现随机选道+跳过来不及检查，是会互相叠的根源
            var chosen = -1
            for l in 0..<laneY.count {
                let tail = active.filter { $0.speed > 0 && abs($0.y - laneY[l]) < 20 }
                    .map { $0.x + $0.width }.max() ?? -9999
                if tail <= bounds.width - 24 { chosen = l; break }
            }
            if chosen < 0 { break }
            active.append(Active(item: item, x: bounds.width, y: laneY[chosen], speed: speed, width: w, fixedUntil: 0))
            cursor += 1
        }
        let dt = CGFloat(displayLink?.duration ?? 1.0 / 60)
        var next: [Active] = []
        for var a in active {
            if a.speed > 0 {
                a.x -= a.speed * dt
                if a.x + a.width >= -10 { next.append(a) }
            } else if now <= a.fixedUntil {
                next.append(a)
            }
        }
        active = next
        setNeedsDisplay()
    }

    private func bottomInsetOffset() -> CGFloat { bottomReserve ? bounds.height * 0.18 : 0 }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        for a in active {
            let color = UIColor(red: CGFloat((a.item.color >> 16) & 0xFF) / 255,
                                green: CGFloat((a.item.color >> 8) & 0xFF) / 255,
                                blue: CGFloat(a.item.color & 0xFF) / 255, alpha: 0.95 * opacity)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font.withSize(font.withSize(17).pointSize * fontScale),
                .foregroundColor: color
            ]
            if stroke > 0.01 {
                attrs[.strokeColor] = UIColor.black.withAlphaComponent(0.6 * opacity)
                attrs[.strokeWidth] = -2.0 * stroke
            }
            (a.item.text as NSString).draw(at: CGPoint(x: a.x, y: a.y), withAttributes: attrs)
        }
    }
}

/// 弹幕设置面板（对齐 Android PlayerActivity.showDanmakuPanel）
/// - 覆盖区域：20% / 50% / 全屏（chips）
/// - 底部字幕避让开关
/// - 字体大小：小 / 标准 / 大 / 特大（chips）+ 细调滑杆（约 10~30sp）
/// 修改立即写入 AppState（实时驱动 DanmakuCanvas 重排）并持久化到 LocalStore
struct DanmakuSettingsPanel: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) private var dismiss

    private let coverageOpts: [(Float, String)] = [(0.2, "20%"), (0.5, "50%"), (1.0, "全屏")]
    private let fontOpts: [(Float, String)] = [(0.8, "小"), (1.0, "标准"), (1.3, "大"), (1.55, "特大")]
    private let strokeOpts: [(Float, String)] = [(0, "无"), (0.6, "细"), (1.0, "标准"), (1.5, "粗")]

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Text("弹幕设置").font(.system(size: 17, weight: .semibold)).foregroundColor(Theme.text1)
                    Spacer()
                    Button { dismiss() } label: {
                        Text("关闭").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.accent)
                    }
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
                Divider().background(Theme.surface2)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // 显示弹幕 / 关闭弹幕（与安卓一致，关闭时清空已装载弹幕）
                        VStack(alignment: .leading, spacing: 10) {
                            Text("显示弹幕").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                            HStack(spacing: 10) {
                                chip("显示弹幕", selected: state.danmakuOn) {
                                    state.danmakuOn = true
                                }
                                chip("关闭弹幕", selected: !state.danmakuOn) {
                                    state.danmakuOn = false
                                    DanmakuStore.shared.items = []
                                }
                            }
                        }
                        // 覆盖区域
                        VStack(alignment: .leading, spacing: 10) {
                            Text("覆盖区域").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                            HStack(spacing: 10) {
                                ForEach(coverageOpts.indices, id: \.self) { i in
                                    chip(coverageOpts[i].1, selected: isCoverageSelected(coverageOpts[i].0)) {
                                        setCoverage(coverageOpts[i].0)
                                    }
                                }
                            }
                        }
                        // 底部字幕避让
                        HStack {
                            Text("不遮挡底部字幕").font(.system(size: 15)).foregroundColor(Theme.text1)
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { state.danmakuBottomReserve },
                                set: { v in
                                    state.danmakuBottomReserve = v
                                    LocalStore.shared.setDanmakuBottomReserve(v)
                                }
                            )).labelsHidden()
                        }
                        // 字体大小
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("字体大小").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                                Spacer()
                                Text("≈\(Int(round(17 * state.danmakuFontScale)))sp")
                                    .font(.system(size: 12)).foregroundColor(Theme.text2)
                            }
                            HStack(spacing: 10) {
                                ForEach(fontOpts.indices, id: \.self) { i in
                                    chip(fontOpts[i].1, selected: isFontSelected(fontOpts[i].0)) {
                                        setFont(fontOpts[i].0)
                                    }
                                }
                            }
                            Slider(value: Binding(
                                get: { Double(state.danmakuFontScale) },
                                set: { v in setFont(Float((v * 20).rounded() / 20)) }
                            ), in: 0.6...1.8, step: 0.05)
                            .accentColor(Theme.accent)
                            HStack {
                                Text("小").font(.system(size: 11)).foregroundColor(Theme.text2)
                                Spacer()
                                Text("大").font(.system(size: 11)).foregroundColor(Theme.text2)
                            }
                        }
                        // 不透明度
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("不透明度").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                                Spacer()
                                Text("\(Int((state.danmakuOpacity * 100).rounded()))%").font(.system(size: 12)).foregroundColor(Theme.text2)
                            }
                            Slider(value: Binding(
                                get: { Double(state.danmakuOpacity) },
                                set: { v in setOpacity(Float((v * 20).rounded() / 20)) }
                            ), in: 0.3...1.0, step: 0.05)
                            .accentColor(Theme.accent)
                        }
                        // 滚动速度（滚动时长）
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("滚动速度").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                                Spacer()
                                Text(String(format: "%.1f 秒", state.danmakuScrollDuration)).font(.system(size: 12)).foregroundColor(Theme.text2)
                            }
                            Slider(value: Binding(
                                get: { Double(state.danmakuScrollDuration) },
                                set: { v in setScrollDuration(Float((v * 2).rounded() / 2)) }
                            ), in: 4...12, step: 0.5)
                            .accentColor(Theme.accent)
                            HStack {
                                Text("快").font(.system(size: 11)).foregroundColor(Theme.text2)
                                Spacer()
                                Text("慢").font(.system(size: 11)).foregroundColor(Theme.text2)
                            }
                        }
                        // 描边
                        VStack(alignment: .leading, spacing: 10) {
                            Text("描边").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                            HStack(spacing: 10) {
                                ForEach(strokeOpts.indices, id: \.self) { i in
                                    chip(strokeOpts[i].1, selected: abs(state.danmakuStroke - strokeOpts[i].0) < 0.05) {
                                        setStroke(strokeOpts[i].0)
                                    }
                                }
                            }
                        }
                        // 隐藏某类弹幕
                        VStack(alignment: .leading, spacing: 0) {
                            Text("隐藏弹幕").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2).padding(.bottom, 2)
                            hideToggle("滚动弹幕", on: Binding(
                                get: { state.danmakuHideScroll },
                                set: { v in state.danmakuHideScroll = v; LocalStore.shared.setDanmakuHideScroll(v) }))
                            hideToggle("顶部弹幕", on: Binding(
                                get: { state.danmakuHideTop },
                                set: { v in state.danmakuHideTop = v; LocalStore.shared.setDanmakuHideTop(v) }))
                            hideToggle("底部弹幕", on: Binding(
                                get: { state.danmakuHideBottom },
                                set: { v in state.danmakuHideBottom = v; LocalStore.shared.setDanmakuHideBottom(v) }))
                        }
                        Text("覆盖区域 20% 只占画面顶部一条；全屏会铺满整个播放器。字体大小按 17sp 为「标准」基准。滚动时长越大弹幕飘得越慢、同屏越多。")
                            .font(.system(size: 12)).foregroundColor(Theme.text2)
                    }
                    .padding(.horizontal, 18).padding(.vertical, 16)
                }
                Divider().background(Theme.surface2)
                Button { dismiss() } label: {
                    Text("完成").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.onPrimary)
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Theme.accent).cornerRadius(12)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                }
            }
        }
    }

    private func isCoverageSelected(_ v: Float) -> Bool {
        abs(state.danmakuCoverage - v) < 0.06
    }
    private func isFontSelected(_ v: Float) -> Bool {
        abs(state.danmakuFontScale - v) < 0.04
    }
    private func setCoverage(_ v: Float) {
        state.danmakuCoverage = v
        state.danmakuOn = true
        LocalStore.shared.setDanmakuCoverage(v)
    }
    private func setFont(_ v: Float) {
        state.danmakuFontScale = v
        state.danmakuOn = true
        LocalStore.shared.setDanmakuFontScale(v)
    }
    private func setOpacity(_ v: Float) {
        state.danmakuOpacity = v
        state.danmakuOn = true
        LocalStore.shared.setDanmakuOpacity(v)
    }
    private func setScrollDuration(_ v: Float) {
        state.danmakuScrollDuration = v
        state.danmakuOn = true
        LocalStore.shared.setDanmakuScrollDuration(v)
    }
    private func setStroke(_ v: Float) {
        state.danmakuStroke = v
        state.danmakuOn = true
        LocalStore.shared.setDanmakuStroke(v)
    }
    private func hideToggle(_ title: String, on: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 15)).foregroundColor(Theme.text1)
            Spacer()
            Toggle("", isOn: on).labelsHidden()
        }
        .frame(minHeight: 44)
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(selected ? Theme.onPrimary : Theme.text1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(selected ? Theme.accent : Theme.surface2)
                .cornerRadius(10)
        }
    }
}

struct DanmakuView: UIViewRepresentable {
    let items: [DanmakuCanvas.DItem]
    let coverage: CGFloat
    let bottomReserve: Bool
    let fontScale: CGFloat
    let opacity: CGFloat
    let scrollDuration: CGFloat
    let stroke: CGFloat
    let hideScroll: Bool
    let hideTop: Bool
    let hideBottom: Bool
    let positionMs: Int64
    let playing: Bool

    func makeUIView(context: Context) -> DanmakuCanvas {
        let v = DanmakuCanvas()
        v.setItems(items)
        return v
    }
    func updateUIView(_ v: DanmakuCanvas, context: Context) {
        v.coverage = coverage
        v.bottomReserve = bottomReserve
        v.fontScale = fontScale
        v.opacity = opacity
        v.scrollDuration = scrollDuration
        v.stroke = stroke
        v.hideScroll = hideScroll
        v.hideTop = hideTop
        v.hideBottom = hideBottom
        v.positionMs = positionMs
        v.playing = playing
        if v.items.count != items.count { v.setItems(items) }
    }
}
