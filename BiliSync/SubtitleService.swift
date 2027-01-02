import Foundation

/**
 * 字幕：三类来源统一到同一个面板与叠加渲染链路
 * 1) B 站 CC / AI 字幕（player/v2 接口，JSON 时间轴）
 * 2) 夸克同目录匹配到的外挂字幕（SRT / ASS / VTT，下载后本地解析）
 * 3) 视频文件内嵌字幕轨（由 VLC 枚举并原生渲染，选中时隐藏本地叠加层）
 */
final class SubtitleStore: ObservableObject {
    static let shared = SubtitleStore()
    @Published var tracks: [SubtitleTrack] = []
    @Published var cues: [SubtitleCue] = []
    @Published var selectedLan: String = UserDefaults.standard.string(forKey: "bilisync_subtitle_lan") ?? ""
    @Published var loading: Bool = false
    @Published var statusText: String = ""
    @Published var embeddedTracks: [EmbeddedSubtitle] = []
    /// 字幕字号（pt）：本地叠加字幕实时生效，内嵌字幕映射到 VLC freetype-rel-fontsize
    @Published var fontSize: Int = (UserDefaults.standard.object(forKey: "bilisync_subtitle_font_size") as? Int) ?? 16

    private(set) var extFid: String = ""
    private(set) var extName: String = ""
    private var extCues: [SubtitleCue] = []
    // OpenSubtitles 在线字幕候选（按 .nfo IMDb ID 精确匹配 + 简中优先 + 时长校验）
    @Published var onlineItems: [OpenSubtitlesService.Item] = []
    private var onlineCues: [SubtitleCue] = []
    private var onlineTargetDur: Int = 0
    private var onlineKey: String = ""
    /// 房主当前激活的在线字幕（发布直链时随 DirectLink 下发）；成员用 loadRemoteOnline 直接激活
    private(set) var activeOnlineSub: OpenSubtitlesService.Item? = nil
    /// 成员已收到房主下发在线字幕：阻止本机 loadOnline 各自匹配把房主字幕覆盖掉
    private var remoteOnlineRequested = false
    /// 房主激活在线字幕后回调（SyncController 据此补发带在线字幕字段的直链）
    var onOnlineSubtitleActivated: ((OpenSubtitlesService.Item) -> Void)? = nil
    private var currentKey: String = ""
    private var cueCache: [String: [SubtitleCue]] = [:]
    private let prefKey = "bilisync_subtitle_lan"

    private init() {}

    /// 调整字号并持久化（12~32pt，默认 16）。参考 IINA / Swiftfin 的字幕字号档位设计。
    func setFontSize(_ pt: Int) {
        let v = max(12, min(32, pt))
        fontSize = v
        UserDefaults.standard.set(v, forKey: "bilisync_subtitle_font_size")
    }

    /// 字号(pt) → VLC freetype-rel-fontsize（分母，越小字越大；默认 16 对应约 1/16 屏高）。
    /// 16pt → 16；22pt → 12；32pt → 8；12pt → 21。
    static func vlcRelFontSize(for pt: Int) -> Int {
        return max(8, min(22, Int(round(256.0 / Double(max(12, min(32, pt)))))))
    }

    func clear() {
        currentKey = ""
        tracks = []
        cues = []
        statusText = ""
        embeddedTracks = []
        extFid = ""
        extName = ""
        extCues = []
        onlineItems = []
        onlineCues = []
        onlineKey = ""
        activeOnlineSub = nil
        remoteOnlineRequested = false
        loading = false
        if selectedLan == "ext" || selectedLan.hasPrefix("emb:") || selectedLan.hasPrefix("os:") {
            selectedLan = ""
        }
        PlayerEngine.shared.setEmbeddedSubtitle(nil)
    }

