import Foundation

/**
 * 弹幕源热更新清单（对齐 Danmaku Anywhere 清单化 + 远端热更新，轻量：清单是参数，执行器仍是原生三段式）。
 * 四级回退：内置基线 → 本地缓存 → 远端源（Gitee 主 / 用户自定义）→ 内置基线。
 * 全程静默：拉取失败/超时/解析失败一律回退，绝不阻断搜索或播放。
 */
enum DanmakuManifest {
    static let builtinJson = """
    {
      "version": 3,
      "updated": "2027-01-01",
      "endpoints": {
        "iqiyi": {
          "search": "https://search.video.iqiyi.com/o?if=html5&key={kw}&pageNum=1&pageSize=10",
          "episodes": "https://pcw-api.iqiyi.com/albums/album/avlistinfo?aid={aid}&page=1&size=100",
          "comments": "https://cmts.iqiyi.com/bullet/{a}/{b}/{tvid}_300_{page}.z",
          "validDocType": "1", "ugcSourceType": "2", "maxPages": 45
        },
        "tencent": {
          "search": "https://pbaccess.video.qq.com/trpc.videosearch.mobile_search.MultiTerminalSearch/MbSearch?vplatform=2",
          "episodes": "https://pbaccess.video.qq.com/trpc.universal_backend_service.page_server_rpc.PageServer/GetPageData?video_appid=3000010&vversion_name=8.2.96&vversion_platform=2",
          "commentBase": "https://dm.video.qq.com/barrage",
          "searchVersion": "25071701", "validPlaySite": "qq"
        },
        "renren": {
          "apiBase": "https://api.gorafie.com",
          "dmBase": "https://static-dm.qwdjapp.com",
          "salt": "cf65GPholnICgyw1xbrpA79XVkizOdMq"
        },
        "youku": {
          "search": "https://search.youku.com/api/search?keyword={kw}&site=1&categories=0&ftype=0&ob=0&pg={pg}",
          "episodes": "https://openapi.youku.com/v2/shows/videos.json?client_id=53e6cc67237fc59a&package=com.huawei.hwvplayer.youku&ext=show&show_id={sid}&page={page}&count={count}",
          "videoInfo": "https://openapi.youku.com/v2/videos/show.json?client_id=53e6cc67237fc59a&package=com.huawei.hwvplayer.youku&ext=show&video_id={vid}",
          "token": "https://acs.youku.com/h5/mtop.com.youku.aplatform.weakget/1.0/?jsv=2.5.1&appKey=24679788",
          "comments": "https://acs.youku.com/h5/mopen.youku.danmu.list/1.0/",
          "appKey": "24679788", "salt": "MkmC9SoIw6xCkSKHhJ7b5D2r51kBiREr",
          "ctype": "10004", "cver": "v1.0", "jsv": "2.5.6", "maxMats": "120"
        }
      },
      "filter": {
        "ugcTitleMarks": ["解锁","一口气看完","精讲","高光片段","深度解读","深度解析","解说","吐槽","盘点","混剪","名场面","片花","预告","花絮","#","鹅滴神片"],
        "iqiyiValidChannels": ["电视剧","电影","纪录片","动漫","综艺","剧集","少儿","戏曲","动画片","剧场"],
        "renrenValidClassify": ["电视剧","剧集","电影","纪录片","综艺","动漫","动画","短剧","微短剧","戏曲","少儿"],
        "youkuSkipTitleMarks": ["中配版","抢先看","非正片","解读","揭秘","赏析","《"]
      }
    }
    """

    private static let lock = NSLock()
    private static var current: [String: Any] = parse(builtinJson) ?? [:]

