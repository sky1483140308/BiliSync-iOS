import Foundation
import SwiftUI

// MARK: - 解析结果模型（与 Android BiliParser.Result / Page 对齐）

struct BiliPage: Codable, Equatable {
    var cid: Int64
    var page: Int
    var part: String
    var duration: Int
}

/// 视频合集（ugc_season）单集：每集是独立 BV 号，与分P（同一 BV 下多个 cid）不同
struct SeasonEpisode: Codable, Equatable {
    var bvid: String
    var cid: Int64
    var title: String
    var part: String
    var duration: Int
    var index: Int
}

struct BiliResult: Codable, Equatable {
    var bvid: String = ""
    var cid: Int64 = 0
    var title: String = ""
    var pages: [BiliPage] = []
    var playUrl: String = ""
    var videoUrl: String? = nil
    var audioUrl: String? = nil
    var isDash: Bool = false
    var quality: Int = 64
    var acceptQuality: [Int] = []
    var cover: String = ""
    var owner: String = ""
    var durationSec: Int = 0
    var sourceKind: String = "bili"   // "bili" / "quark"
    var sourceFid: String = ""
    var httpCookie: String = ""
    var httpReferrer: String = ""
    var httpUserAgent: String = ""
    /// 夸克同目录匹配到的外挂字幕（fid / 原始文件名），为空表示没有
    var subFid: String = ""
    var subName: String = ""
    /// 夸克取链命中档位（quark 原始键：4k/super/high/normal…）；B 站片源留空
    var quarkResolution: String = ""
    /// B 站视频合集（ugc_season）：合集标题，空表示无合集
    var seasonTitle: String = ""
    /// B 站视频合集选集列表；空表示无合集（合集中每集是独立 BV 号）
    var seasonEpisodes: [SeasonEpisode] = []
    /// 当前 BV 在合集 seasonEpisodes 中的序号（1-based），0 表示不在合集内
    var seasonIndex: Int = 0

    var isQuark: Bool { sourceKind == "quark" }
    /// 有选集可展示：多 P 或有合集
    var hasEpisodes: Bool { pages.count > 1 || !seasonEpisodes.isEmpty }
    /// B 站 view/playurl 返回的封面常是协议相对地址 `//i0.hdslb.com/...`，
    /// 成员端走「缓存直链」分支时拿不到 view 接口，封面若不带 scheme 就加载失败（表现为偶发丢封面）
    var normalizedCover: String { cover.hasPrefix("//") ? "https:" + cover : cover }
    var displayTitle: String { title }
    var fileIdentity: String {
        isQuark ? "quark|\(sourceFid)" : "\(bvid)|p\(currentP)"
    }
    // 房间片源标识：与 Android 完全一致 —— B 站 bili|bvid|cid，夸克 quark|fid
    // 安卓 onRemoteFile 只接受 bili| / quark| 前缀，裸 bvid 会被直接丢弃（表现为安卓进 iOS 房间没视频、只见 1 人）
    var roomFileId: String { isQuark ? "quark|\(sourceFid)" : "bili|\(bvid)|\(cid)" }
    var currentP: Int = 1
}

/// 房间片源标识解析（与 Android MainActivity.onRemoteFile 一致）
struct RoomFileId {
    let raw: String
    let isQuark: Bool
    let bvid: String
    let cid: Int64
    let fid: String

    static func parse(_ raw: String) -> RoomFileId {
        if raw.hasPrefix("quark|") {
            return RoomFileId(raw: raw, isQuark: true, bvid: "", cid: 0, fid: String(raw.dropFirst("quark|".count)))
        }
        if raw.hasPrefix("bili|") {
            let p = raw.split(separator: "|")
            let bvid = p.count > 1 ? String(p[1]) : ""
            let cid = p.count > 2 ? Int64(p[2]) ?? 0 : 0
            return RoomFileId(raw: raw, isQuark: false, bvid: bvid, cid: cid, fid: "")
        }
        // 兼容旧格式裸 BV 号
        return RoomFileId(raw: raw, isQuark: false, bvid: raw, cid: 0, fid: "")
    }
}

