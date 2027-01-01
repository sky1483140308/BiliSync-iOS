import SwiftUI
import Foundation

/// 弹幕浮层恒为深色影院风（对齐项目定稿：深色半透明毛玻璃 + 白色文字）。
/// 不能用 Theme.text1/2/3：那是全局静态色板，跟随「系统浅色/跟随系统」时会变成深墨色，
/// 而 iPad 首页强制深色环境、面板 .regularMaterial 呈深色毛玻璃 → 深墨字叠深色底看不清。
/// 这里固定深色板，保证任何系统外观/主题下集数列表与搜索结果都清晰可读。
private enum Dm {
    static let text1 = Color.white
    static let text2 = Color(red: 0.72, green: 0.72, blue: 0.78)      // #B8B8C7
    static let text3 = Color(red: 0.62, green: 0.62, blue: 0.68)      // #9E9EAD（脚注/副文案于深色底 ≥4.8:1）
    static let surface2 = Color(red: 0.106, green: 0.106, blue: 0.118) // #1B1B1E
    static let surface3 = Color(red: 0.20, green: 0.20, blue: 0.23)   // #33333B 分隔线
    static let accent = Color(red: 0.78, green: 0.80, blue: 0.86)     // #C7CCDB
    static let onPrimary = Color(red: 0.04, green: 0.04, blue: 0.04)
}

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
    @State private var keyword = ""
    @State private var hits: [(DanmakuMatch.SearchHit, DanmakuMatch.Source)] = []
    @State private var filterSourceId: String? = nil // nil = 融合搜索全部
    @State private var hit: DanmakuMatch.SearchHit? = nil
    @State private var activeSource: DanmakuMatch.Source? = nil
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
                Divider().background(Dm.surface3)
                content
            }
            .frame(width: panelW, height: panelH)
            .background(.regularMaterial)
            .cornerRadius(sideMode ? 16 : 30)
            .environment(\.colorScheme, .dark)  // 恒深色毛玻璃，避免外层浅色外观把材质染亮
            // 右侧悬浮贴锚定区右缘内缩 8pt；竖屏底部 sheet 居中贴底
            .position(x: sideMode ? box.maxX - panelW / 2 - 8 : size.width / 2,
                      y: sideMode ? box.minY + panelH / 2 + 8 : size.height - panelH / 2 - 10)
        }
        .environment(\.colorScheme, .dark)
        .transition(.opacity)
        .onAppear { sources = DanmakuMatch.enabledSources(); DanmakuManifest.loadInitial() }
    }

    // MARK: - 顶部：标题 + 返回/关闭（44pt 点击区）

    private var header: some View {
        HStack(spacing: 8) {
            // 返回槽位固定 44pt：入口页留空占位，保证各页标题左基线齐平不跳动
            if page != .entry {
                Button { goBack() } label: {
                    Text("<").font(Theme.Typo.title(.semibold)).foregroundColor(Dm.text1)
                        .frame(width: 44, height: 44)
                }
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
            Text(title).font(Theme.Typo.title(.bold)).foregroundColor(Dm.text1)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button { onClose() } label: {
                Text("✕").font(Theme.Typo.sub(.semibold)).foregroundColor(Dm.text2)
                    .frame(width: 30, height: 30)
                    .background(Dm.surface2).cornerRadius(15)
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
                        Text("启用弹幕").font(Theme.Typo.title(.bold)).foregroundColor(Dm.text1)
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
                        Divider().background(Dm.surface3).padding(.leading, 16)
                        HStack {
                            Text("当前弹幕").font(Theme.Typo.sub()).foregroundColor(Dm.text2)
                            Spacer()
                            Text(danmaku.matchLabel).font(Theme.Typo.sub()).foregroundColor(Dm.text3)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 16).frame(minHeight: 44)
                    }
                    if !danmaku.matchWarn.isEmpty {
                        Divider().background(Dm.surface3).padding(.leading, 16)
                        Text(danmaku.matchWarn)
                            .font(Theme.Typo.caption()).foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider().background(Dm.surface3).padding(.leading, 16)
                    navRow("搜索弹幕", sub: danmaku.matchLabel.isEmpty ? "按片名搜索 / 自动匹配" : "换作品或换集") {
                        sources = DanmakuMatch.enabledSources()
                        filterSourceId = nil
                        page = .search
                        var quarkHint: BiliResult? = nil
                        if keyword.isEmpty, let res = state.result {
                            let cleaned = DanmakuMatch.cleanKeyword(res.title)
                            keyword = cleaned.isEmpty ? DanmakuMatch.cleanKeyword(res.pages.first?.part ?? "") : cleaned
                            if res.isQuark, !res.sourceFid.isEmpty { quarkHint = res }
                        }
                        if !keyword.isEmpty { runSearch() }
                        // Emby 命名里片名常在上层目录、文件名只有 S01E101：后台沿目录链取真片名回填并重搜
                        if let res = quarkHint {
                            let ck = res.httpCookie.isEmpty ? LocalStore.shared.quarkCookie : res.httpCookie
                            let fid = res.sourceFid
                            let initial = keyword
                            DispatchQueue.global(qos: .utility).async {
                                let ctx = DanmakuMatch.cleanKeyword(QuarkParser.showContext(ck, startFid: fid))
                                DispatchQueue.main.async {
                                    guard ctx.count >= 2, self.keyword == initial, ctx != initial else { return }
                                    self.keyword = ctx
                                    self.runSearch()
                                }
                            }
                        }
                    }
                    Divider().background(Dm.surface3).padding(.leading, 16)
                    navRow("显示设置", sub: "覆盖区域 / 字体 / 底部避让") { page = .display }
                }
                .background(Dm.surface2).cornerRadius(16)
                Text("弹幕源、屏蔽词与简繁转换在「我的」页设置；夸克片源会自动按文件名匹配，匹配不到时可在此手动搜索。")
                    .font(Theme.Typo.caption()).foregroundColor(Dm.text3)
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
                        Text("显示弹幕").font(Theme.Typo.body()).foregroundColor(Dm.text1)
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
                    Divider().background(Dm.surface3).padding(.leading, 16)
                    HStack {
                        Text("不遮挡底部字幕").font(Theme.Typo.body()).foregroundColor(Dm.text1)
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
                .background(Dm.surface2).cornerRadius(16)

                VStack(alignment: .leading, spacing: 10) {
                    Text("覆盖区域").font(Theme.Typo.sub(.semibold)).foregroundColor(Dm.text2)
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
                        Text("字体大小").font(Theme.Typo.sub(.semibold)).foregroundColor(Dm.text2)
                        Spacer()
                        Text("≈\(Int(round(17 * state.danmakuFontScale)))pt")
                            .font(Theme.Typo.caption()).foregroundColor(Dm.text3)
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
                    ), in: 0.6...1.8, step: 0.05).accentColor(Dm.accent)
                }
                .padding(.horizontal, 16)
                Text("覆盖区域 20% 只占画面顶部一条；全屏会铺满整个播放器。字体以 17pt 为「标准」基准。")
                    .font(Theme.Typo.caption()).foregroundColor(Dm.text3)
                    .padding(.horizontal, 16)
            }
            .padding(.vertical, 16)
        }
    }

    // MARK: 搜索弹幕页：源标签 + 搜索框 + 作品列表

    private var searchPage: some View {
        VStack(spacing: 0) {
            // 源筛选 pills：「全部（融合）」+ 各启用源，默认融合搜全部
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("全部", selected: filterSourceId == nil) {
                        filterSourceId = nil
                        clearResults()
                        if !keyword.isEmpty { runSearch() }
                    }
                    ForEach(sources, id: \.id) { src in
                        chip(src.name, selected: filterSourceId == src.id) {
                            filterSourceId = src.id
                            clearResults()
                            if !keyword.isEmpty { runSearch() }
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
            Divider().background(Dm.surface3)
            // 搜索栏（44pt）
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("搜").font(Theme.Typo.sub(.semibold)).foregroundColor(Dm.text3)
                        .frame(width: 20)
                    TextField("输入片名融合搜索", text: $keyword)
                        .font(Theme.Typo.sub()).foregroundColor(Dm.text1)
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                    if !keyword.isEmpty {
                        Button { keyword = ""; clearResults() } label: {
                            Text("✕").font(Theme.Typo.caption()).foregroundColor(Dm.text3)
                        }.frame(width: 28, height: 28)
                    }
                }
                .padding(.horizontal, 10).frame(height: 44)
                .background(Dm.surface2).cornerRadius(12)
                Button("搜索") { runSearch() }
                    .font(Theme.Typo.sub(.semibold)).foregroundColor(Dm.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(busy)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            if !hint.isEmpty {
                Text(hint).font(Theme.Typo.caption()).foregroundColor(Dm.text3)
                    .padding(.horizontal, 16).padding(.bottom, 6)
            }
            Divider().background(Dm.surface3)
            ScrollView {
                VStack(spacing: 0) {
                    if busy {
                        ProgressView().padding(.vertical, 36)
                    } else if hits.isEmpty {
                        Text(keyword.isEmpty ? "输入片名后点搜索，选作品再选分集" : "没有找到匹配的作品，可换一个源或调整关键词")
                            .font(Theme.Typo.caption()).foregroundColor(Dm.text3)
                            .frame(maxWidth: .infinity).padding(.vertical, 36)
                            .multilineTextAlignment(.center)
                    } else {
                        ForEach(Array(hits.enumerated()), id: \.offset) { _, pair in
                            let h = pair.0
                            let tag = sourceTag(h)
                            let sub = h.subtitle.isEmpty || h.subtitle.contains(tag) ? tag : "\(tag) · \(h.subtitle)"
                            navRow(h.title, sub: sub) { loadEpisodes(h, source: pair.1) }
                            Divider().background(Dm.surface3).padding(.leading, 16)
                        }
                    }
                }
            }
        }
    }

    private func sourceTag(_ h: DanmakuMatch.SearchHit) -> String {
        switch h.sourceId {
        case "misaka", "dandanplay": return "御坂弹幕服务"
        case "bili": return "BiliBili"
        default: return h.sourceName
        }
    }

    // MARK: 剧集选集页

    private var episodesPage: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let h = hit {
                    Text(h.title).font(Theme.Typo.sub(.semibold)).foregroundColor(Dm.text2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                    Divider().background(Dm.surface3)
                }
                if busy {
                    ProgressView().padding(.vertical, 36)
                } else if episodes.isEmpty {
                    Text("该作品暂无可拉弹幕的分集")
                        .font(Theme.Typo.caption()).foregroundColor(Dm.text3)
                        .frame(maxWidth: .infinity).padding(.vertical, 36)
                } else {
                    ForEach(episodes, id: \.episodeId) { ep in
                        let isCurrent = danmaku.matchLabel.hasSuffix("· \(ep.title)")
                        navRow(ep.title, sub: isCurrent ? "当前弹幕" : "点按装载弹幕") {
                            if let s = activeSource, let h = hit {
                                sync.applyManualDanmaku(source: s, hit: h, ep: ep)
                                onClose()
                            }
                        }
                        Divider().background(Dm.surface3).padding(.leading, 16)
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
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { clearResults(); return }
        let query = DanmakuMatch.cleanKeyword(kw).isEmpty ? kw : DanmakuMatch.cleanKeyword(kw)
        let active = filterSourceId.flatMap { id in sources.first { $0.id == id } }.map { [$0] } ?? sources
        clearResults()
        busy = true
        hint = "正在融合搜索…"
        DispatchQueue.global(qos: .utility).async {
            // 并行搜全部启用源，每源独立容错，不因单源失败拖垮整体
            let results = active.map { src -> (DanmakuMatch.Source, [DanmakuMatch.SearchHit]) in
                let found = DanmakuMatch.search(src, keyword: query)
                return (src, found)
            }
            let ugc = DanmakuManifest.isClipOrUgc(query)
            func score(_ h: DanmakuMatch.SearchHit) -> Int {
                var sc = 0
                if h.title.caseInsensitiveCompare(query) == .orderedSame { sc += 100 }
                else if h.title.localizedCaseInsensitiveContains(query) { sc += 60 }
                else { sc += Int(DanmakuMatch.similarity(h.title, query) * 50) }
                if ["custom", "bili_season", "iqiyi", "tencent", "youku", "renren"].contains(h.kind) { sc += 20 }
                if DanmakuManifest.isClipOrUgc(h.title) { sc -= 80 }
                if ugc { sc -= 10 }
                return sc
            }
            var seen = Set<String>()
            let merged = results.flatMap { pair in pair.1.map { ($0, pair.0) } }
                .filter { seen.insert("\($0.0.sourceId)|\($0.0.animeId)|\($0.0.title)").inserted }
                .sorted { score($0.0) > score($1.0) }
                .prefix(30)
            DispatchQueue.main.async {
                busy = false
                hits = Array(merged)
                hint = merged.isEmpty ? "未找到「\(kw)」，可换源或调整关键词" : "融合搜索 · 找到 \(merged.count) 部作品"
            }
        }
    }

    private func loadEpisodes(_ h: DanmakuMatch.SearchHit, source: DanmakuMatch.Source) {
        activeSource = source
        hit = h
        episodes = []
        busy = true
        page = .episodes
        DispatchQueue.global(qos: .utility).async {
            let eps = DanmakuMatch.episodes(source, hit: h)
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
                    Text(text).font(Theme.Typo.body()).foregroundColor(Dm.text1).lineLimit(1)
                    if let s = sub, !s.isEmpty {
                        Text(s).font(Theme.Typo.caption()).foregroundColor(Dm.text3).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(">").font(Theme.Typo.sub(.medium)).foregroundColor(Dm.text3)
                    .frame(width: 16)
            }
            .padding(.horizontal, 16).frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private func chip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(Theme.Typo.sub(selected ? .semibold : .regular))
                .foregroundColor(selected ? Dm.onPrimary : Dm.text1)
                .frame(minHeight: 44)
                .padding(.horizontal, 16)
                .background(selected ? Dm.accent : Dm.surface2)
                .cornerRadius(22)
        }
        .buttonStyle(.pressable)
    }
}
