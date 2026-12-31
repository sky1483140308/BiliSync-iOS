import Foundation

/** B 站解析：分享文案 -> BV 号 -> cid/分P -> 播放直链（单文件 MP4 / DASH 分轨 + CDN 探测） */
enum BiliParser {
    private static let ua = Net.biliUA
    private static let referer = Net.biliReferer
    private static var buvidCookie: String = ""

    static func extractBvidOrEmpty(_ input: String) -> String {
        do { return try extractBvid(input) } catch { return "" }
    }

    static func extractPage(_ input: String) -> Int {
        let pattern = "[?&]p=(\\d+)"
        if let m = input.range(of: pattern, options: .regularExpression) {
            let digits = input[m].drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
            if let num = Int(String(digits)) { return num }
        }
        return 1
    }

    static func extractBvid(_ input: String) throws -> String {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bv = firstMatch("BV[0-9A-Za-z]{10}", text) { return bv }
        if let short = firstMatch("(?:(?:https?:)?//)?(?:b23\\.tv|bili2233\\.cn)/[0-9A-Za-z]+", text) {
            var url = short
            if !url.hasPrefix("http") { url = "https://" + url }
            let r = Net.request(url, headers: ["User-Agent": ua, "Referer": referer])
            if let bv = firstMatch("BV[0-9A-Za-z]{10}", r.body) { return bv }
            if let av = firstMatch("av(\\d+)", r.body), let n = Int64(String(av.dropFirst(2))) {
                return try avToBv(n)
            }
            // HEAD 兜底看 Location（不跟随重定向）
            let h = Net.request(url, method: "HEAD", headers: ["User-Agent": ua], followRedirects: false)
            if let loc = h.header("Location") {
                if let bv = firstMatch("BV[0-9A-Za-z]{10}", loc) { return bv }
                if let av = firstMatch("av(\\d+)", loc), let n = Int64(String(av.dropFirst(2))) {
                    return try avToBv(n)
                }
            }
            throw ParseException("短链解析失败，请粘贴完整 B 站视频链接（含 BV 号）")
        }
        if let av = firstMatch("av(\\d+)", text), let n = Int64(String(av.dropFirst(2))) {
            return try avToBv(n)
        }
        throw ParseException("没识别出 BV 号，请粘贴 B 站视频链接或分享文案")
    }

