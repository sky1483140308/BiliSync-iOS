import Foundation

/**
 * OpenSubtitles.com REST API v1：夸克 PGS 位图字幕片的在线中文字幕自动匹配。
 * 只用 Api-Key + User-Agent，搜索与下载都无需登录 token；无 key / 无结果静默跳过，不影响播放。
 * 直连可用（无需梯子），对齐 PC 端 BiliSourceService / 安卓 OpenSubtitles：
 * 有同目录 .nfo 的 IMDb ID 时按 imdb_id 精确锁定影片（排除同名/系列/串片），否则回退片名模糊搜；
 * 严格简中优先，下载后核对字幕末条时间轴与视频时长（挡掉删减/加长版错配）。
 */
enum OpenSubtitlesService {
    private static let base = "https://api.opensubtitles.com/api/v1"
    private static let ua = "BiliSync/1.0 (OpenSubtitles subtitle lookup)"

    struct Item {
        var fileId: Int
        var language: String
        var release: String
        var downloadCount: Int = 0
        var score: Int = 0
        var subEnd: Double = 0

        var isSimplified: Bool { language.lowercased() == "zh-cn" }
        var isTraditional: Bool { language.lowercased() == "zh-tw" }
        var langTag: String {
            if isSimplified { return "[简中]" }
            if isTraditional { return "[繁中]" }
            return "[\(language)]"
        }
    }

    static func headers(_ key: String) -> [String: String] {
        ["Api-Key": key, "User-Agent": ua, "Accept": "application/json"]
    }

    /** 设置页「测试」按钮：一次轻量搜索验证 Api-Key 是否有效 */
    static func test(_ key: String) -> (Bool, String) {
        if key.trimmingCharacters(in: .whitespaces).isEmpty { return (false, "请先填写 Api-Key") }
        let r = Net.request("\(base)/subtitles?query=test&languages=zh-CN&limit=1", headers: headers(key), timeout: 12)
        if r.ok { return (true, "Api-Key 有效") }
        if r.code == 403 { return (false, "Api-Key 无效或 UA 被拒 (403)") }
        return (false, "HTTP \(r.code)")
    }

