import Foundation
import CommonCrypto
import Compression

/**
 * 夸克影视弹幕匹配：统一封装「自建源（弹弹play / 御坂）」「B站登录搜索」与
 * 「内置兜底源（爱奇艺 / 腾讯视频 / 人人）」，对外提供一致的三段式接口：
 *   search（搜作品）→ episodes（选分集）→ comments（拉弹幕）
 * 以及自动匹配 + 两级择优。所有源最终映射到 BiliDanmaku.Item 交给 DanmakuView 渲染。
 *
 * 两级择优规则：
 *   - 缓存命中：直接按缓存的 sourceId + episodeId 拉弹幕，零搜索。
 *   - 第一级（B站 + 自建源）：B站条数 ≥ 自建源 → B站，否则取条数最多。
 *   - 第二级（爱奇艺/腾讯/人人）：仅当第一级完全无结果时并发兜底；
 *     片名相似度优先（差 ≥ 0.1 选更像），接近时才比条数。
 *
 * 所有方法为阻塞网络调用，调用方需在后台队列执行。
 * 自建源地址填到 /api/v1/<Token> 这一层，例如 http://192.168.5.10:7768/api/v1/<Token>
 */
enum DanmakuMatch {
    // MARK: - 数据结构

    struct Source {
        var id: String
        var name: String
        var url: String = ""
        var isBili: Bool { id == "bili" }
        /// 内置兜底源：爱奇艺 / 腾讯视频 / 人人 / 优酷，仅在第一级无结果时启用
        var isBuiltin: Bool { id == "iqiyi" || id == "tencent" || id == "renren" || id == "youku" }
    }

    struct SearchHit {
        var sourceId: String
        var sourceName: String
        var animeId: String
        var title: String
        var subtitle: String
        /// custom / bili_video / bili_season / iqiyi / tencent / renren
        var kind: String
    }

    /// episodeId 对自建源是 episodeId，对 B站是 cid，对内置源是 tvid/vid/sid
    struct EpisodeHit {
        var episodeId: String
        var title: String
        var index: Int = 0
    }

    struct AutoResult {
        var items: [BiliDanmaku.Item]
        var state: LocalStore.DanmakuMatchState
        var sourceName: String
        /// 片名相似度，用于二级择优
        var sim: Double = 0.0
        /// 来自用户上次手动选定的缓存（不再做「集数不匹配」提醒，尊重用户选择）
        var fromCache: Bool = false
    }

    // MARK: - 常量

    private static let biliUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
    private static let chromeUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

    /// 内置兜底源（第一级 B站+自建均无结果时才用）
    static let builtinSources = [
        Source(id: "iqiyi", name: "爱奇艺"),
        Source(id: "tencent", name: "腾讯视频"),
        Source(id: "youku", name: "优酷"),
        Source(id: "renren", name: "人人")
    ]

