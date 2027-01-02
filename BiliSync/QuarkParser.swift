import Foundation
import UIKit

/**
 * 夸克网盘「我的网盘」解析：登录态 Cookie 列目录 + 取会员 HLS 直链。
 * - 列目录：GET  https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc&pdir_fid=<fid>&_page=1&_size=50
 * - 会员播放：POST https://drive-pc.quark.cn/1/clouddrive/file/v2/play?pr=ucpro&fr=pc
 *   → SVIP 转码 HLS（m3u8，H.264，满速，这才是会员权益真正生效的线路）
 * - 一律 v2/play 转码 faststart MP4（秒开），不再回退网络原文件直链
 */
enum QuarkParser {
    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.20.0 Chrome/112.0.0.0 Safari/537.36 Channel/pckk_other_ch"
    static let referer = "https://pan.quark.cn/"
    private static let base = "https://drive-pc.quark.cn/1/clouddrive/file"
    private static let videoExts = Set(["mp4", "mkv", "avi", "mov", "flv", "webm", "m4v", "ts", "wmv", "rmvb", "mpg", "mpeg"])
    private static let subExts = Set(["srt", "ass", "ssa", "vtt"])
    private static let imageExts = Set(["jpg", "jpeg", "png", "webp"])
    private static let nfoExts = Set(["nfo"])

    struct QuarkFile {
        var fid: String
        var name: String
        var size: Int64
        var isDir: Bool
        var category: String = ""
        var shareFidToken: String = ""
        var isVideo: Bool {
            if isDir { return false }
            let ext = (name as NSString).pathExtension.lowercased()
            return category.lowercased() == "video" || videoExts.contains(ext)
        }
        var isSubtitle: Bool {
            if isDir { return false }
            return subExts.contains((name as NSString).pathExtension.lowercased())
        }
        var isImage: Bool {
            if isDir { return false }
            return imageExts.contains((name as NSString).pathExtension.lowercased())
        }
        var isNfo: Bool {
            if isDir { return false }
            return nfoExts.contains((name as NSString).pathExtension.lowercased())
        }
    }

    // MARK: - 封面解析（同目录刮削图 / NFO 线索，均为本地文件，不拉外网图床）

    /// 目录里挑封面：逐集精准（{片名}-poster / {片名}.jpg）> 目录级 poster/folder/cover/thumb > fanart
    static func coverFile(videoName: String?, files: [QuarkFile]) -> QuarkFile? {
        let imgs = files.filter { $0.isImage }
        guard !imgs.isEmpty else { return nil }
        func base(_ n: String) -> String { ((n as NSString).deletingPathExtension).lowercased() }
        let vBase = videoName.map { base($0) } ?? ""
        func score(_ f: QuarkFile) -> Int {
            let b = base(f.name)
            // 忽略刮削附带的语言/尺寸后缀变体：poster.zh.jpg / poster-default.jpg
            let stripped = b.replacingOccurrences(of: "-default", with: "")
            if !vBase.isEmpty {
                if b == vBase + "-poster" || b == vBase + "_poster" || b == vBase + ".poster" { return 100 }
                if b == vBase { return 95 }
                if b.hasPrefix(vBase + "-") || b.hasPrefix(vBase + "_") { return 80 }
            }
            switch stripped {
            case "poster", "folder", "cover", "thumb", "show", "movie": return 70
            case "fanart", "backdrop", "banner", "landscape": return 40
            default: return stripped.contains("poster") ? 60 : 0
            }
        }
        return imgs.map { ($0, score($0)) }.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    /// NFO（Kodi / Emby / Jellyfin 刮削）里的 <thumb>/<poster>/<fanart> 文本可能是
    /// 同目录文件名，也可能是外网图床 URL。只认本目录里真实存在的图片文件，外网 URL 直接跳过
    /// （国内常被墙 + 额外流量，宁缺毋滥交给生成式封面兜底）。
    static func coverFileFromNfo(_ text: String, files: [QuarkFile]) -> QuarkFile? {
        let imgs = files.filter { $0.isImage }
        guard !text.isEmpty, !imgs.isEmpty else { return nil }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var candidates: [String] = []
        for tag in ["thumb", "poster", "fanart"] {
            guard let re = try? NSRegularExpression(pattern: "<\(tag)[^>]*>([^<]+)</\(tag)>",
                                                    options: [.caseInsensitive]) else { continue }
            for m in re.matches(in: text, range: full) where m.numberOfRanges > 1 {
                let v = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { candidates.append(v) }
            }
        }
        for raw in candidates {
            let low = raw.lowercased()
            if low.hasPrefix("http://") || low.hasPrefix("https://") { continue }
            let name = (raw as NSString).lastPathComponent
            if let hit = imgs.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return hit }
        }
        return nil
    }

