import SwiftUI

/**
 * 弹幕浮层（单浮层栈，对齐 Android IosFloatPanel 四页）：
 *   入口 → 显示设置 / 搜索弹幕 → 剧集选集
 * 同一时刻仅存在一个浮层，点进子页在本浮层内替换内容，绝不叠加。
 *
 * 位置按 size class / 横竖屏决策（Apple HIG：按可用空间而非设备类型）：
 *   - iPhone 竖屏：底部 sheet（包高、上限 62%、内部滚动、30dp 圆角）
 *   - iPhone 横屏 / iPad regular：右侧悬浮面板（贴右、满高上限、16dp 圆角）
 *
 * 排版遵循 Apple HIG + 项目 Clean UI 强制字阶：
 *   标题 20 Bold / 行主标题 16 / 副标题·值 14 / 分组·脚注 12；8pt 网格；行高 52；
 *   固定图标列 24pt（无图标行也留占位保证左基线齐平）；点击目标 ≥44pt。
 */
struct DanmakuPanel: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var danmaku = DanmakuStore.shared
    @ObservedObject var sync = SyncController.shared
    let size: CGSize
    let safeTop: CGFloat
    /// iPad 分栏态视频区矩形（屏幕坐标）；非空时面板锚定到视频区右缘，不覆盖右侧历史列
    var anchor: CGRect? = nil
    let onClose: () -> Void

    /// 单浮层栈内的当前页；进入子页只替换内容
    private enum Page { case entry, display, search, episodes }
    @State private var page: Page = .entry
    @State private var sources = DanmakuMatch.enabledSources()
    @State private var selectedSource: DanmakuMatch.Source? = nil
    @State private var keyword = ""
    @State private var hits: [DanmakuMatch.SearchHit] = []
    @State private var hit: DanmakuMatch.SearchHit? = nil
    @State private var episodes: [DanmakuMatch.EpisodeHit] = []
    @State private var busy = false
    @State private var hint = ""

    // 显示设置缓存（对齐安卓 Ios.Type 字阶）
    private let coverageOpts: [(Float, String)] = [(0.2, "20%"), (0.5, "50%"), (1.0, "全屏")]
    private let fontOpts: [(Float, String)] = [(0.8, "小"), (1.0, "标准"), (1.3, "大"), (1.55, "特大")]

    /// 横屏或 iPad regular 用右侧悬浮面板，否则底部 sheet
    private var sideMode: Bool { size.width > size.height || LayoutMetrics.isRegular(size.width) }

    var body: some View {
        // 锚定框：iPad 分栏态用视频区矩形，其余用整屏
        let box = anchor ?? CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let anchored = anchor != nil
        let panelW = sideMode
            ? min(max(box.width * 0.44, 280), anchored ? box.width - 16 : 420)
            : size.width - 20
        let panelH = sideMode
            ? min(box.height - (anchored ? 16 : safeTop + 20), 620)
            : min(size.height * 0.62, 560)
        ZStack {
            // 整屏透明可点关闭（点视频区外/历史列也能关）
            Color.black.opacity(0.001).ignoresSafeArea()
                .onTapGesture { onClose() }
            // 压暗只覆盖锚定区（分栏态不压暗右侧历史列）
            Color.black.opacity(0.42)
                .frame(width: box.width, height: box.height)
                .position(x: box.midX, y: box.midY)
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                header
                Divider().background(Theme.surface3)
                content
            }
            .frame(width: panelW, height: panelH)
            .background(Theme.surface)
            .cornerRadius(sideMode ? 16 : 30)
            // 右侧悬浮贴锚定区右缘内缩 8pt；竖屏底部 sheet 居中贴底
            .position(x: sideMode ? box.maxX - panelW / 2 - 8 : size.width / 2,
                      y: sideMode ? box.minY + panelH / 2 + 8 : size.height - panelH / 2 - 10)
        }
        .transition(.opacity)
        .onAppear { sources = DanmakuMatch.enabledSources() }
    }

    // MARK: - 顶部：标题 + 返回/关闭（44pt 点击区）

    private var header: some View {
        HStack(spacing: 8) {
            // 返回槽位固定 44pt：入口页留空占位，保证各页标题左基线齐平不跳动
            if page != .entry {
                Button { goBack() } label: {
                    Text("<").font(.system(size: 20, weight: .semibold)).foregroundColor(Theme.text1)
                        .frame(width: 44, height: 44)
                }
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
            Text(title).font(.system(size: 20, weight: .bold)).foregroundColor(Theme.text1)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button { onClose() } label: {
                Text("✕").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                    .frame(width: 30, height: 30)
                    .background(Theme.surface2).cornerRadius(15)
            }
            .frame(width: 44, height: 44)
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
    }

    private var title: String {
        switch page {
        case .entry: return "弹幕"
        case .display: return "显示设置"
        case .search: return "搜索弹幕"
        case .episodes: return "选择分集"
        }
    }

    private func goBack() {
        switch page {
        case .display, .search: page = .entry
        case .episodes: page = .search
        case .entry: break
        }
        hint = ""
    }

    // MARK: - 内容区（单浮层内切页）

    @ViewBuilder
    private var content: some View {
        switch page {
        case .entry: entryPage
        case .display: displayPage
        case .search: searchPage
        case .episodes: episodesPage
        }
    }

    // MARK: 入口页：1 卡 3 行 + 分隔线

    private var entryPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 0) {
                    // 启用弹幕标题放大左对齐（对齐安卓要求）
                    HStack {
                        Text("启用弹幕").font(.system(size: 20, weight: .bold)).foregroundColor(Theme.text1)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { state.danmakuOn },
                            set: { v in
                                state.danmakuOn = v
                                if !v { danmaku.clear() }
                            }
                        )).labelsHidden()
                    }
                    .padding(.horizontal, 16).frame(minHeight: 56)
                    if !danmaku.matchLabel.isEmpty {
                        Divider().background(Theme.surface3).padding(.leading, 16)
                        HStack {
                            Text("当前弹幕").font(.system(size: 14)).foregroundColor(Theme.text2)
                            Spacer()
                            Text(danmaku.matchLabel).font(.system(size: 14)).foregroundColor(Theme.text3)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 44)
                    }
                    if !danmaku.matchWarn.isEmpty {
                        Divider().background(Theme.surface3).padding(.leading, 16)
                        Text(danmaku.matchWarn)
                            .font(.system(size: 13)).foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider().background(Theme.surface3).padding(.leading, 16)
                    navRow("搜索弹幕", sub: danmaku.matchLabel.isEmpty ? "按片名搜索 / 自动匹配" : "换作品或换集") {
                        sources = DanmakuMatch.enabledSources()
                        if selectedSource == nil { selectedSource = sources.first }
                        page = .search
                        if keyword.isEmpty, let res = state.result {
                            keyword = DanmakuMatch.cleanKeyword(res.title)
                        }
                        if !keyword.isEmpty { runSearch() }
                    }
                    Divider().background(Theme.surface3).padding(.leading, 16)
                    navRow("显示设置", sub: "覆盖区域 / 字体 / 底部避让") { page = .display }
                }
                .background(Theme.surface2).cornerRadius(16)
                Text("弹幕源、屏蔽词与简繁转换在「我的」页设置；夸克片源会自动按文件名匹配，匹配不到时可在此手动搜索。")
                    .font(.system(size: 12)).foregroundColor(Theme.text3)
                    .padding(.horizontal, 16)
            }
            .padding(16)
        }
    }

    // MARK: 显示设置页

    private var displayPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 0) {
                    HStack {
                        Text("显示弹幕").font(.system(size: 16)).foregroundColor(Theme.text1)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { state.danmakuOn },
                            set: { v in
                                state.danmakuOn = v
                                if !v { danmaku.clear() }
                            }
                        )).labelsHidden()
                    }
                    .padding(.horizontal, 16).frame(minHeight: 52)
                    Divider().background(Theme.surface3).padding(.leading, 16)
                    HStack {
                        Text("不遮挡底部字幕").font(.system(size: 16)).foregroundColor(Theme.text1)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { state.danmakuBottomReserve },
                            set: { v in
                                state.danmakuBottomReserve = v
                                LocalStore.shared.setDanmakuBottomReserve(v)
                            }
                        )).labelsHidden()
                    }
                    .padding(.horizontal, 16).frame(minHeight: 52)
                }
                .background(Theme.surface2).cornerRadius(16)

                VStack(alignment: .leading, spacing: 10) {
                    Text("覆盖区域").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                    HStack(spacing: 8) {
                        ForEach(coverageOpts, id: \.0) { v, label in
                            chip(label, selected: abs(state.danmakuCoverage - v) < 0.06) {
                                state.danmakuCoverage = v
                                state.danmakuOn = true
                                LocalStore.shared.setDanmakuCoverage(v)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("字体大小").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                        Spacer()
                        Text("≈\(Int(round(17 * state.danmakuFontScale)))pt")
                            .font(.system(size: 12)).foregroundColor(Theme.text3)
                    }
                    HStack(spacing: 8) {
                        ForEach(fontOpts, id: \.0) { v, label in
                            chip(label, selected: abs(state.danmakuFontScale - v) < 0.04) {
                                state.danmakuFontScale = v
                                state.danmakuOn = true
                                LocalStore.shared.setDanmakuFontScale(v)
                            }
                        }
                    }
                    Slider(value: Binding(
                        get: { Double(state.danmakuFontScale) },
                        set: { v in
                            let f = Float((v * 20).rounded() / 20)
                            state.danmakuFontScale = f
                            state.danmakuOn = true
                            LocalStore.shared.setDanmakuFontScale(f)
                        }
                    ), in: 0.6...1.8, step: 0.05).accentColor(Theme.accent)
                }
                .padding(.horizontal, 16)
                Text("覆盖区域 20% 只占画面顶部一条；全屏会铺满整个播放器。字体以 17pt 为「标准」基准。")
                    .font(.system(size: 12)).foregroundColor(Theme.text3)
                    .padding(.horizontal, 16)
            }
            .padding(.vertical, 16)
        }
    }

    // MARK: 搜索弹幕页：源标签 + 搜索框 + 作品列表

    private var searchPage: some View {
        VStack(spacing: 0) {
            // 源标签 pills（横向滚动，单行）
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(sources, id: \.id) { src in
                        chip(src.name, selected: selectedSource?.id == src.id) {
                            selectedSource = src
                            clearResults()
                            if !keyword.isEmpty { runSearch() }
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
            Divider().background(Theme.surface3)
            // 搜索栏（44pt）
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("搜").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text3)
                        .frame(width: 20)
                    TextField("输入片名", text: $keyword)
                        .font(.system(size: 14)).foregroundColor(Theme.text1)
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                    if !keyword.isEmpty {
                        Button { keyword = ""; clearResults() } label: {
                            Text("✕").font(.system(size: 12)).foregroundColor(Theme.text3)
                        }.frame(width: 28, height: 28)
                    }
                }
                .padding(.horizontal, 10).frame(height: 44)
                .background(Theme.surface2).cornerRadius(12)
                Button("搜索") { runSearch() }
                    .font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(busy)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            if !hint.isEmpty {
                Text(hint).font(.system(size: 12)).foregroundColor(Theme.text3)
                    .padding(.horizontal, 16).padding(.bottom, 6)
            }
            Divider().background(Theme.surface3)
            ScrollView {
                VStack(spacing: 0) {
                    if busy {
                        ProgressView().padding(.vertical, 36)
                    } else if hits.isEmpty {
                        Text(keyword.isEmpty ? "输入片名后点搜索，选作品再选分集" : "没有找到匹配的作品，可换一个源或调整关键词")
                            .font(.system(size: 13)).foregroundColor(Theme.text3)
                            .frame(maxWidth: .infinity).padding(.vertical, 36)
                            .multilineTextAlignment(.center)
                    } else {
                        ForEach(hits, id: \.animeId) { h in
                            navRow(h.title, sub: h.subtitle) { loadEpisodes(h) }
                            Divider().background(Theme.surface3).padding(.leading, 16)
                        }
                    }
                }
            }
        }
    }

    // MARK: 剧集选集页

    private var episodesPage: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let h = hit {
                    Text(h.title).font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    Divider().background(Theme.surface3)
                }
                if busy {
                    ProgressView().padding(.vertical, 36)
                } else if episodes.isEmpty {
                    Text("该作品暂无可拉弹幕的分集")
                        .font(.system(size: 13)).foregroundColor(Theme.text3)
                        .frame(maxWidth: .infinity).padding(.vertical, 36)
                } else {
                    ForEach(episodes, id: \.episodeId) { ep in
                        let isCurrent = danmaku.matchLabel.hasSuffix("· \(ep.title)")
                        navRow(ep.title, sub: isCurrent ? "当前弹幕" : "点按装载弹幕") {
                            if let s = selectedSource, let h = hit {
                                sync.applyManualDanmaku(source: s, hit: h, ep: ep)
                                onClose()
                            }
                        }
                        Divider().background(Theme.surface3).padding(.leading, 16)
                    }
                }
            }
        }
    }

    // MARK: - 异步三段式

    private func clearResults() {
        hits = []
        episodes = []
        hit = nil
        hint = ""
    }

    private func runSearch() {
        guard let src = selectedSource else { return }
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { clearResults(); return }
        clearResults()
        busy = true
        hint = "正在从\(src.name)搜索…"
        DispatchQueue.global(qos: .utility).async {
            let found = DanmakuMatch.search(src, keyword: kw)
            DispatchQueue.main.async {
                busy = false
                hits = found
                hint = found.isEmpty ? "\(src.name)未找到「\(kw)」，可切换其它源" : "\(src.name) · 找到 \(found.count) 部作品"
            }
        }
    }

    private func loadEpisodes(_ h: DanmakuMatch.SearchHit) {
        guard let src = selectedSource else { return }
        hit = h
        episodes = []
        busy = true
        page = .episodes
        DispatchQueue.global(qos: .utility).async {
            let eps = DanmakuMatch.episodes(src, hit: h)
            DispatchQueue.main.async {
                busy = false
                episodes = eps
            }
        }
    }

    // MARK: - 组件（HIG 字阶 16/14/12 + 8pt 网格 + 44pt 点击区 + 固定图标列）

    private func navRow(_ text: String, sub: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                // 固定 24pt 图标列占位，保证同卡所有行标题左基线齐平
                Text("").frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(text).font(.system(size: 16)).foregroundColor(Theme.text1).lineLimit(1)
                    if let s = sub, !s.isEmpty {
                        Text(s).font(.system(size: 12)).foregroundColor(Theme.text3).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(">").font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text3)
                    .frame(width: 16)
            }
            .padding(.horizontal, 16).frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func chip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? Theme.onPrimary : Theme.text1)
                .frame(minHeight: 44)
                .padding(.horizontal, 16)
                .background(selected ? Theme.accent : Theme.surface2)
                .cornerRadius(22)
        }
        .buttonStyle(.plain)
    }
}