// MARK: - 直链下发（Chat 分片重组后的 JSON）

struct DirectLink: Codable {
    var fileId: String = ""
    var videoUrl: String = ""
    var audioUrl: String = ""
    var playUrl: String = ""
    var isDash: Bool = false
    var quality: Int = 0
    var durationSec: Int = 0
    var title: String = ""
    var sentAt: Int64 = 0
    var cookie: String = ""
    var referrer: String = ""
    var userAgent: String = ""
    var sourceKind: String = "bili"
    /// 完整分P列表：跟随直链的成员无需再请求 view 接口也能看到全部分P/定位当前P
    var pages: [BiliPage]? = nil
    /// 夸克同目录匹配到的外挂字幕（fid / 文件名）
    var subFid: String = ""
    var subName: String = ""
    /// 房主解析到的封面（成员跟随直链时不必再请求 view 接口，修「偶发丢封面」）
    var cover: String = ""
    /// 夸克命中档位，成员端顶栏据此显示 4K/1080P
    var resolution: String = ""
    /// 当前分 P 序号（1-based）。夸克片源 fileId=quark|fid 里不含集号，成员端靠这个字段定位当前集
    /// （安卓 DirectLink 已有同名字段，iOS 之前缺省恒为 1 → 安卓跟随 iOS 切集永远显示 P1）
    var page: Int = 1
    /// B 站视频合集（ugc_season）：合集标题与选集列表，成员端据此显示/切换合集选集；旧版/安卓不下发时为空
    var seasonTitle: String = ""
    var seasonEpisodes: [SeasonEpisode]? = nil
    var seasonIndex: Int = 0
    /// MKV 三端同步契约：格式与规范化文件名，由房主 DirectLink 单一权威下发，成员据此做重复/冲突判定
    var fileFormat: String = ""
    var fileName: String = ""
    /// 房主匹配到的在线字幕：file_id + 房主 Api-Key + 语言/名称。
    /// 成员直接用下发的 key 下载同一条 file_id，免配 key / 免各自匹配；旧版/未匹配为空。
    var onlineSubFileId: String = ""
    var onlineSubKey: String = ""
    var onlineSubLang: String = ""
    var onlineSubName: String = ""

    enum CodingKeys: String, CodingKey {
        case fileId, videoUrl, audioUrl, playUrl, isDash, quality, durationSec
        case title, sentAt, cookie, referrer, userAgent, sourceKind, pages
        case subFid, subName, cover, resolution, page
        case seasonTitle, seasonEpisodes, seasonIndex
        case fileFormat, fileName
        case onlineSubFileId, onlineSubKey, onlineSubLang, onlineSubName
    }

    static let ttlMs: Int64 = 20 * 60 * 1000
    func fresh() -> Bool {
        guard sentAt > 0 else { return false }
        return Int64(Date().timeIntervalSince1970 * 1000) - sentAt <= DirectLink.ttlMs
    }
}