    /// 解析目录封面的完整入口：先本地刮削图；没有再读 NFO（最多 2 个）找本地图引用。返回图片文件 fid
    static func resolveCoverFid(cookie: String, videoName: String?, files: [QuarkFile]) -> String? {
        if let hit = coverFile(videoName: videoName, files: files) { return hit.fid }
        let nfos = files.filter { $0.isNfo }.sorted { $0.name.lowercased() < $1.name.lowercased() }
        for n in nfos.prefix(2) {
            if let txt = try? fetchSubtitleText(cookie: cookie, fid: n.fid),
               let hit = coverFileFromNfo(txt, files: files) { return hit.fid }
        }
        return nil
    }

    /// 下载并缓存封面图到 Documents/quark_covers/<imageFid>.jpg（缩到 448px 宽、JPEG 0.8）。
    /// 返回本地路径；失败返回 nil（调用方走生成式封面兜底），下次选片会再试。
    static func cachedCoverPath(cookie: String, imageFid: String) -> String? {
        guard !imageFid.isEmpty else { return nil }
        let path = LocalStore.quarkCoverDir.appendingPathComponent("\(imageFid).jpg").path
        if FileManager.default.fileExists(atPath: path) { return path }
        let ck = cleanCookie(cookie).isEmpty ? cleanCookie(LocalStore.shared.quarkCookie) : cleanCookie(cookie)
        guard !ck.isEmpty else { return nil }
        do {
            let dl = try downloadRaw(ck, fid: imageFid)
            let r = Net.request(dl.url, headers: baseHeaders(dl.cookie), timeout: 25)
            guard r.ok, !r.data.isEmpty, let img = UIImage(data: r.data) else { return nil }
            // 2x 目标宽：卡片 224pt → 448px，Retina 下也清晰
            let targetW: CGFloat = 448
            let w = min(targetW, max(1, img.size.width))
            let h = w * img.size.height / max(1, img.size.width)
            let fmt = UIGraphicsImageRendererFormat.default()
            fmt.scale = 1
            fmt.opaque = true
            let out = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { _ in
                img.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            guard let data = out.jpegData(compressionQuality: 0.8) else { return nil }
            try data.write(to: URL(fileURLWithPath: path), options: Data.WritingOptions.atomic)
            pruneCoverCache()
            return path
        } catch {
            return nil
        }
    }

    /// 缓存容量控制：超过 200 张删最旧的
    private static func pruneCoverCache() {
        let fm = FileManager.default
        let dir = LocalStore.quarkCoverDir
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]),
              items.count > 200 else { return }
        let sorted = items.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        for f in sorted.prefix(items.count - 200) { try? fm.removeItem(at: f) }
    }

    // MARK: - 同目录外挂字幕匹配

    /// 同目录字幕匹配：同集号（S01E03）优先，其次同名片源/前缀包含，最后单视频单字幕兜底。
    /// 返回按匹配度与中文优先排序的候选列表。
    static func matchSubtitles(videoName: String, files: [QuarkFile]) -> [QuarkFile] {
        let subs = files.filter { $0.isSubtitle }
        if subs.isEmpty { return [] }
        let vBase = (videoName as NSString).deletingPathExtension
        let vEp = episodeKey(videoName)
        let vNorm = normName(vBase)
        func score(_ s: QuarkFile) -> Int {
            let sBase = (s.name as NSString).deletingPathExtension
            if sBase.lowercased() == vBase.lowercased() { return 100 }
            if let a = vEp, let b = episodeKey(s.name), a == b { return 90 }
            let sNorm = normName(sBase)
            if !vNorm.isEmpty, !sNorm.isEmpty, min(vNorm.count, sNorm.count) >= 4,
               sNorm.hasPrefix(vNorm) || vNorm.hasPrefix(sNorm) { return 70 }
            return 0
        }
        let scored = subs.map { ($0, score($0)) }.filter { $0.1 > 0 }
        if scored.isEmpty {
            let vids = files.filter { $0.isVideo }.count
            if vids == 1 && subs.count == 1 { return subs }
            return []
        }
        let sorted = scored.sorted { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            let ra = chineseRank(a.0.name), rb = chineseRank(b.0.name)
            if ra != rb { return ra < rb }
            return a.0.name < b.0.name
        }
        return sorted.map { $0.0 }
    }

    // MARK: - 分 P（Emby 命名：S01E01.2023.1080p.BluRay.x264-ZeroTV.mkv）

    /// 正片体积门槛：夸克目录常混 .nfo/.jpg/.srt 刮削产物与广告碎片，低于 20MB 不当正片
    static let minEpisodeBytes: Int64 = 20 * 1024 * 1024

    /// 分 P 列表用的集数标签（S01E01）；识别不到返回 nil
    static func episodeLabel(_ name: String) -> String? {
        guard let m = regexFirst(#"(?i)(s\d{1,2}[ ._-]*e\d{1,3})"#, name) else { return nil }
        return m[1].uppercased().replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "_", with: "-")
    }

    /// 目录是否构成「整季剧集」：至少 2 个能解析出集数的视频 → 返回按集数升序的列表。
    /// 顺序必须由本地决定：列目录接口用的是 `_sort=file_type:asc,updated_at:desc`，
    /// 而整季一次性转存进来的文件 updated_at 完全相同（实测 E01…E08 同为 10:58），
    /// 同值时夸克返回顺序没有稳定保证，直接照接口顺序生成分 P 会乱序。
    static func seriesEpisodes(from all: [QuarkFile]) -> [QuarkFile] {
        var keyed: [(QuarkFile, String)] = []
        for f in all where f.isVideo && f.size >= minEpisodeBytes {
            if let k = episodeKey(f.name) { keyed.append((f, k)) }
        }
        guard keyed.count >= 2 else { return [] }
        keyed.sort { $0.1 < $1.1 }
        return keyed.map { $0.0 }
    }

    /// 剧集/电影标题：从目录名剥掉 Emby 的元数据尾巴（[2023] / {tmdbid-123} / (2009)）
    static func seriesTitle(fromDir name: String) -> String {
        var out = name
        if let re = try? NSRegularExpression(pattern: #"[{[(][^)}\]]*[})]"#) {
            let ns = out as NSString
            out = re.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
        }
        out = out.replacingOccurrences(of: #"\s*[ ._\-]+(19|20)\d{2}\s*$"#, with: "",
                                       options: .regularExpression)
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " ._-"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? name : out
    }

    private static func episodeKey(_ name: String) -> String? {
        if let m = regexFirst(#"(?i)s(\d{1,2})[ ._-]*e(\d{1,3})"#, name),
           let s = Int(m[1]), let e = Int(m[2]) {
            return String(format: "s%02de%03d", s, e)
        }
        if let m = regexFirst(#"第\s*(\d{1,3})\s*[集话期]"#, name), let e = Int(m[1]) {
            return String(format: "e%03d", e)
        }
        if let m = regexFirst(#"(?i)(?:^|[^a-z0-9])ep?(\d{1,3})(?:[^a-z0-9]|$)"#, name), let e = Int(m[1]) {
            return String(format: "e%03d", e)
        }
        return nil
    }

    private static func regexFirst(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var out: [String] = []
        for i in 0..<m.numberOfRanges {
            let r = m.range(at: i)
            out.append(r.location == NSNotFound ? "" : ns.substring(with: r))
        }
        return out
    }

    private static func normName(_ s: String) -> String {
        return String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static func chineseRank(_ name: String) -> Int {
        let l = name.lowercased()
        if l.contains("zh") || l.contains("chi") || l.contains("chs") || l.contains("cht") ||
            name.contains("中") || name.contains("简") || name.contains("繁") { return 0 }
        return 1
    }

    /// 取夸克网盘内某个文本字幕文件内容：download 接口拿直链后带 Cookie 下载，按字节自动识别编码
    static func fetchSubtitleText(cookie: String, fid: String) throws -> String {
        let effective = cleanCookie(cookie).isEmpty ? cleanCookie(LocalStore.shared.quarkCookie) : cleanCookie(cookie)
        let ck = effective
        if ck.isEmpty { throw NSError(domain: "Quark", code: 1, userInfo: [NSLocalizedDescriptionKey: "缺少夸克 Cookie，无法下载外挂字幕"]) }
        let dl = try downloadRaw(ck, fid: fid)
        let r = Net.request(dl.url, headers: baseHeaders(dl.cookie), timeout: 25)
        guard r.ok, !r.data.isEmpty else {
            throw NSError(domain: "Quark", code: 7, userInfo: [NSLocalizedDescriptionKey: "下载外挂字幕失败 HTTP \(r.code)"])
        }
        return SubtitleParser.decode(r.data)
    }

    struct FolderResult {
        var files: [QuarkFile]
        var page: Int
        var hasMore: Bool
        var total: Int = -1
    }

    struct PlayLink {
        var url: String
        var durationSec: Int = 0
        var resolution: String = ""
        var isHls: Bool = false
        /// 本次取链实际可用的 Cookie（在原 Cookie 基础上合并 v2/play 的 Set-Cookie 下发的 Video-Auth 等播放鉴权字段）
        var cookie: String = ""
    }

    /// 同目录 .nfo 刮削元数据，用于 OpenSubtitles 按 IMDb ID 精确匹配影片与时长校验
    struct NfoInfo {
        var imdbId: String = ""
        var durationSec: Int = 0
        var year: Int = 0
    }

    /// 夸克播放 CDN（video-play-h-zb.drive.quark.cn）除登录态外强制校验 `Video-Auth`，
    /// 该字段是 POST /v2/play 时由服务端通过 Set-Cookie 动态下发的（不在浏览器复制的 Cookie 里，
    /// 也不在扫码登录的 account/info 里）。缺失时播放 m3u8 一律 HTTP 412（X-Auth-Msg: 005）。
    /// 因此取链时必须收集 Set-Cookie 里的 Video-Auth / __puus 并合并进下发给播放器与房间成员的 Cookie。
    static func cookieWithPlayAuth(_ base: String, from resp: Net.Resp) -> String {
        var parts: [String: String] = [:]
        for seg in base.split(separator: ";") {
            let kv = seg.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = kv[0].trimmingCharacters(in: .whitespaces)
                let v = kv[1].trimmingCharacters(in: .whitespaces)
                if !k.isEmpty { parts[k] = v }
            }
        }
        for h in resp.headers("Set-Cookie") {
            // URLSession 可能把多条 Set-Cookie 合并成逗号分隔的一个字符串
            for seg in h.components(separatedBy: ",") {
                let first = seg.components(separatedBy: ";").first ?? ""
                if let idx = first.firstIndex(of: "=") {
                    let k = String(first[..<idx]).trimmingCharacters(in: .whitespaces)
                    let v = String(first[first.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                    if k == "Video-Auth" || k == "__puus" { parts[k] = v }
                }
            }
        }
        return parts.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    static func hasLoginFields(_ ck: String) -> Bool {
        ck.contains("__pus=") || ck.contains("__puus=")
    }

    static func cleanCookie(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\u{0000}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("{"), let d = s.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            let v = obj["cookie"] ?? obj["Cookie"] ?? obj["COOKIE"]
            if let str = v as? String { s = str.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        for p in ["Cookie:", "cookie:", "COOKIE:"] {
            if s.hasPrefix(p) { s.removeFirst(p.count) }
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"';{}"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: ";")).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func baseHeaders(_ ck: String) -> [String: String] {
        ["Cookie": ck, "User-Agent": ua, "Referer": referer, "Origin": "https://pan.quark.cn"]
    }

    static func listFolder(_ cookie: String, pdirFid: String = "0", page: Int = 1, size: Int = 50) throws -> FolderResult {
        let ck = cleanCookie(cookie)
        if ck.isEmpty { throw NSError(domain: "Quark", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先填写夸克网盘 Cookie"]) }
        if !hasLoginFields(ck) {
            throw NSError(domain: "Quark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cookie 缺少登录态字段 __pus / __puus：请从 pan.quark.cn 的请求头完整复制 Cookie 值（只复制冒号后的内容，不要带 Cookie: 前缀或引号）"])
        }
        let url = "\(base)/sort?pr=ucpro&fr=pc&pdir_fid=\(pdirFid)&_page=\(page)&_size=\(size)&_sort=file_type:asc,updated_at:desc&_fetch_total=1"
        let r = Net.request(url, headers: baseHeaders(ck))
        guard let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else {
            throw NSError(domain: "Quark", code: 3, userInfo: [NSLocalizedDescriptionKey: "夸克接口 HTTP \(r.code)：\(r.body.prefix(160))"])
        }
        try ensureOk(json, "列目录", httpCode: r.code, body: r.body)
        guard let data = json["data"] as? [String: Any], let arr = data["list"] as? [[String: Any]] else {
            throw NSError(domain: "Quark", code: 4, userInfo: [NSLocalizedDescriptionKey: "夸克返回缺少文件列表"])
        }
        var files: [QuarkFile] = []
        for o in arr {
            guard let fid = o["fid"] as? String, let name = o["file_name"] as? String else { continue }
            let isDir = (o["dir"] as? Bool) ?? false
            let sizeB = (o["size"] as? NSNumber)?.int64Value ?? 0
            let cat = o["category"] as? String ?? ""
            let token = o["share_fid_token"] as? String ?? ""
            files.append(QuarkFile(fid: fid, name: name, size: sizeB, isDir: isDir, category: cat, shareFidToken: token))
        }
        // 夸克的分页元信息在顶层 metadata（_total），部分接口放在 data.metadata.total
        let topMeta = json["metadata"] as? [String: Any]
        let dataMeta = data["metadata"] as? [String: Any]
        var total = -1
        if let t = topMeta?["_total"] as? Int { total = t }
        else if let t = dataMeta?["total"] as? Int { total = t }
        let hasMore = total >= 0 ? page * size < total : files.count >= size
        return FolderResult(files: files, page: page, hasMore: hasMore, total: total)
    }

    /// 全盘搜索文件（夸克网页搜索接口，走账号 Cookie，跨所有目录按文件名搜）。
    /// 实测参数：GET /1/clouddrive/file/search?pr=ucpro&fr=pc&q=<词>&_page=1&_size=50&_fetch_total=1&_sort=...&_is_hl=1
    /// 注意搜索词参数名是 q（query/keyword 会被忽略而返回全盘列表）；category 为数字 1=视频/4=其他/0=目录。
    static func search(_ cookie: String, query: String, page: Int = 1, size: Int = 50) throws -> FolderResult {
        let ck = cleanCookie(cookie)
        if ck.isEmpty { throw NSError(domain: "Quark", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先填写夸克网盘 Cookie"]) }
        if !hasLoginFields(ck) {
            throw NSError(domain: "Quark", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cookie 缺少登录态字段 __pus / __puus：请从 pan.quark.cn 的请求头完整复制 Cookie 值"])
        }
        let kw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if kw.isEmpty { return FolderResult(files: [], page: 1, hasMore: false, total: 0) }
        let q = kw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? kw
        let url = "\(base)/search?pr=ucpro&fr=pc&q=\(q)&_page=\(page)&_size=\(size)&_fetch_total=1&_sort=file_type:asc,updated_at:desc&_is_hl=1"
        let r = Net.request(url, headers: baseHeaders(ck))
        guard let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else {
            throw NSError(domain: "Quark", code: 3, userInfo: [NSLocalizedDescriptionKey: "夸克接口 HTTP \(r.code)：\(r.body.prefix(160))"])
        }
        try ensureOk(json, "搜索", httpCode: r.code, body: r.body)
        let data = json["data"] as? [String: Any]
        let arr = data?["list"] as? [[String: Any]] ?? []
        var files: [QuarkFile] = []
        for o in arr {
            guard let fid = o["fid"] as? String, let name = o["file_name"] as? String else { continue }
            let isDir = (o["dir"] as? Bool) ?? false
            let sizeB = (o["size"] as? NSNumber)?.int64Value ?? 0
            // 列目录 category 是字符串（"video"），搜索接口是数字（1=视频，4=其他，0=目录）
            let catNum = o["category"] as? NSNumber
            let cat: String = {
                if let s = o["category"] as? String { return s }
                if let n = catNum { return n.intValue == 1 ? "video" : String(n.intValue) }
                return ""
            }()
            let token = o["share_fid_token"] as? String ?? ""
            files.append(QuarkFile(fid: fid, name: name, size: sizeB, isDir: isDir, category: cat, shareFidToken: token))
        }
        let total = (json["metadata"] as? [String: Any])?["_total"] as? Int ?? -1
        let hasMore = total >= 0 ? page * size < total : files.count >= size
        return FolderResult(files: files, page: page, hasMore: hasMore, total: total)
    }

    /// 自动翻完所有页再返回（夸克目录常混大量 .nfo/.json 刮削文件，
    /// 只取第一页 50 条会被这类文件占满 → 视频一个都看不到，例如「孟菲斯美女号」「穿越极致美洲」）。
    static func listAllFolder(_ cookie: String, pdirFid: String = "0",
                              pageSize: Int = 200, maxPages: Int = 30) throws -> FolderResult {
        var all: [QuarkFile] = []
        var page = 1
        var total = -1
        while page <= maxPages {
            let r = try listFolder(cookie, pdirFid: pdirFid, page: page, size: pageSize)
            total = r.total
            all.append(contentsOf: r.files)
            if r.files.isEmpty { break }
            if total >= 0 {
                if all.count >= total { break }
            } else if r.files.count < pageSize {
                break
            }
            page += 1
        }
        return FolderResult(files: all, page: 1, hasMore: false, total: total)
    }

    static func checkCookie(_ cookie: String) throws -> FolderResult {
        try listFolder(cookie, pdirFid: "0", page: 1, size: 30)
    }

    /// quark 档位键 → 展示标签（4k 即原片级；super=1080、high=720、normal=480、low=360）
    static func resolutionLabel(_ r: String) -> String {
        switch r.lowercased() {
        case "4k", "2160p": return "4K"
        case "2k": return "2K"
        case "super": return "1080P"
        case "high": return "720P"
        case "normal", "medium": return "480P"
        case "low": return "360P"
        case "raw", "": return "转码"
        default: return r.uppercased()
        }
    }

    /// 列出该文件在夸克侧「已转码就绪」的档位，供播放页画质面板使用（不是假菜单，点了就能取到链）。
    /// 一律 v2/play 转码 faststart MP4（秒开），不再附 raw 原文件直链（会拖垮房间同步）。
    static func playOptions(_ cookie: String, fid: String) throws -> [(prefer: String, label: String)] {
        let ck = cleanCookie(cookie)
        if ck.isEmpty { throw NSError(domain: "Quark", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先填写夸克 Cookie"]) }
        let r = Net.postJSON("\(base)/v2/play?pr=ucpro&fr=pc", obj: [
            "fid": fid,
            "resolutions": "normal,low,high,super,2k,4k",
            "supports": "fmp4,m3u8"
        ], headers: baseHeaders(ck))
        guard let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else {
            throw NSError(domain: "Quark", code: 3, userInfo: [NSLocalizedDescriptionKey: "夸克画质接口 HTTP \(r.code)"])
        }
        try ensureOk(json, "夸克画质", httpCode: r.code, body: r.body)
        let data = json["data"] as? [String: Any]
        let list = (data?["video_list"] as? [[String: Any]]) ?? []
        let ready = list.filter { ($0["trans_status"] as? String) == "success" }
                        .compactMap { $0["resolution"] as? String }
        let rank = ["4k": 0, "2k": 1, "super": 2, "high": 3, "normal": 4, "low": 5]
        var seen = Set<String>(); var out: [(String, String)] = []
        let ordered = ready.sorted { (rank[$0.lowercased()] ?? 9) < (rank[$1.lowercased()] ?? 9) }
        for k in ordered where !k.isEmpty && !seen.contains(k.lowercased()) && k.lowercased() != "raw" {
            seen.insert(k.lowercased()); out.append((k.lowercased(), resolutionLabel(k)))
        }
        return out
    }

    /// 一律走 v2/play 转码 faststart MP4（秒开）；兼容旧 "raw" 回落最高可用转码档；无可用档明确报错，不回退网络原文件直链
    static func getDownloadUrl(_ cookie: String, fid: String, prefer: String = "auto") throws -> PlayLink {
        let ck = cleanCookie(cookie)
        if ck.isEmpty { throw NSError(domain: "Quark", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先填写夸克网盘 Cookie"]) }
        let want = prefer.lowercased() == "raw" ? "auto" : prefer
        if let link = try? tryV2Play(ck, fid: fid, prefer: want) { return link }
        throw NSError(domain: "Quark", code: 7, userInfo: [NSLocalizedDescriptionKey: "夸克暂无可用转码档（可能正在转码中），请稍后再试"])
    }

    /// 读视频同目录 .nfo 刮削元数据（imdbid / durationinseconds / year），供 OpenSubtitles 按 IMDb ID 精确匹配。
    /// file/info 取 pdir_fid → 列同目录筛 .nfo → fetchSubtitleText 下载文本 → 正则提标签。失败静默返回空。
    static func readNfo(_ cookie: String, fid: String) -> NfoInfo {
        let ck = cleanCookie(cookie)
        if ck.isEmpty || fid.isEmpty { return NfoInfo() }
        do {
            let info = Net.request("\(base)/info?pr=ucpro&fr=pc&fid=\(fid)", headers: baseHeaders(ck))
            guard let json = try? JSONSerialization.jsonObject(with: info.data) as? [String: Any],
                  let pdir = (json["data"] as? [String: Any])?["pdir_fid"] as? String, !pdir.isEmpty else {
                return NfoInfo()
            }
            let folder = try listFolder(ck, pdirFid: pdir, page: 1, size: 100)
            guard let nfo = folder.files.first(where: { $0.name.lowercased().hasSuffix(".nfo") }) else {
                return NfoInfo()
            }
            let text = try fetchSubtitleText(cookie: ck, fid: nfo.fid)
            func capture(_ pattern: String) -> String {
                guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      m.numberOfRanges > 1,
                      let r = Range(m.range(at: 1), in: text) else { return "" }
                return String(text[r])
            }
            let imdb = capture("<imdbid>\\s*(tt\\d+)\\s*</imdbid>")
            let dur = Int(capture("<durationinseconds>\\s*(\\d+)\\s*</durationinseconds>")) ?? 0
            let year = Int(capture("<(?:year|releasedate)>\\s*(\\d{4})")) ?? 0
            return NfoInfo(imdbId: imdb, durationSec: dur, year: year)
        } catch {
            return NfoInfo()
        }
    }

    /** 会员转码 HLS：POST /1/clouddrive/file/v2/play */
    private static func tryV2Play(_ ck: String, fid: String, prefer: String) throws -> PlayLink? {
        let url = "\(base)/v2/play?pr=ucpro&fr=pc"
        let r = Net.postJSON(url, obj: [
            "fid": fid,
            "resolutions": "normal,low,high,super,2k,4k",
            "supports": "fmp4,m3u8"
        ], headers: baseHeaders(ck))
        guard let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else { return nil }
        try ensureOk(json, "会员播放", httpCode: r.code, body: r.body)
        guard let data = json["data"] as? [String: Any], let list = data["video_list"] as? [[String: Any]] else { return nil }
        let candidates = list.filter { ($0["trans_status"] as? String) == "success" }
            .compactMap { item -> (String, [String: Any])? in
                guard let vi = item["video_info"] as? [String: Any], let u = vi["url"] as? String, !u.isEmpty else { return nil }
                return (item["resolution"] as? String ?? "", vi)
            }
        guard !candidates.isEmpty else { return nil }
        let order = prefer == "auto" ? ["4k", "2k", "super", "high", "normal", "low"]
                                     : [prefer, "4k", "2k", "super", "high", "normal", "low"]
        let chosen: (String, [String: Any]) = order.compactMap { r in candidates.first(where: { $0.0.lowercased() == r }) }.first ?? candidates[0]
        let dur = (chosen.1["duration"] as? NSNumber)?.intValue ?? 0
        let fullCookie = cookieWithPlayAuth(ck, from: r)
        return PlayLink(url: chosen.1["url"] as? String ?? "", durationSec: dur,
                        resolution: chosen.0, isHls: true, cookie: fullCookie)
    }

    /** 通用：download 接口取任意文件直链（封面图 / 外挂字幕 / .nfo 文本用，不参与视频播放） */
    private static func downloadRaw(_ ck: String, fid: String) throws -> PlayLink {
        let url = "\(base)/download?pr=ucpro&fr=pc"
        let r = Net.postJSON(url, obj: ["fids": [fid]], headers: baseHeaders(ck))
        guard let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else {
            throw NSError(domain: "Quark", code: 5, userInfo: [NSLocalizedDescriptionKey: "夸克返回空响应"])
        }
        try ensureOk(json, "取直链", httpCode: r.code, body: r.body)
        let first: [String: Any]?
        if let arr = json["data"] as? [[String: Any]] { first = arr.first }
        else if let obj = json["data"] as? [String: Any] { first = obj }
        else { first = nil }
        guard let dl = first?["download_url"] as? String, !dl.isEmpty else {
            throw NSError(domain: "Quark", code: 6, userInfo: [NSLocalizedDescriptionKey: "未取到下载直链（\(json["message"] as? String ?? "未知")）"])
        }
        return PlayLink(url: dl, durationSec: 0, resolution: "raw", isHls: false,
                        cookie: cookieWithPlayAuth(ck, from: r))
    }

    private static func ensureOk(_ root: [String: Any], _ action: String, httpCode: Int, body: String) throws {
        let status = root["status"] as? Int ?? -1
        let code = root["code"] as? Int ?? -1
        if status != 200 || code != 0 {
            let msg = root["message"] as? String ?? ""
            var hint = ""
            if httpCode == 500 && body.lowercased().contains("inner error") {
                hint = "（Cookie 格式不对或已过期：请确认是 pan.quark.cn 请求头里完整的一整段，含 __pus/__puus，不带 Cookie: 前缀、引号或花括号）"
            } else if httpCode == 401 {
                hint = "（Cookie 未登录或已失效，请重新获取）"
            } else if ckHint(msg) {
                hint = "（Cookie 可能已过期，请重新获取）"
            }
            throw NSError(domain: "Quark", code: code, userInfo: [NSLocalizedDescriptionKey: "\(action)失败(\(status)/\(code))：\(msg)\(hint)"])
        }
    }

    static func looksLikeCookieExpired(_ msg: String) -> Bool {
        ckHint(msg) || msg.contains("23018") || msg.lowercased().contains("inner error") ||
            msg.contains("403") || msg.lowercased().contains("unauthorized")
    }

    private static func ckHint(_ msg: String) -> Bool {
        let l = msg.lowercased()
        return msg.contains("登录") || l.contains("login") || l.contains("guest") ||
            l.contains("token") || msg.contains("401") || msg.contains("未授权") || msg.contains("失效")
    }

    /// 纯季/部目录：S01 / Season 02 / 第3季 / 第二部 —— 对搜片名没有帮助
    private static let seasonDirRx = try? NSRegularExpression(
        pattern: "^(?:(?:s|season)\\.?\\s*\\d{1,2}(?:\\s*(?:e|ep|episode)\\s*\\d{1,2})?|第\\s*[0-9一二三四五六七八九十]+\\s*[季部辑])$",
        options: .caseInsensitive)

    /// 片名上下文：Emby/Jellyfin 命名常是「片名 / S01 / S01E03 - 2160p.mkv」，文件名里没有片名。
    /// 从 startFid（视频文件 fid）沿父目录往上走最多 5 层，第一层是文件本身跳过，
    /// 跳过季目录和「4K」类无意义目录，取第一个含 ≥2 连续汉字或 ≥2 字母的目录名当片名。对齐 PC QuarkShowContextAsync。
    static func showContext(_ cookie: String, startFid: String) -> String {
        let ck = cleanCookie(cookie)
        if ck.isEmpty { return "" }
        var fid = startFid
        let nameRx = try? NSRegularExpression(pattern: "[\\u4e00-\\u9fff]{2}|[A-Za-z]{2}")
        for depth in 0..<5 {
            if fid.isEmpty || fid == "0" { break }
            let url = "\(base)/info?pr=ucpro&fr=pc&fid=\(fid)"
            let r = Net.request(url, headers: baseHeaders(ck))
            guard let json = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
                  let d = json["data"] as? [String: Any] else { break }
            let name = (d["file_name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            fid = d["pdir_fid"] as? String ?? ""
            if depth == 0 { continue } // 第一层是视频文件本身
            if name.isEmpty { continue }
            if let rx = seasonDirRx, rx.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil { continue }
            if let rx = nameRx, rx.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil { continue }
            return name.trimmingCharacters(in: CharacterSet(charactersIn: "._ -"))
        }
        return ""
    }
}
