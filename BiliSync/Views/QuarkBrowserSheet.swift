import SwiftUI

/** 夸克网盘浏览器（首页入口 + 播放页「更换视频 → 夸克」共用）：Cookie 输入区智能显隐 */
struct QuarkBrowserSheet: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @Environment(\.dismiss) var dismiss
    @State private var cookieInput = LocalStore.shared.quarkCookie
    @State private var showCookie = LocalStore.shared.quarkCookie.isEmpty
    @State private var dirStack: [(fid: String, name: String)] = [("0", "根目录")]
    @State private var files: [QuarkParser.QuarkFile] = []
    @State private var series: [QuarkParser.QuarkFile] = []
    @State private var hasMore = false
    @State private var page = 1
    @State private var status = "未验证 · 填 Cookie 后点「测试登录」"
    @State private var loading = false
    @State private var fromPlayer = false
    @State private var showQrLogin = false
    // 全盘搜索状态
    @State private var searchText = ""
    @State private var searchMode = false
    @State private var searchKeyword = ""
    @State private var searchPage = 1
    @State private var searchHasMore = false

    var body: some View {
        NavigationView {
            // 单层滚动：整页（Cookie 区 / 搜索 / 状态 / 文件列表）都在同一个 ScrollView 里，
            // 文件列表不再自己嵌一层 ScrollView。旧结构是 VStack{ 头部 + 内层 ScrollView }：
            // Cookie 区展开或键盘弹出时头部把剩余高度吃光，列表只剩几行且滑不动（对齐安卓 Clean 版同款修复）。
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 12) {
                        if showCookie {
                            VStack(alignment: .leading, spacing: 8) {
                                Button { showQrLogin = true } label: {
                                    HStack(spacing: 8) {
                                        Text("扫码登录夸克网盘（推荐）")
                                            .font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.onPrimary)
                                        Spacer()
                                        Text("用夸克 App 扫码 >").font(Theme.Typo.caption()).foregroundColor(Theme.onPrimary.opacity(0.8))
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 13)
                                    .background(Theme.primary).cornerRadius(16)
                                }
                                Text("或手动粘贴 Cookie（扫码失效时的备用方式）")
                                    .font(Theme.Typo.caption(.medium)).foregroundColor(Theme.text2)
                                TextEditor(text: $cookieInput)
                                    .foregroundColor(Theme.text1).font(Theme.Typo.caption())
                                    .frame(minHeight: 78)
                                    .padding(8).background(Theme.surface2).cornerRadius(12)
                                Text("Chrome 登录 pan.quark.cn → F12 → Network → 点任意 drive-pc.quark.cn 请求 → Request Headers 里 Cookie: 只复制冒号后的一整段（须含 __pus、__puus，不要带 Cookie: 前缀、引号或花括号）。私有文件需会员账号才能满速。")
                                    .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                                PrimaryButton(title: "测试登录并列出文件") { loadDir("0", "根目录", 1) }
                            }
                        } else {
                            HStack {
                                Text("已登录 · \(dirStack.last?.name ?? "根目录")").font(Theme.Typo.caption(.medium)).foregroundColor(Theme.text1)
                                Spacer()
                                Button("更换 Cookie") { showCookie = true }
                                    .font(Theme.Typo.caption()).foregroundColor(Theme.accent)
                            }
                        }

                        // 全盘搜索栏（iOS 风格：灰底圆角 + 放大镜 + 清除 + 搜索），44pt 点击目标
                        HStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Text("搜").font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.text3)
                                    .frame(width: 20)
                                TextField("搜索文件名 / 片名（全盘）", text: $searchText)
                                    .font(Theme.Typo.sub()).foregroundColor(Theme.text1)
                                    .submitLabel(.search)
                                    .onSubmit { doSearch(searchText, pageNo: 1, append: false) }
                                    .onChange(of: searchText) { v in
                                        if v.isEmpty && searchMode { exitSearch() }
                                    }
                                if !searchText.isEmpty {
                                    Button { searchText = ""; exitSearch() } label: {
                                        Text("✕").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                                    }
                                    .frame(width: 28, height: 28)
                                }
                            }
                            .padding(.horizontal, 10).frame(height: 44)
                            .background(Theme.surface2).cornerRadius(12)
                            Button("搜索") { doSearch(searchText, pageNo: 1, append: false) }
                                .font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.accent)
                                .frame(minWidth: 44, minHeight: 44)
                        }

                        Text(status).font(Theme.Typo.caption()).foregroundColor(Theme.text3)

                        if !searchMode && dirStack.count > 1 {
                            Button { dirStack.removeLast(); page = 1; loadDir(dirStack.last!.fid, dirStack.last!.name, 1) } label: {
                                Text("↑ 返回上级（\(dirStack.last?.name ?? "")）").font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.accent)
                            }
                        }

                        if !searchMode && dirStack.count > 1 && series.count >= 2 {
                            Button { playQuarkSeries(1) } label: {
                                HStack(spacing: 10) {
                                    Text(">")
                                        .font(Theme.Typo.sub(.bold)).foregroundColor(Theme.onPrimary)
                                        .frame(width: 34, height: 34).background(Theme.primary).cornerRadius(12)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("作为分 P 播放本目录 · \(series.count) 集")
                                            .font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.text1)
                                            .lineLimit(1)
                                        Text("\(seriesLabel(series.first)) → \(seriesLabel(series.last)) · 按集数排序，仅房主可切 P")
                                            .font(Theme.Typo.caption()).foregroundColor(Theme.text3).lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(12).background(Theme.surface2).cornerRadius(18)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)
                    .padding(.bottom, 8)

                    // 文件列表：直接铺在同一层 ScrollView 的 LazyVStack 里，跟随整页滚动
                    let visible = files.filter { $0.isDir || $0.isVideo }
                    if visible.isEmpty && !loading {
                        Text(searchMode ? "没有找到匹配「\(searchKeyword)」的文件" : "该目录没有可播放的文件")
                            .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                            .frame(maxWidth: .infinity).padding(.vertical, 20)
                    }
                    ForEach(visible, id: \.fid) { f in
                        Button { onFile(f) } label: {
                            HStack(spacing: 10) {
                                Text(Theme.sym(f.isDir ? "folder" : "play.circle"))
                                    .foregroundColor(f.isDir ? Theme.text2 : Theme.accent)
                                Text(f.name).font(Theme.Typo.caption()).foregroundColor(Theme.text1).lineLimit(1)
                                Spacer()
                                Text(f.isDir ? "文件夹" : fmtSize(f.size)).font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                            }
                            .padding(.vertical, 12).padding(.horizontal, 22)
                            .frame(minHeight: 44)
                        }
                    }
                    if searchMode && searchHasMore {
                        Button { doSearch(searchKeyword, pageNo: searchPage + 1, append: true) } label: {
                            Text("↓ 加载更多结果").font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.accent)
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                        }
                    } else if !searchMode && hasMore {
                        Button { page += 1; loadDir(dirStack.last!.fid, dirStack.last!.name, page) } label: {
                            Text("↓ 加载下一页").font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.accent)
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                        }
                    }
                    if loading { ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12) }
                }
                .padding(.bottom, 16)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("夸克网盘 · 我的网盘").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
            .onAppear { if !cookieInput.isEmpty { loadDir("0", "根目录", 1) } }
        }
        .sheet(isPresented: $showQrLogin) { QuarkQrLoginSheet { ck in
            cookieInput = ck
            showQrLogin = false
            showCookie = false
            LocalStore.shared.setQuarkCookie(ck)
            state.quarkCookie = ck
            state.reloadLocalSettings()
            loadDir("0", "根目录", 1)
        } }
    }

    func loadDir(_ fid: String, _ title: String, _ pageNo: Int) {
        let ck = QuarkParser.cleanCookie(cookieInput)
        guard !ck.isEmpty else { status = "请先填写夸克 Cookie"; showCookie = true; return }
        loading = true
        status = "正在读取目录…"
        DispatchQueue.global(qos: .utility).async {
            do {
                // 自动翻完所有页（目录里常混几百个 .nfo/.json 刮削文件，第一页 50 条可能全是它们）
                let folder = try QuarkParser.listAllFolder(ck, pdirFid: fid)
                let visibleCount = folder.files.filter { $0.isDir || $0.isVideo }.count
                DispatchQueue.main.async {
                    loading = false
                    LocalStore.shared.setQuarkCookie(ck)
                    state.quarkCookie = ck
                    showCookie = false
                    state.reloadLocalSettings()
                    files = folder.files
                    series = QuarkParser.seriesEpisodes(from: folder.files)
                    hasMore = false
                    status = "已登录 · \(title) · \(visibleCount) 个视频/文件夹（共 \(folder.files.count) 项）"
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    loading = false
                    status = "读取失败：\(msg)"
                    if QuarkParser.looksLikeCookieExpired(msg) {
                        showCookie = true
                        state.toast("夸克 Cookie 可能已失效，请重新粘贴")
                    }
                }
            }
        }
    }

    /// 全盘搜索（跨所有目录），结果复用文件列表渲染；点文件夹进入该目录、点视频直接选片
    func doSearch(_ raw: String, pageNo: Int, append: Bool) {
        let kw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let ck = QuarkParser.cleanCookie(cookieInput)
        guard !ck.isEmpty else { status = "请先填写夸克 Cookie"; showCookie = true; return }
        guard !kw.isEmpty else { status = "请输入要搜索的文件名 / 片名"; return }
        searchMode = true
        searchKeyword = kw
        searchPage = pageNo
        loading = true
        status = append ? "正在加载更多「\(kw)」…" : "正在全盘搜索「\(kw)」…"
        DispatchQueue.global(qos: .utility).async {
            do {
                let res = try QuarkParser.search(ck, query: kw, page: pageNo, size: 50)
                let visibleCount = res.files.filter { $0.isDir || $0.isVideo }.count
                DispatchQueue.main.async {
                    loading = false
                    LocalStore.shared.setQuarkCookie(ck)
                    state.quarkCookie = ck
                    showCookie = false
                    state.reloadLocalSettings()
                    self.searchHasMore = res.hasMore
                    self.files = append ? (self.files + res.files) : res.files
                    self.series = []
                    status = "搜索「\(kw)」· \(visibleCount) 个视频/文件夹"
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    loading = false
                    status = "搜索失败：\(msg)"
                    if QuarkParser.looksLikeCookieExpired(msg) {
                        showCookie = true
                        state.toast("夸克 Cookie 可能已失效，请重新粘贴")
                    }
                }
            }
        }
    }

    /// 清空搜索 → 回到当前目录浏览
    private func exitSearch() {
        searchMode = false
        searchHasMore = false
        loadDir(dirStack.last!.fid, dirStack.last!.name, 1)
    }

    /// 片源决定权只在房主：进了别人的房间后，成员仍然可以浏览目录，但不能选片起播
    private func canPickSource() -> Bool {
        if !state.currentRoom.isEmpty && !sync.isOwner {
            state.toast("只有房主可以选择片源")
            return false
        }
        return true
    }

    func onFile(_ f: QuarkParser.QuarkFile) {
        if f.isDir {
            if searchMode {
                // 搜索结果里点文件夹：退出搜索、把该目录压入栈（其上级为根目录）后正常浏览
                searchMode = false
                searchHasMore = false
                searchText = ""
                dirStack = [("0", "根目录"), (f.fid, f.name)]
            } else {
                dirStack.append((f.fid, f.name))
            }
            page = 1
            loadDir(f.fid, f.name, 1)
            return
        }
        guard canPickSource() else { return }
        // 单文件模式（电影目录只有一个视频）：不构成分 P，行为与改动前一致
        playQuark(f: f, parts: [], index: 1)
    }

    private func seriesLabel(_ f: QuarkParser.QuarkFile?) -> String {
        guard let f = f else { return "" }
        return QuarkParser.episodeLabel(f.name) ?? f.name
    }

    /// 「整季作为分 P」入口：同目录正片按集数排序 → 存 fid→集号 映射（只房主本机需要）→ 起播第 index 集。
    /// 房间 fileId 仍是 `quark|<该集fid>`，所以切 P 在协议层就是一次普通换源，安卓零改动即可跟随。
    func playQuarkSeries(_ index: Int) {
        guard index >= 1, index <= series.count, let dir = dirStack.last else { return }
        guard canPickSource() else { return }
        let dirName = QuarkParser.seriesTitle(fromDir: dir.name)
        var parts: [LocalStore.QuarkPart] = []
        for (i, f) in series.enumerated() {
            let sub = QuarkParser.matchSubtitles(videoName: f.name, files: files).first
            parts.append(LocalStore.QuarkPart(fid: f.fid,
                                              name: QuarkParser.episodeLabel(f.name) ?? "P\(i + 1)",
                                              subFid: sub?.fid ?? "", subName: sub?.name ?? ""))
        }
        LocalStore.shared.setQuarkSeries(dirFid: dir.fid, dirName: dirName, parts: parts)
        playQuark(f: series[index - 1], parts: parts, index: index)
    }

    private func playQuark(f: QuarkParser.QuarkFile, parts: [LocalStore.QuarkPart], index: Int) {
        let ck = QuarkParser.cleanCookie(cookieInput)
        let part = parts.first(where: { $0.fid == f.fid })
        // 不要写成 part?.subFid.flatMap { }：可选链会吃掉整条后缀链，Swift 会把它解析成
        // String.flatMap（逐 Character），$0.fid 就对不上了。用显式分支取该集配对的字幕。
        var sub: QuarkParser.QuarkFile? = nil
        if let p = part, !p.subFid.isEmpty { sub = files.first(where: { $0.fid == p.subFid }) }
        if sub == nil { sub = QuarkParser.matchSubtitles(videoName: f.name, files: files).first }
        let dirName = dirStack.count > 1 ? QuarkParser.seriesTitle(fromDir: dirStack.last!.name) : f.name
        let title = parts.isEmpty ? f.name : dirName
        // 封面预解析（不阻塞起播）：扫描同目录刮削图 / NFO 本地图引用 → 记 videoFid→imageFid 映射并缓存到本地。
        // 历史房间/继续观看卡片据此显示夸克片源真实封面；解析/下载失败则继续用生成式封面兜底。
        let coverVideoFids: [String] = parts.isEmpty ? [f.fid] : parts.map { $0.fid }
        let coverFiles = files
        let coverVideoName: String? = parts.isEmpty ? f.name : nil
        DispatchQueue.global(qos: .utility).async {
            guard let imgFid = QuarkParser.resolveCoverFid(cookie: ck, videoName: coverVideoName, files: coverFiles) else { return }
            for vid in coverVideoFids { LocalStore.shared.setQuarkCover(videoFid: vid, imageFid: imgFid) }
            _ = QuarkParser.cachedCoverPath(cookie: ck, imageFid: imgFid)
        }
        state.toast("正在获取会员播放流：\(part?.name ?? f.name)" + (sub != nil ? "（附带字幕）" : ""))
        DispatchQueue.global(qos: .utility).async {
            do {
                let link = try QuarkParser.getDownloadUrl(ck, fid: f.fid)
                let pages: [BiliPage] = parts.isEmpty
                    ? [BiliPage(cid: 0, page: 1, part: f.name, duration: link.durationSec)]
                    : parts.enumerated().map { BiliPage(cid: Int64($0.offset + 1), page: $0.offset + 1,
                                                        part: $0.element.name, duration: 0) }
                var res = BiliResult(
                    bvid: "quark|\(f.fid)", cid: 0, title: title,
                    pages: pages,
                    playUrl: link.url, videoUrl: nil, audioUrl: nil, isDash: false,
                    quality: 0, acceptQuality: [0], durationSec: link.durationSec,
                    sourceKind: "quark", sourceFid: f.fid,
                    httpCookie: link.cookie.isEmpty ? ck : link.cookie,
                    httpReferrer: QuarkParser.referer, httpUserAgent: QuarkParser.ua,
                    subFid: sub?.fid ?? "", subName: sub?.name ?? "",
                    quarkResolution: link.resolution
                )
                res.currentP = parts.isEmpty ? 1 : index
                DispatchQueue.main.async {
                    LocalStore.shared.setQuarkCookie(ck)
                    state.quarkCookie = ck
                    state.reloadLocalSettings()
                    dismiss()
                    if !state.currentRoom.isEmpty && !sync.isOwner {
                        state.toast("只有房主可以更换视频")
                        return
                    }
                    if state.currentRoom.isEmpty {
                        state.currentRoom = String(format: "%06d", Int.random(in: 100000...999999))
                        sync.connect(room: state.currentRoom, fileId: res.roomFileId,
                                     durationSec: Double(res.durationSec), createAsOwner: true)
                    }
                    // 关键：房主本机必须自己 apply。原先只 publish，本机起播完全依赖服务器把
                    // Set.file 回显给自己再走 followRemoteFile/applyDirectLink —— 夸克这条链路
                    // 回显常被 2s/4s 去重窗口与「直链新鲜度」挡掉，于是表现为：安卓已经播夸克、
                    // iPhone 还在放原来那条 B 站视频，换P 面板里也就看不到本季的分P 列表。
                    // 顺序与 B 站换源(handleSwitchSource)、夸克切P(switchQuarkPart) 保持一致。
                    sync.apply(res, autoPlay: true, startPos: 0)
                    sync.publish(res)
                    let now = Int64(Date().timeIntervalSince1970 * 1000)
                    LocalStore.shared.upsertRoom(LocalStore.RoomEntry(code: state.currentRoom, title: title,
                                                                     bvid: res.roomFileId, page: res.currentP, ts: now))
                    LocalStore.shared.setRoomSource(state.currentRoom, bvid: res.roomFileId,
                                                    page: res.currentP, title: title)
                    state.toast("夸克取链：\(QuarkParser.resolutionLabel(link.resolution)) 转码 MP4\(parts.isEmpty ? "" : " · 共 \(parts.count) P")")
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    state.toast("取直链失败：\(msg)")
                    if QuarkParser.looksLikeCookieExpired(msg) { showCookie = true }
                }
            }
        }
    }

}