    /** 从文件名提取用于搜索的片名主干（去扩展名与技术参数，保留片名与年份） */
    static func queryOf(_ fileName: String) -> String {
        var s = (fileName as NSString).deletingPathExtension
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "&", with: " ")
        let tech = "\\b(2160p|1080p|720p|480p|4k|2k|bluray|blu-ray|webrip|web-dl|hdr10?\\+?|dovi|dv|hevc|x265|x264|h265|h264|10bit|truehd|ddp?5[.1]|atmos|remux|repack|proper|extended|theatrical|cd\\d|disc\\d|sample|mkv|mp4|ts|avi)\\b"
        s = s.replacingOccurrences(of: tech, with: " ", options: .regularExpression, range: NSRange(s.startIndex..., in: s))
        s = s.replacingOccurrences(of: "[\\(\\)\\[\\]\\{\\}\\-]+", with: " ", options: .regularExpression, range: NSRange(s.startIndex..., in: s))
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression, range: NSRange(s.startIndex..., in: s))
            .trimmingCharacters(in: .whitespaces)
        return s.count > 90 ? String(s.prefix(90)).trimmingCharacters(in: .whitespaces) : s
    }

    static func yearOf(_ fileName: String) -> Int? {
        guard let rx = try? NSRegularExpression(pattern: "\\b(19\\d{2}|20\\d{2})\\b"),
              let m = rx.firstMatch(in: fileName, range: NSRange(fileName.startIndex..., in: fileName)),
              let r = Range(m.range(at: 1), in: fileName),
              let y = Int(String(fileName[r])) else { return nil }
        return (1900...2099).contains(y) ? y : nil
    }

    /// 搜索中文字幕候选。有 imdbId（来自 .nfo）时按 imdb_id 精确查，否则按片名模糊搜。
    /// 排序严格简中优先（zh-CN +100 > zh-TW +50 > 其他），再按片名 token / 年份 / 下载量加权。
    static func search(key: String, title: String, year: Int? = nil, imdbId: String = "") -> [Item] {
        let key = key.trimmingCharacters(in: .whitespaces)
        if key.isEmpty { return [] }
        let query = queryOf(title)
        let imdb = imdbId.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
        if imdb.count < 5 && query.count < 2 { return [] }
        var url: String
        if imdb.count >= 5 {
            url = "\(base)/subtitles?imdb_id=\(imdb)&languages=zh-cn,zh-tw,zh&limit=40"
        } else {
            let enc = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
            url = "\(base)/subtitles?query=\(enc)&languages=zh-cn,zh-tw,zh&limit=40"
            if let y = year, y > 1900 { url += "&year=\(y)" }
        }
        let r = Net.request(url, headers: headers(key), timeout: 20)
        guard r.ok,
              let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
              let arr = json["data"] as? [[String: Any]] else { return [] }
        let qLow = query.lowercased()
        var out: [Item] = []
        for e in arr {
            guard let a = e["attributes"] as? [String: Any],
                  let lang = a["language"] as? String,
                  let release = a["release"] as? String,
                  let files = a["files"] as? [[String: Any]],
                  let fileId = files.compactMap({ $0["file_id"] as? Int }).first else { continue }
            let dl = (a["download_count"] as? Int) ?? 0
            var score = lang.lowercased() == "zh-cn" ? 100 : (lang.lowercased() == "zh-tw" ? 50 : 20)
            let relLow = release.lowercased()
            for tok in qLow.split(separator: " ") where tok.count >= 3 {
                if relLow.contains(tok) { score += 6 }
            }
            if let y = year, y > 1900, release.contains(String(y)) { score += 10 }
            score += min(20, dl / 500)
            out.append(Item(fileId: fileId, language: lang, release: release, downloadCount: dl, score: score))
        }
        return Array(out.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.downloadCount > $1.downloadCount
        }.prefix(12))
    }

    /// 下载字幕到缓存目录（POST /download → 临时 link → GET .srt），返回本地文件
    static func download(key: String, fileId: Int, cacheDir: URL) -> URL? {
        let key = key.trimmingCharacters(in: .whitespaces)
        if key.isEmpty { return nil }
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let path = cacheDir.appendingPathComponent("os_\(fileId).srt")
        if let d = try? Data(contentsOf: path), d.count > 32 { return path }
        let body = "{\"file_id\":\(fileId),\"sub_format\":\"srt\"}".data(using: .utf8)
        let r = Net.request("\(base)/download", method: "POST", headers: headers(key), body: body, timeout: 20)
        guard r.ok,
              let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
              let link = json["link"] as? String, let u = URL(string: link) else { return nil }
        let dl = Net.request(u.absoluteString, headers: ["User-Agent": ua], timeout: 20)
        guard dl.ok, dl.data.count > 32 else { return nil }
        try? dl.data.write(to: path)
        return path
    }

    /// 解析字幕末条结束秒数，用于与视频/nfo 时长比对，挡掉版本错配
    static func lastEndSec(_ text: String) -> Double {
        let pattern = "(\\d{2}):(\\d{2}):(\\d{2})[,.](\\d{3})\\s*-->\\s*(\\d{2}):(\\d{2}):(\\d{2})[,.](\\d{3})"
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return 0 }
        var end = 0.0
        for m in rx.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            func g(_ i: Int) -> Double? {
                guard let r = Range(m.range(at: i), in: text) else { return nil }
                return Double(String(text[r]))
            }
            if let h = g(4), let mi = g(5), let s = g(6), let ms = g(7) {
                let v = h * 3600 + mi * 60 + s + ms / 1000.0
                if v > end { end = v }
            }
        }
        return end
    }

    /// 时长一致性判定：允许片尾演职员表短最多 15 分钟，不允许超出片尾 60 秒
    static func durationOk(_ subEnd: Double, _ targetSec: Int) -> Bool {
        subEnd > 0 && targetSec > 0 && subEnd <= Double(targetSec) + 60 && Double(targetSec) - subEnd <= 900
    }
}
