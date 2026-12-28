import Foundation

/**
 * 夸克网盘「我的网盘」解析：登录态 Cookie 列目录 + 取会员 HLS 直链。
 * - 列目录：GET  https://drive-pc.quark.cn/1/clouddrive/file/sort?pr=ucpro&fr=pc&pdir_fid=<fid>&_page=1&_size=50
 * - 会员播放：POST https://drive-pc.quark.cn/1/clouddrive/file/v2/play?pr=ucpro&fr=pc
 *   → SVIP 转码 HLS（m3u8，H.264，满速，这才是会员权益真正生效的线路）
 * - 兜底下载：POST .../download → 仅当 v2/play 无就绪转码档时才退回原文件直链
 */
enum QuarkParser {
    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.20.0 Chrome/112.0.0.0 Safari/537.36 Channel/pckk_other_ch"
    static let referer = "https://pan.quark.cn/"
    private static let base = "https://drive-pc.quark.cn/1/clouddrive/file"
    private static let videoExts = Set(["mp4", "mkv", "avi", "mov", "flv", "webm", "m4v", "ts", "wmv", "rmvb", "mpg", "mpeg"])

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

    static func getDownloadUrl(_ cookie: String, fid: String, prefer: String = "4k") throws -> PlayLink {
        let ck = cleanCookie(cookie)
        if ck.isEmpty { throw NSError(domain: "Quark", code: 1, userInfo: [NSLocalizedDescriptionKey: "请先填写夸克网盘 Cookie"]) }
        if let hls = try? tryV2Play(ck, fid: fid, prefer: prefer) { return hls }
        return PlayLink(url: try downloadRaw(ck, fid: fid), durationSec: 0, resolution: "raw", isHls: false)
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
        let order = [prefer, "4k", "super", "high", "low", "normal"]
        let chosen: (String, [String: Any]) = order.compactMap { r in candidates.first(where: { $0.0 == r }) }.first ?? candidates[0]
        let dur = (chosen.1["duration"] as? NSNumber)?.intValue ?? 0
        return PlayLink(url: chosen.1["url"] as? String ?? "", durationSec: dur, resolution: chosen.0, isHls: true)
    }

    /** 兜底：原文件下载直链 */
    private static func downloadRaw(_ ck: String, fid: String) throws -> String {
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
        return dl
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
}