extension DirectLink {
    /// 兼容安卓 Gson 序列化：Gson 默认省略 null 字段（夸克直链的 videoUrl/audioUrl/pages 为 null 时不写入 JSON），
    /// Swift 合成的 Decodable 对非可选属性要求 key 必须存在 → 会直接抛 keyNotFound 被丢弃，
    /// 表现就是 iOS 成员永远收不到房主下发的夸克直链（一直等「等待房主下发夸克播放链接」）。
    /// 这里全部改用 decodeIfPresent + 默认值，缺字段也能正常解码。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fileId = try c.decodeIfPresent(String.self, forKey: .fileId) ?? ""
        videoUrl = try c.decodeIfPresent(String.self, forKey: .videoUrl) ?? ""
        audioUrl = try c.decodeIfPresent(String.self, forKey: .audioUrl) ?? ""
        playUrl = try c.decodeIfPresent(String.self, forKey: .playUrl) ?? ""
        isDash = try c.decodeIfPresent(Bool.self, forKey: .isDash) ?? false
        quality = try c.decodeIfPresent(Int.self, forKey: .quality) ?? 0
        durationSec = try c.decodeIfPresent(Int.self, forKey: .durationSec) ?? 0
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        sentAt = try c.decodeIfPresent(Int64.self, forKey: .sentAt) ?? 0
        cookie = try c.decodeIfPresent(String.self, forKey: .cookie) ?? ""
        referrer = try c.decodeIfPresent(String.self, forKey: .referrer) ?? ""
        userAgent = try c.decodeIfPresent(String.self, forKey: .userAgent) ?? ""
        sourceKind = try c.decodeIfPresent(String.self, forKey: .sourceKind) ?? "bili"
        pages = try c.decodeIfPresent([BiliPage].self, forKey: .pages)
        subFid = try c.decodeIfPresent(String.self, forKey: .subFid) ?? ""
        subName = try c.decodeIfPresent(String.self, forKey: .subName) ?? ""
        // 老版本安卓/ iOS 下发的 JSON 没有这两个键 → 默认空，解码不抛错
        cover = try c.decodeIfPresent(String.self, forKey: .cover) ?? ""
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution) ?? ""
        page = try c.decodeIfPresent(Int.self, forKey: .page) ?? 1
        seasonTitle = try c.decodeIfPresent(String.self, forKey: .seasonTitle) ?? ""
        seasonEpisodes = try c.decodeIfPresent([SeasonEpisode].self, forKey: .seasonEpisodes)
        seasonIndex = try c.decodeIfPresent(Int.self, forKey: .seasonIndex) ?? 0
        // MKV 三端同步契约：旧版 JSON 缺字段时按空值兼容
        fileFormat = try c.decodeIfPresent(String.self, forKey: .fileFormat) ?? ""
        fileName = try c.decodeIfPresent(String.self, forKey: .fileName) ?? ""
        onlineSubFileId = try c.decodeIfPresent(String.self, forKey: .onlineSubFileId) ?? ""
        onlineSubKey = try c.decodeIfPresent(String.self, forKey: .onlineSubKey) ?? ""
        onlineSubLang = try c.decodeIfPresent(String.self, forKey: .onlineSubLang) ?? ""
        onlineSubName = try c.decodeIfPresent(String.self, forKey: .onlineSubName) ?? ""
    }
}

// MARK: - 聊天消息

struct ChatMessage: Identifiable {
    let id = UUID()
    let user: String
    let text: String
    let ts: Date = Date()
    let mine: Bool
}

// MARK: - 画质档位

enum BiliQuality {
    static let q360 = 16, q480 = 32, q720 = 64, q1080 = 80, q1080P = 112, q4K = 120

    static func name(_ q: Int) -> String {
        switch q {
        case 127: return "8K"
        case 126: return "杜比视界"
        case 125: return "HDR"
        case 120: return "4K"
        case 116: return "1080P60"
        case 112: return "1080P+"
        case 100: return "智能修复"
        case 80: return "1080P"
        case 74: return "720P60"
        case 64: return "720P"
        case 32: return "480P"
        case 16: return "360P"
        default: return "q=\(q)"
        }
    }

    /// 把画质名称/档位描述解析成 qn（用于房主直链 resolution 字段，如 PC 端 "1080P 高清"/"4K 超清"）
    static func parse(_ text: String) -> Int? {
        let t = text.uppercased()
        if t.isEmpty { return nil }
        if t.contains("8K") { return 127 }
        if t.contains("杜比") { return 126 }
        if t.contains("HDR") { return 125 }
        if t.contains("4K") { return 120 }
        if t.contains("1080P60") || t.contains("1080P 60") { return 116 }
        if t.contains("1080P+") || t.contains("高码率") || t.contains("大会员") { return 112 }
        if t.contains("1080P") { return 80 }
        if t.contains("720P60") || t.contains("720P 60") { return 74 }
        if t.contains("720P") { return 64 }
        if t.contains("480P") { return 32 }
        if t.contains("360P") { return 16 }
        return nil
    }

    static func options(loggedIn: Bool, isVip: Bool = false) -> [(Int, String)] {
        if !loggedIn { return [(q720, "720P"), (q480, "480P"), (q360, "360P")] }
        let with1080 = [(q1080, "1080P"), (q720, "720P"), (q480, "480P"), (q360, "360P")]
        return isVip
            ? [(q4K, "4K"), (q1080P, "1080P+"), (q1080, "1080P"), (q720, "720P")]
            : with1080
    }