/** 夸克扫码登录弹层：生成二维码 → 后台轮询 → 成功后回调 Cookie 并自动列目录 */
struct QuarkQrLoginSheet: View {
    let onSuccess: (String) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var qr: QuarkLogin.QrSession? = nil
    @State private var status = "正在生成二维码…"
    @State private var polling = false

    var body: some View {
        VStack(spacing: 16) {
            Text("扫码登录夸克网盘").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
            if let img = qr?.image {
                Image(uiImage: img)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 220, height: 220)
                    .padding(12).background(.white).cornerRadius(16)
            } else {
                Rectangle().fill(Theme.surface2).frame(width: 220, height: 220).cornerRadius(16)
                    .overlay(ProgressView())
            }
            Text(status).font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                .multilineTextAlignment(.center)
            Text("打开手机「夸克 App」→ 扫一扫 → 确认登录。二维码约 5 分钟有效，过期请刷新。")
                .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                .multilineTextAlignment(.center)
            Button("刷新二维码") { newQr() }
                .font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.accent)
            Button("取消") { dismiss() }
                .font(Theme.Typo.sub()).foregroundColor(Theme.text3)
        }
        .padding(24).background(Theme.bg)
        .onAppear { newQr() }
    }

    private func newQr() {
        polling = false
        status = "正在生成二维码…"
        DispatchQueue.global(qos: .utility).async {
            do {
                let s = try QuarkLogin.generateQr()
                DispatchQueue.main.async { qr = s; startPoll(s.token) }
            } catch {
                DispatchQueue.main.async { status = "生成失败：\(error.localizedDescription)" }
            }
        }
    }

    private func startPoll(_ token: String) {
        polling = true
        DispatchQueue.global(qos: .utility).async {
            while polling {
                let r = QuarkLogin.poll(token)
                DispatchQueue.main.async { status = desc(r) }
                switch r {
                case .success(let ck):
                    polling = false
                    DispatchQueue.main.async { onSuccess(ck) }
                    return
                case .expired, .error:
                    polling = false
                    return
                case .waiting:
                    break
                }
            }
        }
    }

    private func desc(_ r: QuarkLogin.PollResult) -> String {
        switch r {
        case .waiting(let s): return s
        case .success: return "登录成功，正在读取网盘…"
        case .expired(let s), .error(let s): return s
        }
    }
}