    /// 视频/分P 变化时调用：拉取该视频的 B 站 CC/AI 字幕轨，若已记住语言则自动应用
    func load(bvid: String, cid: Int64, cookie: String) {
        let key = "bili|\(bvid)|\(cid)"
        if key == currentKey { return }
        currentKey = key
        tracks = []
        cues = []
        extFid = ""
        extName = ""
        extCues = []
        embeddedTracks = []
        onlineItems = []
        onlineCues = []
        onlineKey = ""
        activeOnlineSub = nil
        remoteOnlineRequested = false
        statusText = ""
        PlayerEngine.shared.setEmbeddedSubtitle(nil)
        if selectedLan == "ext" || selectedLan.hasPrefix("emb:") || selectedLan.hasPrefix("os:") {
            selectedLan = ""
        }
        if selectedLan.isEmpty {
            selectedLan = UserDefaults.standard.string(forKey: prefKey) ?? ""
        }
        guard !bvid.isEmpty, cid > 0 else { return }
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = SubtitleStore.fetchTracks(bvid: bvid, cid: cid, cookie: cookie)
            DispatchQueue.main.async {
                guard let self = self, self.currentKey == key else { return }
                self.loading = false
                self.tracks = list
                if list.isEmpty { self.statusText = "该视频暂无字幕" }
                // 若之前选过字幕语言且本视频有对应轨 → 自动沿用；否则关闭
                if !self.selectedLan.isEmpty {
                    if let hit = list.first(where: { $0.lan == self.selectedLan }) {
                        self.applyTrack(hit)
                    } else {
                        self.selectedLan = ""
                        UserDefaults.standard.set("", forKey: self.prefKey)
                    }
                }
            }
        }
    }

    /// 夸克片源同目录匹配到的外挂字幕：下载并解析，成功后自动启用
    func loadExternal(cookie: String, fid: String, name: String) {
        let key = "ext|\(fid)"
        if key == currentKey { return }
        currentKey = key
        tracks = []
        cues = []
        extFid = ""
        extName = ""
        extCues = []
        embeddedTracks = []
        onlineItems = []
        onlineCues = []
        onlineKey = ""
        activeOnlineSub = nil
        remoteOnlineRequested = false
        statusText = ""
        loading = false
        selectedLan = ""
        PlayerEngine.shared.setEmbeddedSubtitle(nil)
        guard !fid.isEmpty else { return }
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var parsed: [SubtitleCue] = []
            var failMsg = ""
            do {
                let text = try QuarkParser.fetchSubtitleText(cookie: cookie, fid: fid)
                parsed = SubtitleParser.parse(text, hintName: name)
            } catch {
                failMsg = error.localizedDescription
            }
            DispatchQueue.main.async {
                guard let self = self, self.currentKey == key else { return }
                self.loading = false
                if parsed.isEmpty {
                    self.extFid = ""
                    self.extName = ""
                    self.extCues = []
                    self.statusText = failMsg.isEmpty ? "外挂字幕为空" : "外挂字幕加载失败：\(failMsg)"
                    SyncplayClient.sdiag("ext subtitle load failed fid=\(fid) \(failMsg)")
                } else {
                    self.extFid = fid
                    self.extName = name.isEmpty ? fid : name
                    self.extCues = parsed
                    self.selectedLan = "ext"
                    self.cues = parsed
                    // 外挂字幕走本地叠加渲染，必须关闭 VLC 内嵌轨，否则两者同时显示/交替造成闪烁重影
                    PlayerEngine.shared.setEmbeddedSubtitle(nil)
                    self.statusText = "外挂字幕 · \(parsed.count) 条"
                    SyncplayClient.sdiag("ext subtitle loaded fid=\(fid) cues=\(parsed.count) name=\(name)")
                }
            }
        }
    }

    /// 夸克片无同目录外挂时，按 .nfo IMDb ID 精确匹配 OpenSubtitles 在线中文字幕（简中优先 + 时长校验）
    func loadOnline(cookie: String, fid: String, title: String, videoDuration: Int) {
        let key = LocalStore.shared.openSubtitlesApiKey
        guard !key.isEmpty, !fid.isEmpty else { return }
        if remoteOnlineRequested || selectedLan.hasPrefix("os:") { return } // 已由房主下发在线字幕激活，无需各自匹配
        let tag = fid
        if onlineKey == tag || currentKey == "ext|\(fid)" { return }
        onlineKey = tag
        // 读 .nfo 需网盘登录态（本地 quark_cookie）；跟随直链时 cookie 是 v2/play 播放鉴权 cookie，调网盘接口会失败
        let nfoCookie = LocalStore.shared.quarkCookie.isEmpty ? cookie : LocalStore.shared.quarkCookie
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let nfo = QuarkParser.readNfo(nfoCookie, fid: fid)
            let year = nfo.year > 1900 ? nfo.year : OpenSubtitlesService.yearOf(title)
            let found = OpenSubtitlesService.search(key: key, title: title, year: year, imdbId: nfo.imdbId)
            let target = nfo.durationSec > 0 ? nfo.durationSec : videoDuration
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent("BiliSync/ossubs", isDirectory: true)
            var items = found
            var picked: OpenSubtitlesService.Item?
            var pickedCues: [SubtitleCue] = []
            for idx in items.indices {
                guard let f = OpenSubtitlesService.download(key: key, fileId: items[idx].fileId, cacheDir: cache),
                      let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
                let end = OpenSubtitlesService.lastEndSec(text)
                items[idx].subEnd = end
                let cues = SubtitleParser.parse(text, hintName: f.lastPathComponent)
                if picked == nil && items[idx].isSimplified && OpenSubtitlesService.durationOk(end, target) {
                    picked = items[idx]
                    pickedCues = cues
                    break
                }
            }
            if picked == nil, let fallback = items.first(where: { $0.isSimplified }) ?? items.first,
               let f = OpenSubtitlesService.download(key: key, fileId: fallback.fileId, cacheDir: cache),
               let text = try? String(contentsOf: f, encoding: .utf8) {
                picked = fallback
                pickedCues = SubtitleParser.parse(text, hintName: f.lastPathComponent)
            }
            DispatchQueue.main.async {
                guard let self = self, self.onlineKey == tag else { return }
                self.loading = false
                self.onlineItems = items
                self.onlineTargetDur = target
                if let p = picked, !pickedCues.isEmpty, self.selectedLan.isEmpty, self.extFid.isEmpty {
                    self.onlineCues = pickedCues
                    self.selectedLan = "os:\(p.fileId)"
                    self.cues = pickedCues
                    self.activeOnlineSub = p
                    self.statusText = "在线字幕 \(p.langTag) · \(pickedCues.count) 条"
                    SyncplayClient.sdiag("OPENSUB auto applied fid=\(p.fileId) cues=\(pickedCues.count) end=\(p.subEnd) imdb=\(nfo.imdbId)")
                    self.onOnlineSubtitleActivated?(p)
                }
            }
        }
    }

    private func activateOnline(_ item: OpenSubtitlesService.Item) {
        let key = LocalStore.shared.openSubtitlesApiKey
        guard !key.isEmpty else { statusText = "请先在「我的」配置 OpenSubtitles Api-Key"; return }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("BiliSync/ossubs", isDirectory: true)
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let f = OpenSubtitlesService.download(key: key, fileId: item.fileId, cacheDir: cache),
                  let text = try? String(contentsOf: f, encoding: .utf8) else {
                DispatchQueue.main.async { self?.loading = false; self?.statusText = "在线字幕下载失败" }
                return
            }
            let cues = SubtitleParser.parse(text, hintName: f.lastPathComponent)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                self.onlineCues = cues
                self.activeOnlineSub = item
                self.onOnlineSubtitleActivated?(item)
                self.select("os:\(item.fileId)")
            }
        }
    }

    /// 成员收到房主下发的在线字幕：直接用房主 Api-Key 下载同一 file_id，免配 key / 免各自匹配
    func loadRemoteOnline(fileId: String, key: String, lang: String, name: String) {
        guard let fid = Int(fileId), fid > 0 else { return }
        remoteOnlineRequested = true
        let useKey = key.isEmpty ? LocalStore.shared.openSubtitlesApiKey : key
        guard !useKey.isEmpty else {
            SyncplayClient.sdiag("OPENSUB remote skip: no key fid=\(fid)")
            return
        }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("BiliSync/ossubs", isDirectory: true)
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let f = OpenSubtitlesService.download(key: useKey, fileId: fid, cacheDir: cache),
                  let text = try? String(contentsOf: f, encoding: .utf8) else {
                DispatchQueue.main.async { self?.loading = false; self?.statusText = "房主在线字幕下载失败" }
                return
            }
            let cues = SubtitleParser.parse(text, hintName: f.lastPathComponent)
            let item = OpenSubtitlesService.Item(fileId: fid, language: lang,
                release: name.isEmpty ? "在线字幕" : name, downloadCount: 0, score: 0, subEnd: 0)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                self.onlineItems = [item]
                self.onlineCues = cues
                self.activeOnlineSub = item
                self.selectedLan = "os:\(fid)"
                self.cues = cues
                self.statusText = "已同步房主在线字幕 · \(cues.count) 条"
                SyncplayClient.sdiag("OPENSUB remote applied fid=\(fid) cues=\(cues.count) name=\(name)")
            }
        }
    }

    /// 内嵌轨语言优先级：简体中文 > 其他中文 > 繁体 > 英文 > 日文 > 其他
    static func languageRank(_ name: String) -> Int {
        let l = name.lowercased()
        if l.contains("chs") || l.contains("simplified") || l.contains("zh-cn") || l.contains("zh_cn") ||
            l.contains("简体") || (l.contains("sc") && (l.contains("chinese") || l.contains("zh"))) { return 0 }
        if l.contains("cht") || l.contains("traditional") || l.contains("zh-tw") || l.contains("zh_tw") ||
            l.contains("繁体") { return 10 }
        if l.contains("chi") || l.contains("chinese") || l.contains("中文") || l.contains("zh") { return 5 }
        if l.contains("eng") || l.contains("english") || l.contains("英文") { return 20 }
        if l.contains("jpn") || l.contains("japanese") || l.contains("日文") || l.contains("日语") { return 30 }
        return 40
    }

    /// PlayerEngine 在文件加载后回报内嵌字幕轨：按语言排序，简体中文优先
    func updateEmbedded(_ list: [EmbeddedSubtitle]) {
        let sorted = list.sorted { Self.languageRank($0.name) < Self.languageRank($1.name) }
        embeddedTracks = sorted
        // 内嵌字幕由 VLC 渲染：iDroid 环境下 VLC/CoreText 加载中文字体有缺陷（PingFangUI.ttc face
        // 索引错位 → 中文变 □□□），因此不自动启用内嵌轨，避免一进来就显示方块；
        // 由用户在字幕面板手动选择。外挂字幕（本地 SwiftUI 叠加，用系统字体）则仍自动启用。
        if selectedLan.hasPrefix("emb:") {
            let idx = Int(selectedLan.dropFirst(4)) ?? -1
            if !sorted.contains(where: { $0.id == idx }) {
                selectedLan = ""
                PlayerEngine.shared.setEmbeddedSubtitle(nil)
            }
        }
    }

    /// 字幕面板条目：B 站轨 + 网盘外挂 + 内嵌
    struct Entry: Identifiable {
        let id: String
        let title: String
        let detail: String
    }

    func entries() -> [Entry] {
        var out: [Entry] = []
        for t in tracks {
            out.append(Entry(id: t.lan, title: t.lanDoc, detail: t.lan))
        }
        if !extFid.isEmpty {
            var nm = extName
            for ext in [".srt", ".ass", ".ssa", ".vtt"] where nm.lowercased().hasSuffix(ext) {
                nm = String(nm.dropLast(ext.count))
                break
            }
            if nm.count > 24 { nm = String(nm.prefix(24)) + "…" }
            out.append(Entry(id: "ext", title: "网盘外挂 · \(nm)", detail: "夸克同目录"))
        }
        for e in embeddedTracks {
            out.append(Entry(id: "emb:\(e.id)", title: "内嵌 · \(e.name)", detail: "视频自带"))
        }
        let target = onlineTargetDur > 0 ? onlineTargetDur : 0
        for it in onlineItems {
            var nm = it.release.isEmpty ? "在线字幕" : it.release
            if nm.count > 18 { nm = String(nm.prefix(18)) + "…" }
            let durTag = (it.subEnd > 0 && target > 0)
                ? (OpenSubtitlesService.durationOk(it.subEnd, target) ? " ✓时长匹配" : " ⚠时长不符") : ""
            out.append(Entry(id: "os:\(it.fileId)", title: "在线 \(it.langTag) \(nm)\(durTag)", detail: "OpenSubtitles"))
        }
        return out
    }

    func select(_ key: String) {
        selectedLan = key
        // 只持久化 B 站语言偏好；网盘外挂/内嵌/在线为片源级临时选择，不覆盖偏好
        if key != "ext" && !key.hasPrefix("emb:") && !key.hasPrefix("os:") {
            UserDefaults.standard.set(key, forKey: prefKey)
        }
        if key.hasPrefix("emb:") {
            let idx = Int(key.dropFirst(4)) ?? -1
            cues = []
            PlayerEngine.shared.setEmbeddedSubtitle(idx >= 0 ? idx : nil)
            return
        }
        PlayerEngine.shared.setEmbeddedSubtitle(nil)
        if key.isEmpty { cues = []; return }
        if key == "ext" {
            cues = extCues
            return
        }
        if key.hasPrefix("os:") {
            let fid = Int(key.dropFirst(3))
            if let it = onlineItems.first(where: { $0.fileId == fid }), onlineCues.isEmpty {
                activateOnline(it)
            } else {
                cues = onlineCues
            }
            return
        }
        if let t = tracks.first(where: { $0.lan == key }) { applyTrack(t) } else { cues = [] }
    }

    private func applyTrack(_ t: SubtitleTrack) {
        PlayerEngine.shared.setEmbeddedSubtitle(nil)
        if let cached = cueCache[t.url] { cues = cached; return }
        let url = t.url
        loading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let list = SubtitleStore.fetchCues(url: url)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.loading = false
                self.cueCache[url] = list
                if self.selectedLan == t.lan {
                    self.cues = list
                    if list.isEmpty { self.statusText = "该字幕轨没有内容" }
                }
            }
        }
    }

    /// 当前时刻应显示的字幕文本（二分查找，按 from 排序）
    func text(at sec: Double) -> String {
        guard !cues.isEmpty else { return "" }
        var lo = 0, hi = cues.count - 1, idx = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].from <= sec { idx = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard idx >= 0 else { return "" }
        // 兼容重叠字幕（同一时刻多条 from 相同/嵌套）
        var lines: [String] = []
        var i = idx
        while i >= 0 && i >= idx - 4 {
            let c = cues[i]
            if c.from <= sec && sec <= c.to, !c.content.isEmpty {
                if !lines.contains(c.content) { lines.insert(c.content, at: 0) }
            }
            if c.from < sec - 3.0 { break }
            i -= 1
        }
        return Self.wrapSubtitleLine(Self.stripPunctuation(lines.joined(separator: "\n")), maxEm: Self.subtitleMaxEm())
    }

    /// 按当前字号估算单行最多容纳的「汉字宽」数（横屏可用宽约 760pt，留边距余量，字号越大每行越少）
    private static func subtitleMaxEm() -> Double {
        let em = Double(max(12, SubtitleStore.shared.fontSize))
        return min(36, max(14, 760.0 / em * 0.92))
    }

    private static let subBadEnd = Set("一二三四五六七八九十两几半个之的第每各某")
    private static let subGoodStart = Set("是但而却也都就才又则故因所其这那还把被给让从以")
    private static let subBadStart = Set("的了着过之个们吧吗呢呀啊哦")

    /// 位置 k 断行的语义/词边界偏好：英文严禁拆词、中文不拆「之一/一个」等、虚词宜作行首。
    private static func subBreakPenalty(_ ch: [Character], _ k: Int) -> Double {
        if k <= 0 || k >= ch.count { return 0 }
        let a = ch[k - 1], b = ch[k]
        var cost = 0.0
        let aAscii = (a.unicodeScalars.first?.value ?? 0x80) <= 0x7F
        let bAscii = (b.unicodeScalars.first?.value ?? 0x80) <= 0x7F
        if aAscii && bAscii && (a.isLetter || a.isNumber) && (b.isLetter || b.isNumber) { cost += 100 }
        if a == " " || b == " " { cost -= 2 }
        if !aAscii && subBadEnd.contains(a) { cost += 9 }
        if !bAscii && subBadStart.contains(b) { cost += 9 }
        if !bAscii && subGoodStart.contains(b) { cost -= 3 }
        return cost
    }

    /// 固定行数 n=ceil(total/maxEm)（最多 3 行），动态规划把整句精确分成 n 行，最小化各行宽度方差
    /// 并叠加词边界/寡行惩罚——根治逐行贪心导致的「孤字掉到下一行」（借鉴 Knuth-Plass / text-wrap: balance）。
    static func wrapSubtitleLine(_ s: String, maxEm: Double) -> String {
        guard !s.isEmpty, maxEm > 0 else { return s }
        var out: [String] = []
        for raw in s.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") {
            let p = raw.trimmingCharacters(in: .whitespaces)
            if p.isEmpty { continue }
            let ch = Array(p)
            let len = ch.count
            var pre = [Double](repeating: 0, count: len + 1)
            for i in 0..<len { pre[i + 1] = pre[i] + subCharWidth(ch[i]) }
            let total = pre[len]
            if total <= maxEm { out.append(p); continue }
            let n = min(3, Int(ceil(total / maxEm)))
            let target = total / Double(n)
            let inf = 1e18
            var dp = [[Double]](repeating: [Double](repeating: inf, count: len + 1), count: n + 1)
            var prv = [[Int]](repeating: [Int](repeating: 0, count: len + 1), count: n + 1)
            dp[0][0] = 0
            for i in 1...n {
                for k in 1...len {
                    let jHi = k - (n - i) - 1
                    if jHi < i - 1 { continue }
                    for j in (i - 1)...jHi {
                        if dp[i - 1][j] >= inf { continue }
                        let w = pre[k] - pre[j]
                        if w > maxEm + 0.8 { continue }
                        let diff = w - target
                        let cost = dp[i - 1][j] + diff * diff + (i < n ? subBreakPenalty(ch, k) : 0)
                        if cost < dp[i][k] { dp[i][k] = cost; prv[i][k] = j }
                    }
                }
            }
            if dp[n][len] >= inf {
                var start = 0
                while start < len {
                    var end = start
                    var w = 0.0
                    while end < len && (w + subCharWidth(ch[end]) <= maxEm || end == start) { w += subCharWidth(ch[end]); end += 1 }
                    let seg = String(ch[start..<end]).trimmingCharacters(in: .whitespaces)
                    if !seg.isEmpty { out.append(seg) }
                    start = end
                }
            } else {
                var cuts = [Int](repeating: 0, count: n + 1)
                var cur = len
                for i in stride(from: n, through: 1, by: -1) { cuts[i] = cur; cur = prv[i][cur] }
                cuts[0] = 0
                for i in 1...n {
                    let seg = String(ch[cuts[i - 1]..<cuts[i]]).trimmingCharacters(in: .whitespaces)
                    if !seg.isEmpty { out.append(seg) }
                }
            }
        }
        return out.joined(separator: "\n")
    }

    private static func subCharWidth(_ ch: Character) -> Double {
        guard let scalar = ch.unicodeScalars.first else { return 1.0 }
        if scalar.value <= 0x7F {
            if ch == " " { return 0.32 }
            let v = scalar.value
            let alnum = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
            return alnum ? 0.58 : 0.42
        }
        return 1.0
    }

    private static func subVisWidth(_ s: String) -> Double {
        var w = 0.0
        for ch in s { w += subCharWidth(ch) }
        return w
    }

    /// 匹配字幕渲染时去掉标点符号：中文标点直接删（不插空格），英文句读替换为空格；
    /// 保留撇号/连字符以免 don't、well-known 被拆开。用 NSRegularExpression 兼容 iOS 15。
    private static let subCjkPunct: NSRegularExpression = {
        try! NSRegularExpression(pattern: "[，。、！？：；“”‘’「」『』《》〈〉（）【】〔〕…—·～　]", options: [])
    }()
    private static let subAsciiPunct: NSRegularExpression = {
        try! NSRegularExpression(pattern: "[,.;:!?()\\[\\]<>/\"|@#$%^&*_+=`~]", options: [])
    }()
    private static let subMultiSpace: NSRegularExpression = {
        try! NSRegularExpression(pattern: "[ \\t]{2,}", options: [])
    }()
    static func stripPunctuation(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        func rep(_ re: NSRegularExpression, _ to: String, _ src: String) -> String {
            re.stringByReplacingMatches(in: src, options: [],
                range: NSRange(location: 0, length: (src as NSString).length), withTemplate: to)
        }
        var t = rep(subCjkPunct, "", s)
        t = rep(subAsciiPunct, " ", t)
        t = rep(subMultiSpace, " ", t)
        return t.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 网络

    private static func headers(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": Net.biliUA,
            "Referer": Net.biliReferer
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    static func fetchTracks(bvid: String, cid: Int64, cookie: String) -> [SubtitleTrack] {
        let url = "https://api.bilibili.com/x/player/v2?bvid=\(bvid)&cid=\(cid)"
        guard let j = Net.json(url, headers: headers(cookie: cookie)),
              (j["code"] as? Int ?? -1) == 0,
              let data = j["data"] as? [String: Any],
              let sub = data["subtitle"] as? [String: Any],
              let arr = sub["subtitles"] as? [[String: Any]] else { return [] }
        var out: [SubtitleTrack] = []
        for it in arr {
            let lan = it["lan"] as? String ?? ""
            let doc = it["lan_doc"] as? String ?? lan
            var u = it["subtitle_url"] as? String ?? ""
            if u.isEmpty { continue }
            if u.hasPrefix("//") { u = "https:" + u }
            if !u.hasPrefix("http") { continue }
            if !out.contains(where: { $0.lan == lan }) {
                out.append(SubtitleTrack(lan: lan, lanDoc: doc, url: u))
            }
        }
        return out
    }

    static func fetchCues(url: String) -> [SubtitleCue] {
        let r = Net.request(url, headers: ["User-Agent": Net.biliUA, "Referer": Net.biliReferer])
        guard r.ok, let d = r.body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let body = obj["body"] as? [[String: Any]] else { return [] }
        var out: [SubtitleCue] = []
        for it in body {
            let from = (it["from"] as? NSNumber)?.doubleValue ?? 0
            let to = (it["to"] as? NSNumber)?.doubleValue ?? 0
            let content = it["content"] as? String ?? ""
            if content.isEmpty || to <= from { continue }
            out.append(SubtitleCue(from: from, to: to, content: content))
        }
        out.sort { $0.from < $1.from }
        return out
    }
}