    static var remoteUrl: String {
        get { UserDefaults.standard.string(forKey: "dm_manifest_url")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "dm_manifest_url") }
    }

    private static var cachePath: String {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("dm_manifest.json").path
    }

    static var version: Int { (current["version"] as? Int) ?? 1 }
    static var updated: String { current["updated"] as? String ?? "" }

    /// 启动加载缓存并后台静默拉远端
    static func loadInitial() {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: cachePath)),
           let text = String(data: data, encoding: .utf8),
           let cached = parse(text), healthy(cached), ver(cached) >= version {
            lock.lock(); current = cached; lock.unlock()
        }
        // 首次启动把默认清单地址回填到设置（设置页直接显示，不再留空）
        if remoteUrl.isEmpty, let first = defaultUrls.first { remoteUrl = first }
        DispatchQueue.global(qos: .utility).async { _ = refresh() }
    }

    /// 内置默认清单地址（用户未填地址时自动使用；主：ghproxy 镜像国内直连，备：GitHub raw）
    static let defaultUrls: [String] = [
        "https://ghproxy.net/https://raw.githubusercontent.com/sky1483140308/BiliSync-Manifest/main/danmaku-manifest.json",
        "https://raw.githubusercontent.com/sky1483140308/BiliSync-Manifest/main/danmaku-manifest.json"
    ]

    /// 拉远端；仅版本更高且结构完整时原子替换缓存与内存
    @discardableResult
    static func refresh() -> Bool {
        var urls: [String] = []
        let custom = remoteUrl
        if !custom.isEmpty { urls.append(custom) }
        for u in defaultUrls where !urls.contains(u) { urls.append(u) }
        for url in urls {
            let r = Net.request(url, timeout: 6)
            guard r.ok, let d = parse(r.body), healthy(d), ver(d) > version else { continue }
            do {
                try r.body.write(toFile: cachePath + ".tmp", atomically: true, encoding: .utf8)
                if FileManager.default.fileExists(atPath: cachePath) {
                    try FileManager.default.removeItem(atPath: cachePath)
                }
                try FileManager.default.moveItem(atPath: cachePath + ".tmp", toPath: cachePath)
            } catch { continue }
            lock.lock(); current = d; lock.unlock()
            return true
        }
        return false
    }

    private static func parse(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }
    private static func ver(_ o: [String: Any]) -> Int { o["version"] as? Int ?? 0 }
    private static func healthy(_ d: [String: Any]) -> Bool {
        guard let eps = d["endpoints"] as? [String: Any],
              let f = d["filter"] as? [String: Any],
              let marks = f["ugcTitleMarks"] as? [String], !marks.isEmpty else { return false }
        return eps["iqiyi"] != nil && eps["tencent"] != nil && eps["renren"] != nil
    }

    // ===== 便捷取值（带内置兜底）=====
    private static func ep(_ src: String, _ key: String, _ fallback: String) -> String {
        let v = (current["endpoints"] as? [String: Any])?[src] as? [String: Any]
        return (v?[key] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }
    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
    private static func strArr(_ key: String, _ fallback: [String]) -> [String] {
        let a = (current["filter"] as? [String: Any])?[key] as? [String]
        return (a?.isEmpty == false ? a : nil) ?? fallback
    }

    static let defaultUgcMarks = ["解锁","一口气看完","精讲","高光片段","深度解读","深度解析","解说","吐槽","盘点","混剪","名场面","片花","预告","花絮","#","鹅滴神片"]
    static let defaultIqiyiChannels = ["电视剧","电影","纪录片","动漫","综艺","剧集","少儿","戏曲","动画片","剧场"]
    static let defaultRenrenClassify = ["电视剧","剧集","电影","纪录片","综艺","动漫","动画","短剧","微短剧","戏曲","少儿"]

    static func iqiyiSearchUrl(_ kw: String) -> String {
        ep("iqiyi", "search", "https://search.video.iqiyi.com/o?if=html5&key={kw}&pageNum=1&pageSize=10")
            .replacingOccurrences(of: "{kw}", with: enc(kw))
    }
    static func iqiyiEpisodesUrl(_ aid: String) -> String {
        ep("iqiyi", "episodes", "https://pcw-api.iqiyi.com/albums/album/avlistinfo?aid={aid}&page=1&size=100")
            .replacingOccurrences(of: "{aid}", with: enc(aid))
    }
    static func iqiyiCommentsUrl(_ a: String, _ b: String, _ tvid: String, _ page: Int) -> String {
        ep("iqiyi", "comments", "https://cmts.iqiyi.com/bullet/{a}/{b}/{tvid}_300_{page}.z")
            .replacingOccurrences(of: "{a}", with: a).replacingOccurrences(of: "{b}", with: b).replacingOccurrences(of: "{tvid}", with: tvid).replacingOccurrences(of: "{page}", with: "\(page)")
    }
    static var iqiyiValidDocType: String { ep("iqiyi", "validDocType", "1") }
    static var iqiyiUgcSourceType: String { ep("iqiyi", "ugcSourceType", "2") }
    static var iqiyiMaxPages: Int { Int(ep("iqiyi", "maxPages", "45")) ?? 45 }

    static var tencentSearchUrl: String { ep("tencent", "search", "https://pbaccess.video.qq.com/trpc.videosearch.mobile_search.MultiTerminalSearch/MbSearch?vplatform=2") }
    static var tencentEpisodesUrl: String { ep("tencent", "episodes", "https://pbaccess.video.qq.com/trpc.universal_backend_service.page_server_rpc.PageServer/GetPageData?video_appid=3000010&vversion_name=8.2.96&vversion_platform=2") }
    static var tencentCommentBase: String { ep("tencent", "commentBase", "https://dm.video.qq.com/barrage") }
    static var tencentSearchVersion: String { ep("tencent", "searchVersion", "25071701") }
    static var tencentValidPlaySite: String { ep("tencent", "validPlaySite", "qq") }

    static var renrenApiBase: String { ep("renren", "apiBase", "https://api.gorafie.com") }
    static var renrenDmBase: String { ep("renren", "dmBase", "https://static-dm.qwdjapp.com") }
    static var renrenSalt: String { ep("renren", "salt", "cf65GPholnICgyw1xbrpA79XVkizOdMq") }

    // ===== 优酷 =====
    static let defaultYoukuSkipMarks = ["中配版","抢先看","非正片","解读","揭秘","赏析","《"]
    static func youkuSearchUrl(_ kw: String, page: Int = 1) -> String {
        ep("youku", "search", "https://search.youku.com/api/search?keyword={kw}&site=1&categories=0&ftype=0&ob=0&pg={pg}")
            .replacingOccurrences(of: "{kw}", with: enc(kw))
            .replacingOccurrences(of: "{pg}", with: "\(page)")
    }
    static func youkuEpisodesUrl(_ sid: String, page: Int = 1, count: Int = 100) -> String {
        ep("youku", "episodes", "https://openapi.youku.com/v2/shows/videos.json?client_id=53e6cc67237fc59a&package=com.huawei.hwvplayer.youku&ext=show&show_id={sid}&page={page}&count={count}")
            .replacingOccurrences(of: "{sid}", with: enc(sid))
            .replacingOccurrences(of: "{page}", with: "\(page)")
            .replacingOccurrences(of: "{count}", with: "\(count)")
    }
    static func youkuVideoInfoUrl(_ vid: String) -> String {
        ep("youku", "videoInfo", "https://openapi.youku.com/v2/videos/show.json?client_id=53e6cc67237fc59a&package=com.huawei.hwvplayer.youku&ext=show&video_id={vid}")
            .replacingOccurrences(of: "{vid}", with: enc(vid))
    }
    static var youkuTokenUrl: String { ep("youku", "token", "https://acs.youku.com/h5/mtop.com.youku.aplatform.weakget/1.0/?jsv=2.5.1&appKey=24679788") }
    static var youkuCommentsUrl: String { ep("youku", "comments", "https://acs.youku.com/h5/mopen.youku.danmu.list/1.0/") }
    static var youkuAppKey: String { ep("youku", "appKey", "24679788") }
    static var youkuSalt: String { ep("youku", "salt", "MkmC9SoIw6xCkSKHhJ7b5D2r51kBiREr") }
    static var youkuCtype: String { ep("youku", "ctype", "10004") }
    static var youkuCver: String { ep("youku", "cver", "v1.0") }
    static var youkuJsv: String { ep("youku", "jsv", "2.5.6") }
    static var youkuMaxMats: Int { Int(ep("youku", "maxMats", "120")) ?? 120 }
    static var youkuSkipTitleMarks: [String] { strArr("youkuSkipTitleMarks", defaultYoukuSkipMarks) }

    static var ugcTitleMarks: [String] { strArr("ugcTitleMarks", defaultUgcMarks) }
    static var iqiyiValidChannels: Set<String> { Set(strArr("iqiyiValidChannels", defaultIqiyiChannels)) }
    static var renrenValidClassify: Set<String> { Set(strArr("renrenValidClassify", defaultRenrenClassify)) }

    static func isClipOrUgc(_ title: String?) -> Bool {
        guard let t = title, !t.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        return ugcTitleMarks.contains { t.localizedCaseInsensitiveContains($0) }
    }
}