    private static func firstMatch(_ pattern: String, _ text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range)
    }

    private static func avToBv(_ aid: Int64) throws -> String {
        guard let json = try? getJson("https://api.bilibili.com/x/web-interface/view?aid=\(aid)", cookie: ""),
              let data = json["data"] as? [String: Any], let bv = data["bvid"] as? String else {
            throw ParseException("av 号转换 BV 失败")
        }
        return bv
    }

    struct ParseException: LocalizedError {
        let msg: String
        init(_ msg: String) { self.msg = msg }
        var errorDescription: String? { msg }
    }

    /** 主入口 */
    static func parse(_ input: String, pageIndex: Int = 1, qn: Int = BiliQuality.q720,
                      cookie: String = "", maxAllowedQn: Int = Int.max) throws -> BiliResult {
        let effQn = min(qn, maxAllowedQn)
        let bvid = try extractBvid(input)
        guard let view = try? getJson("https://api.bilibili.com/x/web-interface/view?bvid=\(bvid)", cookie: cookie) else {
            throw ParseException("获取视频信息失败（网络异常或风控）")
        }
        try checkCode(view, "获取视频信息")
        guard let data = view["data"] as? [String: Any] else { throw ParseException("视频信息为空") }
        let title = data["title"] as? String ?? bvid
        var pages: [BiliPage] = []
        if let arr = data["pages"] as? [[String: Any]] {
            for p in arr {
                let cid = (p["cid"] as? NSNumber)?.int64Value ?? 0
                let pg = p["page"] as? Int ?? 1
                let part = p["part"] as? String ?? "P\(pg)"
                let dur = p["duration"] as? Int ?? 0
                pages.append(BiliPage(cid: cid, page: pg, part: part, duration: dur))
            }
        }
        if pages.isEmpty {
            pages.append(BiliPage(cid: (data["cid"] as? NSNumber)?.int64Value ?? 0, page: 1, part: title, duration: 0))
        }
        let chosen = pages[min(max(0, pageIndex - 1), pages.count - 1)]
        let cover = data["pic"] as? String ?? ""
        let owner = (data["owner"] as? [String: Any])?["name"] as? String ?? ""
        let durationSec = chosen.duration
        // 视频合集（ugc_season）：与分P不同，合集每集是独立 BV 号。仅当当前 BV 确实出现在合集里才启用。
        let (seasonTitle, seasonEpisodes, seasonIndex) = parseSeason(data, currentBvid: bvid)
        func withSeason(_ r: BiliResult) -> BiliResult {
            var x = r
            x.seasonTitle = seasonTitle
            x.seasonEpisodes = seasonEpisodes
            x.seasonIndex = seasonIndex
            return x
        }

        let loggedIn = cookie.contains("SESSDATA=")
        if loggedIn && effQn >= BiliQuality.q1080 {
            if var dash = try? parseDash(bvid, chosen.cid, title, pages, effQn, cookie, cover, owner, durationSec) {
                dash.currentP = chosen.page
                return withSeason(dash)
            }
        }
        do {
            var r = try parseSingle(bvid, chosen.cid, title, pages, min(effQn, BiliQuality.q1080), cookie, cover, owner, durationSec)
            r.currentP = chosen.page
            return withSeason(r)
        } catch {
            if !loggedIn { throw error }
        }
        var r = try parseDash(bvid, chosen.cid, title, pages, effQn, cookie, cover, owner, durationSec)
        r.currentP = chosen.page
        return withSeason(r)
    }

    /// 解析 ugc_season 视频合集：返回 (合集标题, 选集列表, 当前 bvid 的 1-based 序号)；无合集/不在合集内返回空
    private static func parseSeason(_ data: [String: Any], currentBvid: String) -> (String, [SeasonEpisode], Int) {
        guard let season = data["ugc_season"] as? [String: Any] else { return ("", [], 0) }
        let seasonTitle = season["title"] as? String ?? ""
        guard let sectionsRaw = season["sections"] as? [Any] else { return (seasonTitle, [], 0) }
        var episodes: [SeasonEpisode] = []
        var currentIndex = 0
        for secAny in sectionsRaw {
            guard let sec = secAny as? [String: Any], let epArr = sec["episodes"] as? [Any] else { continue }
            for epAny in epArr {
                guard let ep = epAny as? [String: Any] else { continue }
                guard let bv = ep["bvid"] as? String, !bv.isEmpty else { continue }
                let pageObj = ep["page"] as? [String: Any]
                let cid = (pageObj?["cid"] as? NSNumber)?.int64Value ?? (ep["cid"] as? NSNumber)?.int64Value ?? 0
                let epTitle = ep["title"] as? String ?? ""
                let part = pageObj?["part"] as? String ?? ""
                let duration = pageObj?["duration"] as? Int ?? 0
                let idx = episodes.count + 1
                episodes.append(SeasonEpisode(bvid: bv, cid: cid, title: epTitle, part: part, duration: duration, index: idx))
                if bv == currentBvid { currentIndex = idx }
            }
        }
        // 当前视频不在合集内、或合集只有 1 集时，不启用合集选集
        if currentIndex == 0 || episodes.count <= 1 { return ("", [], 0) }
        return (seasonTitle, episodes, currentIndex)
    }

    /// 切换分P专用：直接复用已有 pages 元数据（cid/标题/时长），只请求 playurl 拿直链，
    /// 不再重复请求 view 接口（view 被风控/超时会表现为「有一定概率无法解析分P」）。
    static func parsePage(bvid: String, page: BiliPage, pages: [BiliPage], title: String,
                          cover: String = "", owner: String = "", qn: Int = BiliQuality.q720,
                          cookie: String = "", maxAllowedQn: Int = Int.max) throws -> BiliResult {
        let effQn = min(qn, maxAllowedQn)
        let chosen = page
        let durationSec = chosen.duration
        let loggedIn = cookie.contains("SESSDATA=")
        if loggedIn && effQn >= BiliQuality.q1080 {
            if var dash = try? parseDash(bvid, chosen.cid, title, pages, effQn, cookie, cover, owner, durationSec) {
                dash.currentP = chosen.page
                return dash
            }
        }
        do {
            var r = try parseSingle(bvid, chosen.cid, title, pages, min(effQn, BiliQuality.q1080), cookie, cover, owner, durationSec)
            r.currentP = chosen.page
            return r
        } catch {
            if !loggedIn { throw error }
        }
        var r = try parseDash(bvid, chosen.cid, title, pages, effQn, cookie, cover, owner, durationSec)
        r.currentP = chosen.page
        return r
    }

    static func searchFirstVideo(_ keyword: String) -> String? {
        let url = "https://api.bilibili.com/x/web-interface/search/type?search_type=video&page=1&keyword=" +
            (keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")
        guard let json = Net.json(url, headers: ["User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
                                                 "Referer": "https://search.bilibili.com/"]),
              json["code"] as? Int == 0,
              let arr = (json["data"] as? [String: Any])?["result"] as? [[String: Any]] else { return nil }
        for el in arr {
            if let bv = el["bvid"] as? String, firstMatch("^BV[0-9A-Za-z]{10}$", bv) != nil { return bv }
        }
        return nil
    }

    /// AVPlayer 内核专用：请求 mp4 合流（durl）直链。B 站 DASH 视频/音频分离双流
    /// AVPlayer 无法合流（VLC 用 input-slave），AV 内核下 B 站片源统一走此路径。
    static func parseMuxed(_ bvid: String, _ cid: Int64, _ title: String, _ pages: [BiliPage],
                           _ qn: Int, _ cookie: String, _ cover: String, _ owner: String,
                           _ durationSec: Int) throws -> BiliResult {
        try parseSingle(bvid, cid, title, pages, qn, cookie, cover, owner, durationSec)
    }

    private static func parseSingle(_ bvid: String, _ cid: Int64, _ title: String, _ pages: [BiliPage],
                                    _ qn: Int, _ cookie: String, _ cover: String, _ owner: String,
                                    _ durationSec: Int) throws -> BiliResult {
        let pcQn = min(max(qn, BiliQuality.q360), BiliQuality.q1080)
        let pcUrl = "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=\(pcQn)&fnval=1&fnver=0&fourk=1&platform=pc&high_quality=1"
        let html5Url = "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=\(min(BiliQuality.q720, qn))&fnval=3&fnver=0&platform=html5&high_quality=1"
        var lastErr: Error = ParseException("没有拿到直链（可能需要登录或该视频限制）")
        for (url, ck) in [(pcUrl, cookie), (html5Url, "")] {
            do {
                guard let play = try? getJson(url, cookie: ck) else { continue }
                try checkCode(play, "获取播放直链")
                guard let pdata = play["data"] as? [String: Any], let durl = pdata["durl"] as? [[String: Any]], !durl.isEmpty else { continue }
                if durl.count > 1 && !cookie.isEmpty { throw ParseException("单文件多段分片") }
                let first = durl[0]
                var cands: [String] = []
                if let u = first["url"] as? String, !u.isEmpty { cands.append(u) }
                if let backups = first["backup_url"] as? [String] ?? first["backupUrl"] as? [String] {
                    cands.append(contentsOf: backups.filter { !$0.isEmpty })
                }
                if cands.isEmpty { continue }
                let probed = pickReachable(cands)
                let chosen = probed.isEmpty ? pickBestCandidate(cands) : probed
                if chosen.isEmpty { continue }
                let quality = pdata["quality"] as? Int ?? pcQn
                let accept = pdata["accept_quality"] as? [Int] ?? [64, 32, 16]
                return BiliResult(bvid: bvid, cid: cid, title: title, pages: pages, playUrl: chosen,
                                  videoUrl: nil, audioUrl: nil, isDash: false, quality: quality,
                                  acceptQuality: accept, cover: cover, owner: owner, durationSec: durationSec,
                                  httpReferrer: referer, httpUserAgent: ua)
            } catch {
                if let pe = error as? ParseException, pe.msg == "单文件多段分片" { throw pe }
                lastErr = error
            }
        }
        throw lastErr
    }

    private static func parseDash(_ bvid: String, _ cid: Int64, _ title: String, _ pages: [BiliPage],
                                  _ qn: Int, _ cookie: String, _ cover: String, _ owner: String,
                                  _ durationSec: Int) throws -> BiliResult {
        let fnval = qn >= BiliQuality.q4K ? 144 : 16
        var accept = [80, 64, 32, 16]
        var fallbackVUrl = ""
        var fallbackAudio = ""
        var fallbackQuality = qn
        var lastError: Error? = nil
        for _ in 0..<3 {
            do {
                let url = "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=\(qn)&fnval=\(fnval)&fnver=0&fourk=1&platform=pc&high_quality=1"
                guard let play = try? getJson(url, cookie: cookie) else { continue }
                try checkCode(play, "获取 DASH 播放地址")
                guard let pdata = play["data"] as? [String: Any] else { continue }
                if let acc = pdata["accept_quality"] as? [Int] { accept = acc }
                guard let dash = pdata["dash"] as? [String: Any] else {
                    return try parseSingle(bvid, cid, title, pages, qn, cookie, cover, owner, durationSec)
                }
                let videos = (dash["video"] as? [[String: Any]]) ?? []
                if videos.isEmpty { throw ParseException("DASH 无视频轨") }
                let ordered = videos.filter { ($0["id"] as? Int ?? 0) <= qn }
                    .sorted { a, b in
                        let ai = a["id"] as? Int ?? 0, bi = b["id"] as? Int ?? 0
                        if ai != bi { return ai > bi }
                        let ah = (a["codecs"] as? String ?? "").hasPrefix("avc1") ? 0 : 1
                        let bh = (b["codecs"] as? String ?? "").hasPrefix("avc1") ? 0 : 1
                        return ah < bh
                    }
                let tracks = ordered.isEmpty ? videos.sorted { ($0["id"] as? Int ?? 0) > ($1["id"] as? Int ?? 0) } : ordered
                for t in tracks.prefix(4) {
                    let u = pickReachable(trackCandidates(t))
                    if u.isEmpty { continue }
                    if !isPcdnUrl(u) {
                        let aUrl = pickAudioBest(dash["audio"] as? [[String: Any]])
                        let quality = t["id"] as? Int ?? pdata["quality"] as? Int ?? qn
                        return BiliResult(bvid: bvid, cid: cid, title: title, pages: pages, playUrl: "",
                                          videoUrl: u, audioUrl: aUrl.isEmpty ? nil : aUrl, isDash: true,
                                          quality: quality, acceptQuality: accept, cover: cover,
                                          owner: owner, durationSec: durationSec,
                                          httpReferrer: referer, httpUserAgent: ua)
                    }
                    if fallbackVUrl.isEmpty {
                        fallbackVUrl = u
                        fallbackQuality = t["id"] as? Int ?? qn
                        fallbackAudio = pickAudioBest(dash["audio"] as? [[String: Any]])
                    }
                }
            } catch { lastError = error }
        }
        if !fallbackVUrl.isEmpty {
            return BiliResult(bvid: bvid, cid: cid, title: title, pages: pages, playUrl: "",
                              videoUrl: fallbackVUrl, audioUrl: fallbackAudio.isEmpty ? nil : fallbackAudio,
                              isDash: true, quality: fallbackQuality, acceptQuality: accept,
                              cover: cover, owner: owner, durationSec: durationSec,
                              httpReferrer: referer, httpUserAgent: ua)
        }
        if qn > BiliQuality.q720 {
            return try parseDash(bvid, cid, title, pages, BiliQuality.q720, cookie, cover, owner, durationSec)
        }
        if let e = lastError { throw e }
        return try parseSingle(bvid, cid, title, pages, qn, cookie, cover, owner, durationSec)
    }

    private static func pickAudioBest(_ audios: [[String: Any]]?) -> String {
        guard let list = audios?.sorted(by: { (($0["bandwidth"] as? NSNumber)?.int64Value ?? 0) > (($1["bandwidth"] as? NSNumber)?.int64Value ?? 0) }) else { return "" }
        var pcdn = ""
        for t in list.prefix(6) {
            let u = pickReachable(trackCandidates(t))
            if u.isEmpty { continue }
            if !isPcdnUrl(u) { return u }
            if pcdn.isEmpty { pcdn = u }
        }
        return pcdn
    }

    private static func trackCandidates(_ track: [String: Any]) -> [String] {
        var cands: [String] = []
        if let base = track["baseUrl"] as? String ?? track["base_url"] as? String, !base.isEmpty { cands.append(base) }
        if let backups = track["backupUrl"] as? [String] ?? track["backup_url"] as? [String] {
            cands.append(contentsOf: backups.filter { !$0.isEmpty })
        }
        return Array(Set(cands))
    }

    private static func isPcdnUrl(_ u: String) -> Bool {
        guard let rest = u.components(separatedBy: "://").dropFirst().first else { return false }
        let h = rest.components(separatedBy: "/").first?.lowercased() ?? ""
        if h.isEmpty { return false }
        if h.contains("mcdn") || h.contains("mountaintoys") || h.contains("pcdn") || h.contains("szbdyd") || h.contains("dvh") { return true }
        let port = h.components(separatedBy: ":").dropFirst().first ?? ""
        return !port.isEmpty && port != "443" && port != "80"
    }

    /** 并发探测候选地址，普通 CDN 中耗时最低者优先，全部失败才退回可达 PCDN */
    private static func pickReachable(_ cands: [String]) -> String {
        let arr = Array(Array(Set(cands)).sorted { !isPcdnUrl($0) && isPcdnUrl($1) }.prefix(6))
        if arr.isEmpty { return "" }
        final class Box { var ms: Int64 = -2 }
        let boxes = (0..<arr.count).map { _ in Box() }
        DispatchQueue.concurrentPerform(iterations: arr.count) { i in
            boxes[i].ms = Net.probeLatency(arr[i])
        }
        var bestIdx = -1, bestLat = Int64.max, bestPcdnIdx = -1, bestPcdnLat = Int64.max
        for i in arr.indices {
            let l = boxes[i].ms
            if l < 0 { continue }
            if !isPcdnUrl(arr[i]) {
                if l < bestLat { bestLat = l; bestIdx = i }
            } else if l < bestPcdnLat { bestPcdnLat = l; bestPcdnIdx = i }
        }
        let hit = bestIdx >= 0 ? bestIdx : bestPcdnIdx
        return hit >= 0 ? arr[hit] : ""
    }

    private static func pickBestCandidate(_ cands: [String]) -> String {
        cands.first { !isPcdnUrl($0) } ?? cands.first ?? ""
    }

    private static let buvidLock = NSLock()
    private static func ensureBuvid(forceRefresh: Bool = false) -> String {
        buvidLock.lock()
        defer { buvidLock.unlock() }
        if !forceRefresh && !buvidCookie.isEmpty { return buvidCookie }
        let r = Net.json("https://api.bilibili.com/x/frontend/finger/spi", headers: [
            "User-Agent": ua, "Referer": referer, "Origin": "https://www.bilibili.com",
            "Accept": "application/json, text/plain, */*"
        ])
        if let d = r?["data"] as? [String: Any], let b3 = d["b_3"] as? String, !b3.isEmpty {
            let b4 = d["b_4"] as? String ?? ""
            buvidCookie = "buvid3=\(b3)" + (b4.isEmpty ? "" : "; buvid4=\(b4)")
        }
        return buvidCookie
    }

    /** 请求 B 站 JSON 接口，412 风控时补 buvid 指纹重试一次 */
    private static func getJson(_ url: String, cookie: String) throws -> [String: Any] {
        for attempt in 1...2 {
            var ck = cookie
            let bv = ensureBuvid(forceRefresh: attempt > 1)
            if !bv.isEmpty { ck = ck.isEmpty ? bv : "\(ck); \(bv)" }
            var h = ["User-Agent": ua, "Referer": referer, "Origin": "https://www.bilibili.com",
                     "Accept": "application/json, text/plain, */*"]
            if !ck.isEmpty { h["Cookie"] = ck }
            let r = Net.request(url, headers: h)
            let trimmed = r.body.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \n\r\t"))
            if trimmed.hasPrefix("{"), let d = r.body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                return obj
            }
            if attempt == 1 { continue }
            let isHtml = trimmed.hasPrefix("<")
            let hint: String
            if r.code == 412 { hint = "B 站风控拦截（HTTP 412），请稍后重试或切换网络" }
            else if isHtml && (200..<400).contains(r.code) { hint = "B 站返回了验证/拦截页面（可能被风控或当前网络被劫持），请稍后重试或切换 WiFi/流量" }
            else if isHtml { hint = "B 站返回了网页而不是数据（HTTP \(r.code)），请检查网络后重试" }
            else if r.body.isEmpty { hint = "B 站接口返回空响应（HTTP \(r.code)），请检查网络后重试" }
            else { hint = "B 站接口返回了非 JSON 数据（HTTP \(r.code)）" }
            throw ParseException(hint)
        }
        throw ParseException("B 站接口请求失败")
    }

    private static func checkCode(_ json: [String: Any], _ what: String) throws {
        let code = json["code"] as? Int ?? -1
        if code != 0 {
            throw ParseException("\(what) 失败（code=\(code)，\(json["message"] as? String ?? "")）")
        }
    }
}

