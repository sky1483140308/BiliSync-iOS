import Foundation

/**
 * 字幕：读取 B 站字幕轨（CC / AI 字幕）并在播放器内用 SwiftUI 叠加渲染。
 * 采用与主流播放器一致的成熟方案：字幕列表来自 player/v2 接口，body 为带 from/to 的 JSON 时间轴，
 * 由本机按当前播放进度匹配渲染（不依赖 VLC 字幕轨，在 iDroid / 真机上表现一致）。
 */
final class SubtitleStore: ObservableObject {
    static let shared = SubtitleStore()
    @Published var tracks: [SubtitleTrack] = []
    @Published var cues: [SubtitleCue] = []
    @Published var selectedLan: String = UserDefaults.standard.string(forKey: "bilisync_subtitle_lan") ?? ""
    @Published var loading: Bool = false
    @Published var statusText: String = ""

    private var currentKey: String = ""
    private var cueCache: [String: [SubtitleCue]] = [:]
    private let prefKey = "bilisync_subtitle_lan"

    private init() {}

    func clear() {
        currentKey = ""
        tracks = []
        cues = []
        statusText = ""
    }

    /// 视频/分P 变化时调用：拉取该视频的字幕轨列表，若已记住语言则自动应用
    func load(bvid: String, cid: Int64, cookie: String) {
        let key = "\(bvid)|\(cid)"
        if key == currentKey { return }
        currentKey = key
        tracks = []
        cues = []
        statusText = ""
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

    func select(_ lan: String) {
        selectedLan = lan
        UserDefaults.standard.set(lan, forKey: prefKey)
        guard !lan.isEmpty else { cues = []; return }
        if let t = tracks.first(where: { $0.lan == lan }) { applyTrack(t) } else { cues = [] }
    }

    private func applyTrack(_ t: SubtitleTrack) {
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
        return lines.joined(separator: "\n")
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