    static func maxQn(loggedIn: Bool, isVip: Bool = false) -> Int {
        if !loggedIn { return q720 }
        return isVip ? q4K : q1080
    }
}

// MARK: - 全局共享状态（对应 Android PlayBridge + MainActivity 的播放/同步状态）

final class AppState: ObservableObject {
    @Published var themeRevision = 0
    @Published var themeMode = 0

    /// 切换主题：持久化 + 应用 + 触发全量重建（iOS 静态色板需要重建视图树）
    func setTheme(mode: Int, systemDark: Bool) {
        LocalStore.shared.themeMode = mode
        themeMode = mode
        Theme.applyTheme(mode: mode, systemDark: systemDark)
        themeRevision += 1
    }
    static let shared = AppState()

    // 账号
    @Published var uname: String = ""
    @Published var isLoggedIn: Bool = false
    @Published var isVip: Bool = false
    @Published var vipLabel: String = ""
    @Published var biliCookie: String = ""
    @Published var currentQn: Int = BiliQuality.q720

    /// 界面显示的「真实画质」：优先用当前片源实际解析/收到的档位（result.quality），
    /// 只有片源还没回来时才退回期望档 currentQn。底部画质按钮与画质面板高亮统一用它，
    /// 避免「选了 1080P 但服务端降级到 720P / 成员端跟房主直链」时按钮仍显示旧档。
    var effectiveQn: Int {
        if let r = result, !r.isQuark, r.quality > 0 { return r.quality }
        return currentQn
    }

    // 房间与同步
    @Published var currentRoom: String = ""
    @Published var syncHost: String = LocalStore.shared.syncHost
    @Published var shareDirectLink: Bool = LocalStore.shared.shareDirectLink
    @Published var ownerExitConfirm: Bool = LocalStore.shared.ownerExitConfirm
    @Published var nickname: String = ""
    /// 房主昵称：房主本机=自己昵称，成员=收到的 SYNCOWNER 广播昵称
    @Published var roomOwner: String = ""
    @Published var users: [String] = []
    @Published var chat: [ChatMessage] = []
    @Published var syncStatus: String = "就绪"
    @Published var connected: Bool = false
    @Published var syncEnabled: Bool = true

    // 片源与直链
    @Published var result: BiliResult? = nil
    @Published var directLink: DirectLink? = nil
    @Published var lastPublishedLink: DirectLink? = nil
    @Published var pendingRoomFileId: String = ""
    @Published var pendingRoomPos: Double = -1
    @Published var pendingRoomPaused: Bool = false
    @Published var roomListWithoutFile: Bool = false

    // 播放状态
    @Published var showingPlayer: Bool = false
    @Published var waitingForSource: Bool = false
    // 房主离线等待态（SyncWe 式）：成员端暂停播放并显示常驻横幅，不解散房间，房主回来自动继续
    @Published var ownerOffline: Bool = false
    @Published var userSpeed: Float = 1.0
    @Published var danmakuOn: Bool = true
    @Published var danmakuCoverage: Float = 1.0
    @Published var danmakuBottomReserve: Bool = true
    @Published var danmakuFontScale: Float = 1.0
    /// 弹幕外观（SyncWe 式）：不透明度 / 滚动时长（秒）/ 描边粗细（0=无 1=标准）/ 按类型隐藏
    @Published var danmakuOpacity: Float = 1.0
    @Published var danmakuScrollDuration: Float = 7.0
    @Published var danmakuStroke: Float = 1.0
    @Published var danmakuHideScroll: Bool = false
    @Published var danmakuHideTop: Bool = false
    @Published var danmakuHideBottom: Bool = false
    @Published var hwdecSoftOnly: Bool = true
    @Published var posSec: Double = 0
    @Published var durationSec: Double = 0
    @Published var paused: Bool = false
    @Published var seekingByUser: Bool = false
    /// seek 保护窗口的到期时间。必须是带期限的：这个标志一旦被置真又等不到「抬手/seek 完成」
    /// 回调（控件 4.5s 自动隐藏把 Slider 子树连同回调一起卸载、锁屏、手势被浮层吃掉），
    /// 就会永久为真 —— 同步层从此拒绝一切房间纠偏，界面进度条也不再跟随播放器，
    /// 表现就是「本机条冻住 + 安卓苹果互相同步不上」。
    private var seekingDeadline = Date.distantPast