    /// 已启用的弹幕源列表（内置 B站登录搜索 + 自建源 + 内置兜底源），用于搜索页的源标签
    static func enabledSources() -> [Source] {
        var out: [Source] = []
        if LocalStore.shared.biliSearchDanmaku { out.append(Source(id: "bili", name: "B站搜索")) }
        for s in LocalStore.shared.danmakuSources where s.enabled {
            out.append(Source(id: s.id, name: s.name, url: s.url.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))))
        }
        out.append(contentsOf: builtinSources)
        return out
    }

    // MARK: - 统一三段式接口

    static func search(_ source: Source, keyword: String) -> [SearchHit] {
        if source.isBili { return searchBili(keyword) }
        if source.isBuiltin { return searchBuiltin(source, keyword: keyword) }
        return searchCustom(source, keyword: keyword)
    }

    static func episodes(_ source: Source, hit: SearchHit) -> [EpisodeHit] {
        if source.isBili { return episodesBili(hit) }
        if source.isBuiltin { return episodesBuiltin(source, hit: hit) }
        return episodesCustom(source, hit: hit)
    }

    static func comments(_ source: Source, hit: SearchHit, ep: EpisodeHit) -> [BiliDanmaku.Item] {
        if source.isBili {
            return BiliDanmaku.fetch(Int64(ep.episodeId) ?? 0, cookie: BiliLogin.cookie)
        }
        if source.isBuiltin { return commentsBuiltin(source, ep: ep) }
        return fetchCustomComments(source, episodeId: ep.episodeId)
    }

    // MARK: - 通用 HTTP 工具

    private static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    // MARK: - B站请求工具（buvid 指纹 + WBI 签名 + 风控重试）

    /// WBI 混淆表（B 站前端固定常量）
    private static let wbiTable: [Int] = [
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
        27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
        37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
        22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
    ]
    /// 搜索接口遇到这些业务码说明是风控/限流，值得退避重试
    private static let biliRiskCodes: Set<Int> = [-412, -352, -509, -799, -504]
    private static let biliLock = NSLock()
    private static var biliBuvid = ""
    private static var wbiMixin = ""
    private static var wbiKeyAt: TimeInterval = 0

    private static func wbiEnc(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 获取并缓存 buvid3/buvid4 指纹（匿名搜索也带上，显著降低 412 风控概率）
    private static func ensureBiliBuvid(forceRefresh: Bool = false) -> String {
        biliLock.lock()
        defer { biliLock.unlock() }
        if !forceRefresh && !biliBuvid.isEmpty { return biliBuvid }
        let r = Net.request("https://api.bilibili.com/x/frontend/finger/spi",
                            headers: ["User-Agent": biliUA, "Referer": "https://www.bilibili.com/",
                                      "Origin": "https://www.bilibili.com",
                                      "Accept": "application/json, text/plain, */*"], timeout: 8)
        if let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
           let d = obj["data"] as? [String: Any] {
            let b3 = str(d, "b_3"), b4 = str(d, "b_4")
            if !b3.isEmpty { biliBuvid = b4.isEmpty ? "buvid3=\(b3)" : "buvid3=\(b3); buvid4=\(b4)" }
        }
        return biliBuvid
    }

    /// 登录 cookie 补齐 buvid 指纹
    private static func withBuvid(_ cookie: String) -> String {
        if cookie.contains("buvid3=") { return cookie }
        let bv = ensureBiliBuvid()
        if bv.isEmpty { return cookie }
        return cookie.isEmpty ? bv : "\(cookie); \(bv)"
    }

    /// 取 WBI 混淆密钥（nav 的 wbi_img 派生，缓存 6 小时；拿不到时返回空串，退化为不带签名）
    private static func wbiMixinKey(forceRefresh: Bool = false) -> String {
        biliLock.lock()
        defer { biliLock.unlock() }
        let now = Date().timeIntervalSince1970
        if !forceRefresh && !wbiMixin.isEmpty && now - wbiKeyAt < 6 * 3600 { return wbiMixin }
        let r = Net.request("https://api.bilibili.com/x/web-interface/nav",
                            headers: ["User-Agent": biliUA, "Referer": "https://www.bilibili.com/"], timeout: 8)
        if let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any],
           let d = obj["data"] as? [String: Any], let w = d["wbi_img"] as? [String: Any] {
            func keyPart(_ u: String) -> String {
                ((u as NSString).lastPathComponent as NSString).deletingPathExtension
            }
            let chars = Array(keyPart(str(w, "img_url")) + keyPart(str(w, "sub_url")))
            if chars.count >= 64 {
                wbiMixin = String(wbiTable.prefix(32).map { chars[$0] })
                wbiKeyAt = now
            }
        }
        return wbiMixin
    }

    /// 拼 WBI 签名 query（wts + 按键排序 + 过滤 !'()* + md5(query+mixinKey)）
    private static func wbiQuery(_ params: [(String, String)]) -> String {
        let mixin = wbiMixinKey()
        let bad = Set<Character>("!'()*")
        var ps: [(String, String)] = params.map { ($0.0, String($0.1.filter { !bad.contains($0) })) }
        if !mixin.isEmpty { ps.append(("wts", String(Int(Date().timeIntervalSince1970)))) }
        let q = ps.sorted { $0.0 < $1.0 }.map { "\(wbiEnc($0.0))=\(wbiEnc($0.1))" }.joined(separator: "&")
        if mixin.isEmpty { return q }
        return q + "&w_rid=" + md5(q + mixin)
    }

    /// B 站搜索单类型请求：走带 WBI 签名的 wbi/search/type（旧 search/type 现在匿名基本必回 412），
    /// 自动补 buvid 指纹；遇风控/限流码时退避重试，第二次刷新 buvid，第三次刷新 WBI 密钥。
    /// 返回 nil 表示「请求失败（风控/网络）」，返回空数组表示「搜索成功但没有结果」。
    private static func searchBiliType(_ type: String, keyword: String) -> [[String: Any]]? {
        let cookie = withBuvid(BiliLogin.cookie)
        for attempt in 1...3 {
            if attempt > 1 {
                Thread.sleep(forTimeInterval: 0.35 * Double(attempt))
                if attempt == 2 { _ = ensureBiliBuvid(forceRefresh: true) } else { _ = wbiMixinKey(forceRefresh: true) }
            }
            let q = wbiQuery([("search_type", type), ("page", "1"), ("keyword", keyword)])
            var h = ["User-Agent": biliUA, "Referer": "https://search.bilibili.com/",
                     "Origin": "https://www.bilibili.com", "Accept": "application/json, text/plain, */*"]
            if !cookie.isEmpty { h["Cookie"] = cookie }
            let r = Net.request("https://api.bilibili.com/x/web-interface/wbi/search/type?\(q)", headers: h, timeout: 8)
            let trimmed = r.body.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \n\r\t"))
            guard r.ok, trimmed.hasPrefix("{"),
                  let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else { continue }
            let code = (obj["code"] as? NSNumber)?.intValue ?? -1
            if code == 0 {
                return (obj["data"] as? [String: Any])?["result"] as? [[String: Any]] ?? []
            }
            // 非风控类业务码（如无版权）说明请求本身是通的，只是没结果，不重试
            if !biliRiskCodes.contains(code) { return [] }
        }
        return nil
    }
    private static func jsonEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    private static func getJSON(_ url: String, cookie: String = "", referer: String = "", timeout: Double = 10) -> [String: Any]? {
        var h = ["User-Agent": biliUA]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        if !referer.isEmpty { h["Referer"] = referer }
        let r = Net.request(url, headers: h, timeout: timeout)
        guard let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else { return nil }
        return obj
    }

    private static func postJSON(_ url: String, body: String, headers: [String: String], timeout: Double = 8) -> [String: Any]? {
        var h = headers
        h["Content-Type"] = "application/json;charset=UTF-8"
        let r = Net.request(url, method: "POST", headers: h,
                            body: body.data(using: .utf8), timeout: timeout)
        guard let obj = try? JSONSerialization.jsonObject(with: r.data) as? [String: Any] else { return nil }
        return obj
    }

    /// 内置源专用短超时原始请求（避免某个域名不通时拖垮整体）
    private static func rawText(_ url: String, method: String = "GET", body: String? = nil,
                                headers: [String: String] = [:], timeout: Double = 6) -> String? {
        var h = headers
        if method == "POST" { h["Content-Type"] = "application/json;charset=UTF-8" }
        let r = Net.request(url, method: method, headers: h,
                            body: body?.data(using: .utf8), timeout: timeout)
        return r.ok ? r.body : nil
    }

    private static func rawBytes(_ url: String, headers: [String: String] = [:], timeout: Double = 6) -> Data? {
        let r = Net.request(url, headers: headers, timeout: timeout)
        return r.ok ? r.data : nil
    }

    /// zlib 解压（爱奇艺 .z 弹幕分片；失败时原样按 UTF-8 解析）
    private static func inflate(_ data: Data) -> String {
        if data.isEmpty { return "" }
        let dstSize = max(4096, data.count * 8)
        var dst = [UInt8](repeating: 0, count: dstSize)
        let src = [UInt8](data)
        let n = src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                compression_decode_buffer(UnsafeMutableRawPointer(dstBuf.baseAddress!), dstBuf.count,
                                          UnsafeRawPointer(srcBuf.baseAddress!), srcBuf.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        if n > 0 {
            return String(decoding: dst[0..<n], as: UTF8.self)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func md5(_ s: String) -> String {
        let data = Array(s.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            if let p = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                _ = CC_MD5(p, CC_LONG(data.count), &digest)
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func parseJSON(_ text: String?) -> [String: Any]? {
        guard let t = text, !t.isEmpty, let d = t.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any])
    }
    private static func parseArr(_ text: String?) -> [[String: Any]]? {
        guard let t = text, !t.isEmpty, let d = t.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d) as? [[String: Any]])
    }
    private static func str(_ o: [String: Any], _ key: String) -> String {
        if let v = o[key] {
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
        }
        return ""
    }
    private static func parseP(_ p: String, _ text: String) -> BiliDanmaku.Item? {
        let parts = p.components(separatedBy: ",")
        guard parts.count >= 1, let timeSec = Double(parts[0]) else { return nil }
        let mode = parts.count > 1 ? (Int(parts[1]) ?? 1) : 1
        let rgb = parts.count > 2 ? (Int(parts[2]) ?? 0xFFFFFF) : 0xFFFFFF
        let size = parts.count > 3 ? (Int(parts[3]) ?? 25) : 25
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return BiliDanmaku.Item(timeMs: Int64(timeSec * 1000), mode: mode,
                                color: (0xFF000000 | (rgb & 0xFFFFFF)),
                                fontSize: size, text: trimmed)
    }
    private static func stripEm(_ s: String) -> String {
        s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 自建源（弹弹play / 御坂）

    private static func searchCustom(_ source: Source, keyword: String) -> [SearchHit] {
        guard let root = getJSON("\(source.url)/search/anime?keyword=\(enc(keyword))"),
              let arr = root["animes"] as? [[String: Any]] else { return [] }
        var out: [SearchHit] = []
        for o in arr {
            let id = str(o, "animeId"), title = str(o, "animeTitle")
            if id.isEmpty || title.isEmpty { continue }
            let type = str(o, "typeDescription")
            let year = (o["year"] as? NSNumber)?.intValue ?? 0
            let epCount = (o["episodeCount"] as? NSNumber)?.intValue ?? 0
            var bits = [source.name]
            if !type.isEmpty { bits.append(type) }
            if epCount > 0 { bits.append("\(epCount) 集") }
            if year > 0 { bits.append("\(year)") }
            out.append(SearchHit(sourceId: source.id, sourceName: source.name, animeId: id,
                                 title: title, subtitle: bits.joined(separator: " · "), kind: "custom"))
        }
        return out
    }

    private static func episodesCustom(_ source: Source, hit: SearchHit) -> [EpisodeHit] {
        guard let root = getJSON("\(source.url)/search/episodes?anime=\(enc(hit.title))"),
              let arr = root["animes"] as? [[String: Any]] else { return [] }
        var best: [String: Any]? = nil
        for o in arr {
            if str(o, "animeTitle") == hit.title { best = o; break }
            if best == nil, o["episodes"] != nil { best = o }
        }
        guard let eps = best?["episodes"] as? [[String: Any]] else { return [] }
        var out: [EpisodeHit] = []
        for o in eps {
            let id = str(o, "episodeId")
            if id.isEmpty { continue }
            let idx = (o["episodeIndex"] as? NSNumber)?.intValue ?? (out.count + 1)
            let title = str(o, "episodeTitle").isEmpty ? "第\(idx)集" : str(o, "episodeTitle")
            out.append(EpisodeHit(episodeId: id, title: title, index: idx))
        }
        return out
    }

    private static func fetchCustomComments(_ source: Source, episodeId: String) -> [BiliDanmaku.Item] {
        guard let root = getJSON("\(source.url)/comment/\(episodeId)?format=json"),
              let arr = root["comments"] as? [[String: Any]] else { return [] }
        var out: [BiliDanmaku.Item] = []
        for o in arr {
            let p = str(o, "p"), m = str(o, "m")
            guard let item = parseP(p, m) else { continue }
            out.append(item)
        }
        out.sort { $0.timeMs < $1.timeMs }
        return out
    }

    // MARK: - B站登录搜索（朋友端零配置兜底）

    private static func searchBili(_ keyword: String) -> [SearchHit] {
        var hits: [SearchHit] = []
        // 1) 投稿视频
        if let arr = searchBiliType("video", keyword: keyword) {
            for o in arr {
                let bv = str(o, "bvid"), cid = str(o, "cid")
                if bv.isEmpty || cid.isEmpty { continue }
                let title = stripEm(str(o, "title"))
                let author = str(o, "author")
                let dm = (o["video_review"] as? NSNumber)?.intValue ?? 0
                var sub = "B站搜索 · UP投稿"
                if !author.isEmpty { sub += " · \(author)" }
                if dm > 0 { sub += " · \(dm) 弹幕" }
                hits.append(SearchHit(sourceId: "bili", sourceName: "B站搜索", animeId: cid,
                                      title: title, subtitle: sub, kind: "bili_video"))
                if hits.count >= 12 { break }
            }
        }
        // 2) 番剧 / 电影
        for st in ["media_bangumi", "media_ft"] {
            guard let arr = searchBiliType(st, keyword: keyword) else { continue }
            for o in arr {
                let sid = str(o, "season_id")
                if sid.isEmpty { continue }
                let title = stripEm(str(o, "title"))
                let sub = "B站搜索 · \(st == "media_ft" ? "影视" : "番剧")"
                hits.append(SearchHit(sourceId: "bili", sourceName: "B站搜索", animeId: sid,
                                      title: title, subtitle: sub, kind: "bili_season"))
                if hits.count >= 20 { break }
            }
        }
        return hits
    }

    private static func episodesBili(_ hit: SearchHit) -> [EpisodeHit] {
        if hit.kind == "bili_video" { return [EpisodeHit(episodeId: hit.animeId, title: "正片", index: 1)] }
        guard let root = getJSON("https://api.bilibili.com/pgc/view/web/season?season_id=\(hit.animeId)",
                                 cookie: withBuvid(BiliLogin.cookie), referer: "https://www.bilibili.com/"),
              let arr = (root["result"] as? [String: Any])?["episodes"] as? [[String: Any]] else { return [] }
        var out: [EpisodeHit] = []
        for o in arr {
            let cid = str(o, "cid")
            if cid.isEmpty { continue }
            let title = str(o, "title").isEmpty ? "第\(out.count + 1)集" : str(o, "title")
            out.append(EpisodeHit(episodeId: cid, title: title, index: out.count + 1))
        }
        return out
    }

    // MARK: - 内置兜底源分发

    private static func searchBuiltin(_ source: Source, keyword: String) -> [SearchHit] {
        switch source.id {
        case "iqiyi": return searchIqiyi(keyword)
        case "tencent": return searchTencent(keyword)
        case "youku": return searchYouku(keyword)
        case "renren": return searchRenren(keyword)
        default: return []
        }
    }
    private static func episodesBuiltin(_ source: Source, hit: SearchHit) -> [EpisodeHit] {
        switch source.id {
        case "iqiyi": return episodesIqiyi(hit)
        case "tencent": return episodesTencent(hit)
        case "youku": return episodesYouku(hit)
        case "renren": return episodesRenren(hit)
        default: return []
        }
    }
    private static func commentsBuiltin(_ source: Source, ep: EpisodeHit) -> [BiliDanmaku.Item] {
        switch source.id {
        case "iqiyi": return commentsIqiyi(ep.episodeId)
        case "tencent": return commentsTencent(ep.episodeId)
        case "youku": return commentsYouku(ep.episodeId)
        case "renren": return commentsRenren(ep.episodeId)
        default: return []
        }
    }

    // MARK: - 爱奇艺

    private static func searchIqiyi(_ keyword: String) -> [SearchHit] {
        guard let root = parseJSON(rawText(DanmakuManifest.iqiyiSearchUrl(keyword),
                                           headers: ["User-Agent": chromeUA])),
              let docs = (root["data"] as? [String: Any])?["docinfos"] as? [[String: Any]] else { return [] }
        var out: [SearchHit] = []
        for el in docs {
            guard let doc = el["albumDocInfo"] as? [String: Any] else { continue }
            let id = str(doc, "albumId"), title = str(doc, "albumTitle")
            if id.isEmpty || title.isEmpty { continue }
            // 只留剧集/影视正片专辑（清单可配 docType/source_type/channel 白名单 + UGC 标题过滤）
            if str(doc, "videoDocType") != DanmakuManifest.iqiyiValidDocType ||
               str(doc, "source_type") == DanmakuManifest.iqiyiUgcSourceType { continue }
            let channel = str(doc, "channel").split(separator: ",").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            if !DanmakuManifest.iqiyiValidChannels.contains(channel) { continue }
            if (Int(str(doc, "itemTotalNumber")) ?? 0) < 1 { continue }
            if DanmakuManifest.isClipOrUgc(title) { continue }
            out.append(SearchHit(sourceId: "iqiyi", sourceName: "爱奇艺", animeId: id,
                                 title: title, subtitle: "爱奇艺 · \(channel)", kind: "iqiyi"))
        }
        return out
    }

    private static func episodesIqiyi(_ hit: SearchHit) -> [EpisodeHit] {
        guard let root = parseJSON(rawText(DanmakuManifest.iqiyiEpisodesUrl(hit.animeId),
                                           headers: ["User-Agent": chromeUA])),
              let eps = (root["data"] as? [String: Any])?["epsodelist"] as? [[String: Any]] else { return [] }
        var out: [EpisodeHit] = []
        for o in eps {
            let tvid = str(o, "tvId")
            if tvid.isEmpty { continue }
            let idx = out.count + 1
            let title = str(o, "title").isEmpty ? "第\(idx)集" : str(o, "title")
            out.append(EpisodeHit(episodeId: tvid, title: title, index: idx))
        }
        return out
    }

    private static func commentsIqiyi(_ tvid: String) -> [BiliDanmaku.Item] {
        guard tvid.count >= 4 else { return [] }
        let a = String(tvid.dropLast(2).suffix(2)), b = String(tvid.suffix(2))
        let headers = ["User-Agent": chromeUA, "Referer": "https://www.iqiyi.com/"]
        var out: [BiliDanmaku.Item] = []
        // 每个 _300_{page}.z 约 5 分钟，最多拉 45 片（约 3.75 小时），空片即停
        for page in 1...DanmakuManifest.iqiyiMaxPages {
            guard let bytes = rawBytes(DanmakuManifest.iqiyiCommentsUrl(a, b, tvid, page), headers: headers) else { break }
            let xml = inflate(bytes)
            if !xml.contains("<bulletInfo>") { break }
            out.append(contentsOf: parseIqiyiXml(xml))
        }
        out.sort { $0.timeMs < $1.timeMs }
        return out
    }

    private static func parseIqiyiXml(_ xml: String) -> [BiliDanmaku.Item] {
        var out: [BiliDanmaku.Item] = []
        let blockRe = try? NSRegularExpression(pattern: "<bulletInfo>([\\s\\S]*?)</bulletInfo>")
        let ns = xml as NSString
        let matches = blockRe?.matches(in: xml, range: NSRange(location: 0, length: ns.length)) ?? []
        func tag(_ s: String, _ name: String) -> String {
            guard let re = try? NSRegularExpression(pattern: "<\(name)>([\\s\\S]*?)</\(name)>") else { return "" }
            let sn = s as NSString
            guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: sn.length)), m.numberOfRanges >= 2 else { return "" }
            return sn.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
        }
        for m in matches {
            guard m.numberOfRanges >= 2 else { continue }
            let s = ns.substring(with: m.range(at: 1))
            let content = tag(s, "content")
            guard let showTime = Double(tag(s, "showTime")), !content.isEmpty else { continue }
            let rgb = Int(tag(s, "color"), radix: 16) ?? 0xFFFFFF
            out.append(BiliDanmaku.Item(timeMs: Int64(showTime * 1000), mode: 1,
                                        color: (0xFF000000 | (rgb & 0xFFFFFF)), fontSize: 25, text: content))
        }
        return out
    }

    // MARK: - 腾讯视频

    private static func tencentHeaders() -> [String: String] {
        ["User-Agent": chromeUA, "Origin": "https://v.qq.com", "Referer": "https://v.qq.com/"]
    }

    private static func searchTencent(_ keyword: String) -> [SearchHit] {
        let body = "{\"version\":\"\(DanmakuManifest.tencentSearchVersion)\",\"clientType\":1,\"filterValue\":\"\",\"uuid\":\"0379274D-05A0-4EB6-A89C-878C9A460426\",\"query\":\"\(jsonEscape(keyword))\",\"retry\":0,\"pagenum\":0,\"isPrefetch\":true,\"pagesize\":30,\"queryFrom\":0,\"searchDatakey\":\"\",\"transInfo\":\"\",\"isneedQc\":true,\"preQid\":\"\",\"adClientInfo\":\"\",\"extraInfo\":{\"multi_terminal_pc\":\"1\",\"themeType\":\"1\",\"sugRelatedIds\":\"{}\",\"appVersion\":\"\"}}"
        guard let root = postJSON(DanmakuManifest.tencentSearchUrl,
                                  body: body, headers: tencentHeaders()),
              let data = root["data"] as? [String: Any] else { return [] }
        var items = (data["normalList"] as? [String: Any])?["itemList"] as? [[String: Any]]
        if let boxes = data["areaBoxList"] as? [[String: Any]] {
            for box in boxes where str(box, "boxId") == "MainNeed" {
                items = box["itemList"] as? [[String: Any]]
                break
            }
        }
        guard let list = items else { return [] }
        var out: [SearchHit] = []
        for o in list {
            guard let vi = o["videoInfo"] as? [String: Any], let doc = o["doc"] as? [String: Any] else { continue }
            let cid = str(doc, "id"), title = stripEm(str(vi, "title"))
            if cid.isEmpty || title.isEmpty { continue }
            // 只收腾讯自有版权（playSites 含 qq 或 episodeSites 非空）
            let sites = vi["playSites"] as? [[String: Any]] ?? []
            let hasQq = sites.contains { str($0, "enName") == DanmakuManifest.tencentValidPlaySite }
            let eps = vi["episodeSites"] as? [[String: Any]] ?? []
            if !hasQq && eps.isEmpty { continue }
            if DanmakuManifest.isClipOrUgc(title) { continue }
            let typeName = str(vi, "typeName").isEmpty ? "腾讯视频" : str(vi, "typeName")
            let year = str(vi, "year")
            var sub = "腾讯视频 · \(typeName)"
            if !year.isEmpty && year != "0" { sub += " · \(year)" }
            out.append(SearchHit(sourceId: "tencent", sourceName: "腾讯视频", animeId: cid,
                                 title: title, subtitle: sub, kind: "tencent"))
        }
        return out
    }

    private static func episodesTencent(_ hit: SearchHit) -> [EpisodeHit] {
        let body = "{\"has_cache\":1,\"pageParams\":{\"cid\":\"\(jsonEscape(hit.animeId))\",\"lid\":\"0\",\"vid\":\"\",\"req_from\":\"web_mobile\",\"page_type\":\"detail_operation\",\"page_id\":\"vsite_episode_list\",\"id_type\":\"1\",\"page_size\":\"100\",\"page_context\":\"\"}}"
        guard let root = postJSON(DanmakuManifest.tencentEpisodesUrl,
                                  body: body, headers: tencentHeaders()),
              let mld = (root["data"] as? [String: Any])?["module_list_datas"] as? [[String: Any]],
              let first = mld.first,
              let md = first["module_datas"] as? [[String: Any]],
              let mdFirst = md.first,
              let datas = (mdFirst["item_data_lists"] as? [String: Any])?["item_datas"] as? [[String: Any]] else { return [] }
        var out: [EpisodeHit] = []
        var seen = Set<String>()
        for el in datas {
            guard let p = el["item_params"] as? [String: Any] else { continue }
            let vid = str(p, "vid")
            if vid.isEmpty || seen.contains(vid) { continue }
            seen.insert(vid)
            if str(p, "is_trailer") == "1" { continue }
            let idx = out.count + 1
            let title = str(p, "play_title").isEmpty ? "第\(idx)集" : str(p, "play_title")
            out.append(EpisodeHit(episodeId: vid, title: title, index: idx))
        }
        return out
    }

    private static func commentsTencent(_ vid: String) -> [BiliDanmaku.Item] {
        let h = tencentHeaders()
        guard let base = parseJSON(rawText("\(DanmakuManifest.tencentCommentBase)/base/\(vid)", headers: h)),
              let idx = base["segment_index"] as? [String: Any] else { return [] }
        var names: [String] = []
        for (_, v) in idx {
            if let o = v as? [String: Any] {
                let n = str(o, "segment_name")
                if !n.isEmpty { names.append(n) }
            }
        }
        if names.isEmpty { return [] }
        // 每个分片 30 秒，最多拉 120 片（约 60 分钟），并发 4 路
        var out: [BiliDanmaku.Item] = []
        let group = DispatchGroup()
        let lock = NSLock()
        let queue = DispatchQueue.global(qos: .utility)
        for seg in names.prefix(120) {
            group.enter()
            queue.async {
                defer { group.leave() }
                guard let root = parseJSON(rawText("\(DanmakuManifest.tencentCommentBase)/segment/\(vid)/\(seg)", headers: h)),
                      let list = root["barrage_list"] as? [[String: Any]] else { return }
                var items: [BiliDanmaku.Item] = []
                for o in list {
                    let text = str(o, "content")
                    guard let timeSec = Double(str(o, "time_offset")), !text.isEmpty else { continue }
                    let style = parseJSON(str(o, "content_style"))
                    var colorHex = style.flatMap { str($0, "color") } ?? ""
                    if colorHex.isEmpty, let st = style, let grad = st["gradient_colors"] as? [String], let first = grad.first {
                        colorHex = first
                    }
                    let rgb = Int(colorHex.replacingOccurrences(of: "#", with: ""), radix: 16) ?? 0xFFFFFF
                    items.append(BiliDanmaku.Item(timeMs: Int64(timeSec / 1000), mode: 1,
                                                  color: (0xFF000000 | (rgb & 0xFFFFFF)), fontSize: 25,
                                                  text: text.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
                lock.lock(); out.append(contentsOf: items); lock.unlock()
            }
        }
        _ = group.wait(timeout: .now() + 10)
        out.sort { $0.timeMs < $1.timeMs }
        return out
    }

    // MARK: - 人人

    private static func rrHeaders(_ path: String, _ params: [String: String], _ ts: Int64) -> [String: String] {
        let kv = params.keys.sorted().map { "\($0)\(params[$0] ?? "")" }.joined()
        let sign = md5("\(path)t\(ts)\(kv)\(DanmakuManifest.renrenSalt)")
        return [
            "User-Agent": "okhttp/3.12.13",
            "clientVersion": "1.2.2",
            "p": "Android",
            "deviceid": "tWEtIN7JG2DTDkBBigvj6A%3D%3D",
            "token": "",
            "aliid": "aYN4D0XfSREDAJaw3UAjG33K",
            "umid": "",
            "clienttype": "android_qwtv_RRSP",
            "pkt": "rrmj",
            "t": String(ts),
            "sign": sign,
            "isAgree": "1",
            "et": "2"
        ]
    }

    private static func rrQuery(_ params: [String: String]) -> String {
        params.map { "\(enc($0.key))=\(enc($0.value))" }.joined(separator: "&")
    }

    private static func searchRenren(_ keyword: String) -> [SearchHit] {
        let params = ["searchWord": keyword, "num": "30", "searchNext": "", "well": "match"]
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let path = "/qwtv/search"
        guard let root = parseJSON(rawText("\(DanmakuManifest.renrenApiBase)\(path)?\(rrQuery(params))",
                                           headers: rrHeaders(path, params, ts))),
              let arr = root["data"] as? [[String: Any]] else { return [] }
        var out: [SearchHit] = []
        for o in arr {
            let id = str(o, "id"), title = str(o, "title")
            if id.isEmpty || title.isEmpty { continue }
            let classify = str(o, "classify").isEmpty ? "人人" : str(o, "classify")
            if !DanmakuManifest.renrenValidClassify.contains(classify) || DanmakuManifest.isClipOrUgc(title) { continue }
            let year = str(o, "year")
            var sub = "人人 · \(classify)"
            if !year.isEmpty { sub += " · \(year)" }
            out.append(SearchHit(sourceId: "renren", sourceName: "人人", animeId: id,
                                 title: title, subtitle: sub, kind: "renren"))
        }
        return out
    }

    private static func episodesRenren(_ hit: SearchHit) -> [EpisodeHit] {
        let params = ["isAgeLimit": "false", "seriesId": hit.animeId, "episodeId": "",
                      "clarity": "HD", "caption": "0", "hevcOpen": "1"]
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let path = "/qwtv/drama/details"
        guard let root = parseJSON(rawText("\(DanmakuManifest.renrenApiBase)\(path)?\(rrQuery(params))",
                                           headers: rrHeaders(path, params, ts))),
              let eps = (root["data"] as? [String: Any])?["episodeList"] as? [[String: Any]] else { return [] }
        var out: [EpisodeHit] = []
        for o in eps {
            let sid = str(o, "sid")
            if sid.isEmpty { continue }
            let idx = out.count + 1
            let epNo = str(o, "episodeNo").isEmpty ? "\(idx)" : str(o, "episodeNo")
            let title = str(o, "title").isEmpty ? "第\(epNo)集" : str(o, "title")
            out.append(EpisodeHit(episodeId: sid, title: title, index: idx))
        }
        return out
    }

    private static func commentsRenren(_ sid: String) -> [BiliDanmaku.Item] {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let path = "/v1/produce/danmu/EPISODE/\(sid)"
        var h = rrHeaders(path, [:], ts)
        // 弹幕正文 sign 只含 path + t + salt，不含参数
        h["sign"] = md5("\(path)t\(ts)\(DanmakuManifest.renrenSalt)")
        guard let arr = parseArr(rawText("\(DanmakuManifest.renrenDmBase)\(path)", headers: h)) else { return [] }
        var out: [BiliDanmaku.Item] = []
        for o in arr {
            let text = str(o, "d"), p = str(o, "p")
            if p.isEmpty { continue }
            let parts = p.components(separatedBy: ",")
            let normP = [parts.first ?? "", "1", parts.count > 3 ? parts[3] : "16777215",
                         parts.count > 2 ? parts[2] : "25"].joined(separator: ",")
            if let item = parseP(normP, text) { out.append(item) }
        }
        out.sort { $0.timeMs < $1.timeMs }
        return out
    }

    // MARK: - 优酷

    private static let youkuUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/79.0.3945.88 Safari/537.36"

    private static func searchYouku(_ keyword: String) -> [SearchHit] {
        guard let root = parseJSON(rawText(DanmakuManifest.youkuSearchUrl(keyword, page: 1),
                                           headers: ["User-Agent": youkuUA, "Referer": "https://www.youku.com/"])),
              let comps = root["pageComponentList"] as? [[String: Any]] else { return [] }
        var out: [SearchHit] = []
        for c in comps {
            guard let cd = c["commonData"] as? [String: Any] else { continue }
            let isYouku = (cd["isYouku"] as? NSNumber)?.intValue ?? 0
            let hasYouku = (cd["hasYouku"] as? NSNumber)?.intValue ?? 0
            if isYouku != 1 && hasYouku != 1 { continue }
            let sid = str(cd, "showId")
            let title = stripEm(str(cd["titleDTO"] as? [String: Any] ?? [:], "displayName"))
            if sid.isEmpty || title.isEmpty { continue }
            if DanmakuManifest.youkuSkipTitleMarks.contains(where: { title.contains($0) }) { continue }
            if DanmakuManifest.isClipOrUgc(title) { continue }
            let feature = str(cd, "feature")
            var sub = "优酷"
            if !feature.isEmpty { sub += " · \(feature)" }
            out.append(SearchHit(sourceId: "youku", sourceName: "优酷", animeId: sid,
                                 title: title, subtitle: sub, kind: "youku"))
        }
        return Array(out.prefix(20))
    }

    private static func episodesYouku(_ hit: SearchHit) -> [EpisodeHit] {
        var out: [EpisodeHit] = []
        let pageSize = 100
        var total = 0
        for page in 1...10 {
            guard let root = parseJSON(rawText(DanmakuManifest.youkuEpisodesUrl(hit.animeId, page: page, count: pageSize),
                                               headers: ["User-Agent": youkuUA])),
                  let vids = root["videos"] as? [[String: Any]] else { break }
            if page == 1 { total = Int(str(root, "total")) ?? vids.count }
            for o in vids {
                let vid = str(o, "id")
                if vid.isEmpty { continue }
                let seq = Int(str(o, "seq")) ?? (out.count + 1)
                let title = str(o, "title").isEmpty ? "第\(seq)集" : str(o, "title")
                out.append(EpisodeHit(episodeId: vid, title: title, index: seq))
            }
            if out.count >= total || vids.isEmpty { break }
        }
        return out
    }

    private static func commentsYouku(_ vid: String) -> [BiliDanmaku.Item] {
        guard !vid.isEmpty else { return [] }
        let ua = youkuUA
        guard let info = parseJSON(rawText(DanmakuManifest.youkuVideoInfoUrl(vid), headers: ["User-Agent": ua])),
              let dur = Double(str(info, "duration")), dur > 0 else { return [] }
        // MTOP 签名 token 由弱校验接口下发（_m_h5_tk / _m_h5_tk_enc）
        let tkResp = Net.request(DanmakuManifest.youkuTokenUrl, headers: ["User-Agent": ua], timeout: 6)
        let setCookie = tkResp.headers.first { $0.key.lowercased() == "set-cookie" }?.value.joined(separator: "; ") ?? ""
        func cookie(_ name: String) -> String {
            guard let r = setCookie.range(of: name + "=") else { return "" }
            return String(setCookie[r.upperBound...].prefix { $0 != ";" && $0 != "," && !$0.isWhitespace })
        }
        let tk = cookie("_m_h5_tk"), tkEnc = cookie("_m_h5_tk_enc")
        if tk.isEmpty || tkEnc.isEmpty { return [] }
        // cna 仅作客户端标识，本地随机生成即可（不依赖 mmstat）
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        let cna = String((0..<24).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
        let mats = min(DanmakuManifest.youkuMaxMats, Int(ceil(dur / 60.0)))
        if mats <= 0 { return [] }
        var out: [BiliDanmaku.Item] = []
        let lock = NSLock()
        let queue = DispatchQueue.global(qos: .utility)
        // 每 60 秒一个 mat，分批并发 4 路；单批失败不影响整体
        var start = 0
        while start < mats {
            let end = min(start + 4, mats)
            let group = DispatchGroup()
            for m in start..<end {
                group.enter()
                queue.async {
                    defer { group.leave() }
                    let items = youkuFetchMat(vid: vid, mat: m, cna: cna, tk: tk, tkEnc: tkEnc)
                    if !items.isEmpty { lock.lock(); out.append(contentsOf: items); lock.unlock() }
                }
            }
            _ = group.wait(timeout: .now() + 20)
            start = end
        }
        out.sort { $0.timeMs < $1.timeMs }
        return out
    }

    private static func youkuFetchMat(vid: String, mat: Int, cna: String, tk: String, tkEnc: String) -> [BiliDanmaku.Item] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let json = "{\"ctime\":\(now),\"ctype\":\(DanmakuManifest.youkuCtype),\"cver\":\"\(DanmakuManifest.youkuCver)\",\"guid\":\"\(cna)\",\"mat\":\(mat),\"mcount\":1,\"pid\":0,\"sver\":\"3.1.0\",\"type\":1,\"vid\":\"\(vid)\"}"
        let b64 = Data(json.utf8).base64EncodedString()
        let msgSign = md5(b64 + DanmakuManifest.youkuSalt)
        let data = String(json.dropLast()) + ",\"msg\":\"\(b64)\",\"sign\":\"\(msgSign)\"}"
        let t = Int64(Date().timeIntervalSince1970 * 1000)
        let sign = md5(String(tk.prefix(32)) + "&\(t)&\(DanmakuManifest.youkuAppKey)&\(data)")
        let q = "jsv=\(DanmakuManifest.youkuJsv)&appKey=\(DanmakuManifest.youkuAppKey)&t=\(t)&sign=\(sign)&api=mopen.youku.danmu.list&v=1.0&type=originaljson&dataType=jsonp&timeout=20000&jsonpIncPrefix=utility"
        let headers = [
            "User-Agent": youkuUA,
            "Referer": "https://v.youku.com",
            "Content-Type": "application/x-www-form-urlencoded",
            "Cookie": "_m_h5_tk=\(tk); _m_h5_tk_enc=\(tkEnc);"
        ]
        let resp = Net.request(DanmakuManifest.youkuCommentsUrl + "?" + q, method: "POST", headers: headers,
                               body: ("data=" + enc(data)).data(using: .utf8), timeout: 8)
        guard let outer = parseJSON(resp.body),
              let outerData = outer["data"] as? [String: Any],
              let innerText = outerData["result"] as? String,
              let inner = parseJSON(innerText),
              let innerData = inner["data"] as? [String: Any],
              let list = innerData["result"] as? [[String: Any]] else { return [] }
        var out: [BiliDanmaku.Item] = []
        for o in list {
            let text = str(o, "content").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let ms = Int64(str(o, "playat")) ?? 0
            var color = 0xFFFFFF
            var mode = 1
            if let pj = parseJSON(str(o, "propertis")) {
                if let c = pj["color"] as? NSNumber { color = c.intValue & 0xFFFFFF }
                let pos = (pj["pos"] as? NSNumber)?.intValue ?? 0
                if pos == 1 { mode = 5 } else if pos == 2 { mode = 4 }
            }
            out.append(BiliDanmaku.Item(timeMs: ms, mode: mode, color: 0xFF000000 | color, fontSize: 25, text: text))
        }
        return out
    }

    // MARK: - 自动匹配 + 两级择优

    /// 自动匹配当前夸克片源的弹幕（两级择优）
    static func autoMatch(title: String, pagePart: String, pageIndex: Int, durationSec: Int, keywordOverride: String? = nil) -> AutoResult? {
        let keyTitle = title.isEmpty ? pagePart : title
        // keywordOverride：夸克片源沿目录链找到的真片名（与手动搜索页一致），避免 res.title 是
        // 「夸克视频」/季目录/带噪声文件名导致自动匹配搜不到作品；缓存 key 仍用原 title，不打架
        let keyword = cleanKeyword(keywordOverride ?? (keyTitle.count >= 2 ? keyTitle : pagePart))
        if keyword.count < 2 { return nil }
        let epNo = extractEpisodeNo(pagePart) ?? extractEpisodeNo(keyTitle) ?? pageIndex
        let seasonNo = {
            let s = extractSeasonNo(pagePart)
            return s > 0 ? s : extractSeasonNo(keyTitle)
        }()
        let sources = enabledSources()
        if sources.isEmpty { return nil }

        // 1) 命中缓存的手动/上次匹配 → 直接按缓存的 episodeId 拉弹幕，零搜索
        if let cached = LocalStore.shared.danmakuMatchState(title: title, page: pageIndex, pagePart: pagePart),
           let src = sources.first(where: { $0.id == cached.sourceId }) {
            let kind = src.isBili ? "bili_video" : (src.isBuiltin ? src.id : "custom")
            let hit = SearchHit(sourceId: src.id, sourceName: src.name, animeId: cached.animeId,
                                title: cached.animeTitle, subtitle: "", kind: kind)
            let items = applyOffset(comments(src, hit: hit, ep: EpisodeHit(episodeId: cached.episodeId, title: cached.episodeTitle)),
                                    offsetSec: cached.offsetSec)
            if !items.isEmpty {
                return AutoResult(items: items, state: cached, sourceName: "\(src.name) · \(cached.episodeTitle)", fromCache: true)
            }
        }

        // 2) 第一级：B站 + 自建源，择优
        var t1: [AutoResult] = []
        for src in sources where !src.isBuiltin {
            if let r = matchOne(src, keyword: keyword, epNo: epNo, seasonNo: seasonNo, durationSec: durationSec) { t1.append(r) }
        }
        if !t1.isEmpty {
            let bili = t1.first { $0.state.sourceId == "bili" }
            let bestOther = t1.filter { $0.state.sourceId != "bili" }.max { $0.items.count < $1.items.count }
            if let b = bili, let o = bestOther {
                return b.items.count >= o.items.count ? b : o
            }
            return bili ?? bestOther
        }

        // 3) 第二级：内置兜底源并发跑，相似度优先、接近时比条数
        let tier2 = sources.filter { $0.isBuiltin }
        if tier2.isEmpty { return nil }
        var t2: [AutoResult] = []
        let group = DispatchGroup()
        let lock = NSLock()
        let queue = DispatchQueue.global(qos: .utility)
        for src in tier2 {
            group.enter()
            queue.async {
                defer { group.leave() }
                if let r = matchOne(src, keyword: keyword, epNo: epNo, seasonNo: seasonNo, durationSec: durationSec) {
                    lock.lock(); t2.append(r); lock.unlock()
                }
            }
        }
        _ = group.wait(timeout: .now() + 12)
        if t2.isEmpty { return nil }
        // 相似度优先（差 ≥ 0.1 选更像），接近时才比条数；显式遍历避免 max(by:) 语义陷阱
        var best = t2[0]
        for c in t2.dropFirst() {
            if c.sim - best.sim >= 0.1 {
                best = c
            } else if best.sim - c.sim < 0.1 && c.items.count > best.items.count {
                best = c
            }
        }
        return best
    }

    /// 单个源走完整三段式 + 相似度/集号/时长校验
    private static func matchOne(_ src: Source, keyword: String, epNo: Int, seasonNo: Int, durationSec: Int) -> AutoResult? {
        let hits = search(src, keyword: keyword)
        if hits.isEmpty { return nil }
        // 季号加权：Emby 命名 S02E05 时，同季作品 +0.35、明确错季 -0.35、标题无季号不惩罚
        let score: (SearchHit) -> Double = { h in
            let hs = extractSeasonNo(h.title)
            let bonus = seasonNo > 0 ? (hs == seasonNo ? 0.35 : (hs > 0 ? -0.35 : 0)) : 0
            return similarity(keyword, h.title) + bonus
        }
        guard let bestHit = hits.max(by: { score($0) < score($1) }) else { return nil }
        let sim = similarity(keyword, bestHit.title)
        if sim < 0.26 { return nil }
        let eps = episodes(src, hit: bestHit)
        if eps.isEmpty { return nil }
        // 集号对齐：优先按提取到的集号，其次按 index，最后回退第一集（仅单集时）
        guard let ep = eps.first(where: { $0.index == epNo })
                ?? eps.first(where: { extractEpisodeNo($0.title) == epNo })
                ?? (eps.count == 1 ? eps[0] : nil) else { return nil }
        let items = comments(src, hit: bestHit, ep: ep)
        if items.isEmpty { return nil }
        // 时长校验：弹幕时间明显超出本集时长太多，判为配错
        if durationSec > 60 {
            let maxDmSec = items.map { $0.timeMs }.max() ?? 0
            if Int64(maxDmSec) > Int64(durationSec) * 1000 * 3 / 2 + 120_000 { return nil }
        }
        let st = LocalStore.DanmakuMatchState(sourceId: src.id, animeId: bestHit.animeId,
                                              animeTitle: bestHit.title, episodeId: ep.episodeId,
                                              episodeTitle: ep.title, offsetSec: 0)
        return AutoResult(items: items, state: st, sourceName: "\(src.name) · \(ep.title)", sim: sim)
    }

    // MARK: - 工具

    private static let noiseTokens = [
        "2160p", "1440p", "1080p", "720p", "480p", "360p", "4k", "2k", "8k",
        "60fps", "50fps", "30fps", "24fps", "fps",
        "WEB-DL", "WEBRip", "BluRay", "BDRip", "BDRemux", "REMUX", "HDTV", "H.264", "H.265", "H264", "H265",
        "x264", "x265", "HEVC", "AVC", "AAC", "FLAC", "DTS-HD.MA.5.1", "DTS-HD", "DTS", "TrueHD", "Atmos",
        "10bit", "8bit", "HDR10+", "HDR10", "HDR", "DV", "Dolby", "杜比视界", "杜比", "臻彩",
        "CHS", "CHT", "GB", "BIG5", "国配", "国语", "粤语", "国粤", "中字", "简繁", "双语",
        "无水印", "无修", "未删减", "高清", "超清", "全高清", "全集", "全季", "完结", "独播", "会员"
    ]

    /// 清洗文件名，提取用于搜索的纯文字片名（不含扩展名、分辨率、年份、时长、帧率、画质、字幕组、集号）
    static func cleanKeyword(_ raw: String) -> String {
        var s = (raw as NSString).lastPathComponent
        s = s.replacingOccurrences(of: "\\.[A-Za-z0-9]{2,4}$", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\[[^\\]]*\\]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "【[^】]*】|\\([^)]{0,40}\\)", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)(?<!\\d)\\d{1,2}:\\d{2}(?::\\d{2})?(?!\\d)", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)[Ss]\\d{1,2}[Ee]\\d{1,3}", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "第\\s*\\d+\\s*[集话回期]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)\\bEP?\\s*\\d{1,3}\\b", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z0-9])(?:19|20)\\d{2}(?![A-Za-z0-9])", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)\\b\\d{3,4}[pP]\\d{0,2}\\b|\\b[248][kK]\\d{0,2}\\b", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)\\b\\d{2,3}fps\\b", with: " ", options: .regularExpression)
        for t in noiseTokens {
            s = s.replacingOccurrences(of: "(?i)(?<![A-Za-z0-9])\(NSRegularExpression.escapedPattern(for: t))(?![A-Za-z0-9])",
                                       with: " ", options: .regularExpression)
        }
        // 末尾集号 .01（须在噪声词后，避免误伤 5.1 音轨）
        s = s.replacingOccurrences(of: "(?i)[._\\-\\s]\\d{1,3}[._\\-\\s]*(?=\\.[A-Za-z0-9]{2,4}|$)", with: " ", options: .regularExpression)
        return s.replacingOccurrences(of: "[._\\-+]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 提取季号（1-based）；0 表示无季号。支持 S02E05 / s2 e5 / 2x05 / Season 2 / 第2季 / 第二季
    static func extractSeasonNo(_ raw: String) -> Int {
        let s = (raw as NSString).lastPathComponent
        func firstPos(_ pattern: String) -> Int {
            guard let m = regexFirst(pattern, s), let n = Int(m[1]), n > 0 else { return 0 }
            return n
        }
        let v = firstPos("(?i)[Ss](\\d{1,2})[\\s._\\-]*[Ee]\\d{1,3}")
        if v > 0 { return v }
        let v2 = firstPos("(?i)\\bSeason\\s*(\\d{1,2})\\b")
        if v2 > 0 { return v2 }
        let v3 = firstPos("(?<!\\d)(\\d{1,2})x\\d{2,3}(?!\\d)")
        if v3 > 0 { return v3 }
        let v4 = firstPos("第\\s*(\\d{1,2})\\s*季")
        if v4 > 0 { return v4 }
        let cn = ["", "一", "二", "三", "四", "五", "六", "七", "八", "九", "十"]
        if let m = regexFirst("第([一二三四五六七八九十])\\s*季", s) {
            let idx = cn.firstIndex(of: m[1]) ?? 0
            if idx > 0 { return idx }
        }
        return 0
    }

    /// 提取集号（1-based）
    static func extractEpisodeNo(_ raw: String) -> Int? {
        let s = (raw as NSString).lastPathComponent
        func firstGroup(_ pattern: String) -> Int? {
            guard let m = regexFirst(pattern, s), let n = Int(m[1]) else { return nil }
            return n
        }
        return firstGroup("(?i)[Ss]\\d{1,2}[Ee](\\d{1,3})")
            ?? firstGroup("第\\s*(\\d+)\\s*[集话回期]")
            ?? firstGroup("(?i)\\bEP?\\s*(\\d{1,3})\\b")
            ?? firstGroup("[._\\-\\s](\\d{2,3})[._\\-\\s]*(?:\\.[A-Za-z0-9]{2,4}|$)")
    }

    /// 自动匹配到的弹幕集数与当前视频可能不是同一集时给出提示（保守：只在双方都能可靠解析出
    /// 集号且明确不相等时才提示，拿不准返回 nil——避免「第1话 / 01 / 第一集」这类写法差异误报）
    static func episodeMismatch(pageIndex: Int, pagePart: String, title: String, episodeTitle: String) -> String? {
        let want = extractEpisodeNo(pagePart) ?? extractEpisodeNo(title) ?? pageIndex
        guard let got = extractEpisodeNo(episodeTitle) else { return nil }
        if got != want {
            return "匹配到的弹幕是「\(episodeTitle)」，可能不是当前这一集，可在弹幕面板手动选集"
        }
        return nil
    }

    private static func regexFirst(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { ns.substring(with: m.range(at: $0)) }
    }

    /// 时间偏移（秒）应用到弹幕
    static func applyOffset(_ items: [BiliDanmaku.Item], offsetSec: Int) -> [BiliDanmaku.Item] {
        if offsetSec == 0 { return items }
        let delta = Int64(offsetSec) * 1000
        return items.map { BiliDanmaku.Item(timeMs: max(0, $0.timeMs + delta), mode: $0.mode,
                                            color: $0.color, fontSize: $0.fontSize, text: $0.text) }
    }

    /// 标题相似度（0~1）
    static func similarity(_ a: String, _ b: String) -> Double {
        let na = norm(a), nb = norm(b)
        if na.isEmpty || nb.isEmpty { return 0 }
        if na == nb { return 1 }
        if na.contains(nb) || nb.contains(na) { return 0.85 }
        let ga = bigrams(na), gb = bigrams(nb)
        if ga.isEmpty || gb.isEmpty { return 0 }
        return 2.0 * Double(ga.filter { gb.contains($0) }.count) / Double(ga.count + gb.count)
    }

    private static func norm(_ s: String) -> String {
        var out = s.lowercased()
            .replacingOccurrences(of: "[\\s，。·・\\-_()（）\\[\\]【】《》]+", with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: "(第\\d+集|全集|正片|预告|花絮)", with: "", options: .regularExpression)
        return out
    }

    private static func bigrams(_ s: String) -> Set<String> {
        let chars = Array(s)
        if chars.count < 2 { return [s] }
        var out = Set<String>()
        for i in 0..<(chars.count - 1) { out.insert(String(chars[i...i+1])) }
        return out
    }
}