    /// 进入用户 seek 保护窗口（ttl 秒后自动失效，不依赖任何 UI 回调）
    func beginUserSeek(ttl: TimeInterval = 2.5) {
        seekingByUser = true
        seekingDeadline = Date().addingTimeInterval(ttl)
    }

    func endUserSeek() {
        seekingByUser = false
        seekingDeadline = Date.distantPast
    }

    /// 同步层判定位：纯读取（不在 getter 里改 @Published），到期即为假
    var userSeekActive: Bool { seekingByUser && Date() < seekingDeadline }
    @Published var toastText: String = ""
    @Published var toastVisible: Bool = false
    private var toastTimer: Timer?

    // 夸克 Cookie
    @Published var quarkCookie: String = LocalStore.shared.quarkCookie
    // OpenSubtitles 免费 Api-Key
    @Published var openSubtitlesApiKey: String = LocalStore.shared.openSubtitlesApiKey

    // 当前播放器进度（供 SyncplayClient 读取）
    var localPosition: Double { posSec }
    var localPaused: Bool { paused }

    func toast(_ text: String) {
        toastText = text
        toastVisible = true
        toastTimer?.invalidate()
        DispatchQueue.main.async { [weak self] in
            self?.toastTimer = Timer.scheduledTimer(withTimeInterval: 2.6, repeats: false) { [weak self] _ in
                self?.toastVisible = false
            }
        }
    }

    func reloadLocalSettings() {
        LocalStore.shared.migrateHwdecSoftOnce()
        syncHost = LocalStore.shared.syncHost
        shareDirectLink = LocalStore.shared.shareDirectLink
        ownerExitConfirm = LocalStore.shared.ownerExitConfirm
        quarkCookie = LocalStore.shared.quarkCookie
        openSubtitlesApiKey = LocalStore.shared.openSubtitlesApiKey
        nickname = LocalStore.shared.nickname
        danmakuCoverage = LocalStore.shared.danmakuCoverage
        danmakuBottomReserve = LocalStore.shared.danmakuBottomReserve
        danmakuFontScale = LocalStore.shared.danmakuFontScale
        danmakuOpacity = LocalStore.shared.danmakuOpacity
        danmakuScrollDuration = LocalStore.shared.danmakuScrollDuration
        danmakuStroke = LocalStore.shared.danmakuStroke
        danmakuHideScroll = LocalStore.shared.danmakuHideScroll
        danmakuHideTop = LocalStore.shared.danmakuHideTop
        danmakuHideBottom = LocalStore.shared.danmakuHideBottom
        hwdecSoftOnly = LocalStore.shared.hwdecSoftOnly
    }

    func reloadAccount() {
        isLoggedIn = BiliLogin.isLoggedIn
        isVip = BiliLogin.isVip
        vipLabel = BiliLogin.vipLabel
        uname = BiliLogin.uname
        biliCookie = BiliLogin.cookie
        if isLoggedIn && currentQn < BiliQuality.q1080 { currentQn = BiliQuality.q1080 }
        currentQn = min(currentQn, BiliQuality.maxQn(loggedIn: isLoggedIn, isVip: isVip))
    }
}


// MARK: - 字幕（B 站字幕轨 + 本地渲染）

struct SubtitleTrack: Codable, Equatable {
    var lan: String
    var lanDoc: String
    var url: String
}

struct SubtitleCue: Codable, Equatable {
    var from: Double
    var to: Double
    var content: String
}

/// 视频文件内嵌字幕轨（由 VLC 枚举，选择后交 VLC 原生渲染）
struct EmbeddedSubtitle: Equatable, Identifiable {
    var id: Int
    var name: String
}
