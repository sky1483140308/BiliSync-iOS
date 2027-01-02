import Foundation

/** 本地持久化：我的房间 / 播放历史 / 昵称 / 同步服务器 / 夸克 Cookie / 播放器偏好（UserDefaults + JSON） */
final class LocalStore {
    static let shared = LocalStore()
    private let defs = UserDefaults.standard

    // ---- 外观主题（Clean 规范）：0 跟随系统 / 1 深色 / 2 浅色 ----
    var themeMode: Int {
        get { defs.integer(forKey: "clean_theme_mode") }
        set { defs.set(newValue, forKey: "clean_theme_mode") }
    }

    struct RoomEntry: Codable {
        var code: String
        var title: String
        var bvid: String
        var page: Int
        var ts: Int64
        var posMs: Int64 = 0
        var durMs: Int64 = 0
    }

    struct HistoryEntry: Codable {
        var bvid: String
        var title: String
        var cover: String
        var owner: String
        var durationSec: Int
        var ts: Int64
        /// 归属房间码：空字符串=单人/未进房；按房间隔绝历史（旧数据无此字段时视为空）
        var room: String? = nil
    }

    /// 房间码统一规范化：去掉全部空白并转大写（避免「RZ RW4R」与「RZRW4R」被当成两个房间）
    static func normRoom(_ raw: String) -> String {
        raw.filter { !$0.isWhitespace }.uppercased()
    }

    /// 房间码格式校验：双端生成的房间码均为 6 位大写字母或数字（iOS 纯数字 / 安卓字母数字）
    static func isValidRoomCode(_ raw: String) -> Bool {
        normRoom(raw).range(of: "^[A-Z0-9]{6}$", options: .regularExpression) != nil
    }

    // MARK: - 进房密码（二重验证，对齐安卓）
    /// 总开关：默认开。关掉后新建房间不带 PIN，老房间仍可用已存 PIN
    var requirePin: Bool {
        get { defs.object(forKey: "require_pin") as? Bool ?? true }
        set { defs.set(newValue, forKey: "require_pin") }
    }
    /// 按房间码记住 4 位进房 PIN（从链接/口令获得后记住，下次进同房间免输）
    func roomPin(_ code: String) -> String {
        defs.string(forKey: "room_pin_\(LocalStore.normRoom(code))") ?? ""
    }
    func setRoomPin(_ code: String, _ pin: String) {
        let c = LocalStore.normRoom(code)
        if c.isEmpty { return }
        defs.set(pin, forKey: "room_pin_\(c)")
    }
    /// 生成 4 位数字进房 PIN
    static func genPin() -> String {
        (0..<4).map { _ in String(Int.random(in: 0...9)) }.joined()
    }
    /// 真实 Syncplay 房间名：本机存有该房间 4 位 PIN 时用「房间码-PIN」，服务端原生房间隔离；
    /// 否则退回纯房间码（兼容开关关闭 / 老房间）。本地记录与 UI 始终用 6 位房间码。
    /// 只看 PIN 是否存在，不依赖 requirePin 开关——开关只控制「建房是否生成 PIN」。
    func makeSyncRoom(_ code: String) -> String {
        let cd = LocalStore.normRoom(code)
        let p = roomPin(cd).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.count == 4 ? "\(cd)-\(p)" : cd
    }
    /// 手动转发用的合并口令：房间码-进房码（如 RZRW4R-4827），单框一次粘贴即可进房
    func roomPasscode(_ code: String) -> String {
        let cd = LocalStore.normRoom(code)
        let p = roomPin(cd)
        return p.count == 4 ? "\(cd)-\(p)" : cd
    }
    /// 解析手动输入的房间码或合并口令（RZRW4R-4827 → 房间码 + PIN），返回 (房间码, PIN)
    static func parseRoomInput(_ raw: String) -> (String, String) {
        let s = normRoom(raw)
        if let m = s.range(of: "^([A-Z0-9]{6})-?([0-9]{4})$", options: .regularExpression) {
            let a = s[m]
            let parts = a.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 { return (String(parts[0]), String(parts[1])) }
            // 无分隔符的 6+4 形式
            return (String(a.prefix(6)), String(a.suffix(4)))
        }
        return (s, "")
    }

    /// 历史加入过的房间（别人开的房 / 自己加入过的房）
    struct JoinedRoom: Codable {
        var code: String
        var title: String
        var ts: Int64
    }

    static let defaultSyncHost = "syncplay.pl"
    static let syncPort = 8995

    // MARK: 我的房间（最多 5 个）
    func rooms() -> [RoomEntry] {
        guard let s = defs.string(forKey: "rooms"), let d = s.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([RoomEntry].self, from: d)) ?? []
    }
    private func saveRooms(_ list: [RoomEntry]) {
        if let d = try? JSONEncoder().encode(list) {
            defs.set(String(data: d, encoding: .utf8), forKey: "rooms")
        }
    }
    func upsertRoom(_ e: RoomEntry) {
        var list = rooms().filter { $0.code != e.code }
        list.insert(e, at: 0)
        saveRooms(Array(list.prefix(5)))
    }
    func removeRoom(_ code: String) {
        saveRooms(rooms().filter { $0.code != code })
    }

    // MARK: 夸克分 P（同目录剧集映射）
    //
    // 只存在房主本机：分 P 的房间 fileId 仍是 `quark|<该集fid>`，切换走现成的换源管道，
    // 协议不新增字段 → 安卓端与 iOS 成员端都按「房主换了一部片」跟随，天然保持进度/暂停同步。
    struct QuarkPart: Codable {
        var fid: String
        var name: String      // 集数标签，如 S01E01
        var subFid: String    // 同目录匹配到的外挂字幕
        var subName: String
    }
    struct QuarkSeries: Codable {
        var dirFid: String
        var dirName: String
        var parts: [QuarkPart]
    }

    /// 以「每一集的 fid」为键各存一份映射，切 P 时 O(1) 命中，不需要扫表
    func setQuarkSeries(dirFid: String, dirName: String, parts: [QuarkPart]) {
        guard !dirFid.isEmpty, parts.count >= 2 else { return }
        let capped = Array(parts.prefix(300))
        let rec = QuarkSeries(dirFid: dirFid, dirName: dirName, parts: capped)
        guard let d = try? JSONEncoder().encode(rec),
              let s = String(data: d, encoding: .utf8) else { return }
        for p in capped { defs.set(s, forKey: "quark_v2s_\(p.fid)") }
    }

    func quarkSeries(videoFid: String) -> QuarkSeries? {
        guard !videoFid.isEmpty,
              let s = defs.string(forKey: "quark_v2s_\(videoFid)"),
              let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(QuarkSeries.self, from: d)
    }

    // MARK: - 夸克封面映射（videoFid → 同目录刮削图 fid）
    // 夸克片源本身没有封面字段；选片时扫描同目录 post/folder/cover.jpg（及 NFO 指向的本地图），
    // 图片缓存到 Documents/quark_covers/<imageFid>.jpg，历史房间/历史片源卡片据此显示真实封面。
    /// 封面缓存目录（不存在则创建）
    static let quarkCoverDir: URL = {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = docs.appendingPathComponent("quark_covers", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    func setQuarkCover(videoFid: String, imageFid: String) {
        guard !videoFid.isEmpty, !imageFid.isEmpty else { return }
        var map = (defs.dictionary(forKey: "quark_covers") as? [String: String]) ?? [:]
        map[videoFid] = imageFid
        defs.set(map, forKey: "quark_covers")
    }

    func quarkCoverImageFid(videoFid: String) -> String? {
        (defs.dictionary(forKey: "quark_covers") as? [String: String])?[videoFid]
    }

    /// 根据房间/历史里的 bvid（quark|<fid>）取本地已缓存封面路径；没有映射或文件不在返回 nil（走生成式兜底）
    func quarkCoverPath(bvid: String) -> String? {
        let prefix = "quark|"
        guard bvid.hasPrefix(prefix) else { return nil }
        let fid = String(bvid.dropFirst(prefix.count))
        guard let imgFid = quarkCoverImageFid(videoFid: fid) else { return nil }
        let p = LocalStore.quarkCoverDir.appendingPathComponent("\(imgFid).jpg").path
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }

    // MARK: 房间片源与续播
    func roomSource(_ code: String) -> RoomEntry? {
        let k = "room_src_\(code.trimmingCharacters(in: .whitespaces).uppercased())"
        guard let s = defs.string(forKey: k), let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RoomEntry.self, from: d)
    }
    func setRoomSource(_ code: String, bvid: String, page: Int, title: String, posMs: Int64 = -1, durMs: Int64 = -1) {
        let cd = code.trimmingCharacters(in: .whitespaces)
        if cd.isEmpty || bvid.trimmingCharacters(in: .whitespaces).isEmpty { return }
        let old = roomSource(cd)
        let same = old != nil && old!.bvid == bvid && old!.page == max(1, page)
        let pos = posMs > 0 ? posMs : (same ? (old?.posMs ?? 0) : 0)
        let dur = durMs >= 0 ? durMs : (same ? (old?.durMs ?? 0) : 0)
        let e = RoomEntry(code: cd, title: title, bvid: bvid, page: max(1, page),
                          ts: Int64(Date().timeIntervalSince1970 * 1000), posMs: pos, durMs: dur)
        let k = "room_src_\(cd.uppercased())"
        if let d = try? JSONEncoder().encode(e) { defs.set(String(data: d, encoding: .utf8), forKey: k) }
    }
    func setRoomPos(_ code: String, posMs: Int64, durMs: Int64 = -1) {
        let cd = code.trimmingCharacters(in: .whitespaces)
        if cd.isEmpty || posMs < 0 { return }
        guard var e = roomSource(cd), !e.bvid.isEmpty else { return }
        e.posMs = posMs
        if durMs > 0 { e.durMs = durMs }
        e.ts = Int64(Date().timeIntervalSince1970 * 1000)
        let k = "room_src_\(cd.uppercased())"
        if let d = try? JSONEncoder().encode(e) { defs.set(String(data: d, encoding: .utf8), forKey: k) }
    }

    // MARK: 播放历史（按房间隔绝；每个房间最多 24 条）
    /// room == nil 返回全部历史；传入房间码只返回该房间播放过的内容（"" 表示单人/未进房）
    func history(room: String? = nil) -> [HistoryEntry] {
        guard let s = defs.string(forKey: "history"), let d = s.data(using: .utf8) else { return [] }
        let all = (try? JSONDecoder().decode([HistoryEntry].self, from: d)) ?? []
        guard let room = room else { return all }
        let r = LocalStore.normRoom(room)
        return all.filter { LocalStore.normRoom($0.room ?? "") == r }
    }
    func addHistory(_ e: HistoryEntry) {
        let r = LocalStore.normRoom(e.room ?? "")
        var entry = e
        entry.room = r
        // 同一房间内同一片源去重，其他房间的历史互不影响
        var list = history().filter { !($0.bvid == e.bvid && LocalStore.normRoom($0.room ?? "") == r) }
        list.insert(entry, at: 0)
        // 每个房间最多保留 24 条，总上限 120 条防止无限增长
        var counts: [String: Int] = [:]
        var kept: [HistoryEntry] = []
        for it in list {
            let key = LocalStore.normRoom(it.room ?? "")
            let c = counts[key] ?? 0
            if c < 24 { kept.append(it); counts[key] = c + 1 }
            if kept.count >= 120 { break }
        }
        if let d = try? JSONEncoder().encode(kept) {
            defs.set(String(data: d, encoding: .utf8), forKey: "history")
        }
    }

    // MARK: 历史加入房间（最多 12 个）
    func joinedRooms() -> [JoinedRoom] {
        guard let s = defs.string(forKey: "joined_rooms"), let d = s.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([JoinedRoom].self, from: d)) ?? []
    }
    func addJoinedRoom(_ code: String, title: String = "") {
        let cd = code.trimmingCharacters(in: .whitespaces).uppercased()
        if cd.isEmpty { return }
        var list = joinedRooms().filter { $0.code != cd }
        let existing = joinedRooms().first { $0.code == cd }
        list.insert(JoinedRoom(code: cd, title: title.isEmpty ? (existing?.title ?? "") : title,
                               ts: Int64(Date().timeIntervalSince1970 * 1000)), at: 0)
        if let d = try? JSONEncoder().encode(Array(list.prefix(12))) {
            defs.set(String(data: d, encoding: .utf8), forKey: "joined_rooms")
        }
    }
    func removeJoinedRoom(_ code: String) {
        saveJoinedRooms(joinedRooms().filter { $0.code != code })
    }
    private func saveJoinedRooms(_ list: [JoinedRoom]) {
        if let d = try? JSONEncoder().encode(list) {
            defs.set(String(data: d, encoding: .utf8), forKey: "joined_rooms")
        }
    }

    // MARK: 昵称
    var nickname: String { defs.string(forKey: "nick") ?? "" }
    func setNickname(_ n: String) {
        defs.set(String(n.trimmingCharacters(in: .whitespaces).prefix(16)), forKey: "nick")
    }

    // MARK: 同步服务器
    var syncHost: String {
        let h = (defs.string(forKey: "sync_host") ?? "").trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? LocalStore.defaultSyncHost : h
    }
    func setSyncHost(_ host: String) {
        var h = host.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("http://") { h.removeFirst(7) }
        if h.hasPrefix("https://") { h.removeFirst(8) }
        h = h.components(separatedBy: "/").first ?? ""
        defs.set(h == LocalStore.defaultSyncHost ? "" : h, forKey: "sync_host")
    }

    // MARK: 房主代取链下发（默认开）
    var shareDirectLink: Bool {
        defs.object(forKey: "share_link") as? Bool ?? true
    }
    func setShareDirectLink(_ on: Bool) { defs.set(on, forKey: "share_link") }

    // MARK: 房主退出房间二次确认（默认开，防误触解散房间）
    var ownerExitConfirm: Bool {
        defs.object(forKey: "owner_exit_confirm") as? Bool ?? true
    }
    func setOwnerExitConfirm(_ on: Bool) { defs.set(on, forKey: "owner_exit_confirm") }

    // MARK: 夸克 Cookie
    var quarkCookie: String { (defs.string(forKey: "quark_cookie") ?? "").trimmingCharacters(in: .whitespaces) }
    func setQuarkCookie(_ c: String) { defs.set(QuarkParser.cleanCookie(c), forKey: "quark_cookie") }

    // MARK: OpenSubtitles 免费 Api-Key（端侧能力，仅本机保存；夸克 PGS 位图字幕片的在线中文字幕自动匹配）
    var openSubtitlesApiKey: String { (defs.string(forKey: "opensubtitles_api_key") ?? "").trimmingCharacters(in: .whitespaces) }
    func setOpenSubtitlesApiKey(_ k: String) { defs.set(k.trimmingCharacters(in: .whitespaces), forKey: "opensubtitles_api_key") }

    // MARK: 播放器偏好
    var danmakuCoverage: Float { defs.object(forKey: "danmaku_coverage") as? Float ?? 1.0 }
    func setDanmakuCoverage(_ v: Float) { defs.set(v, forKey: "danmaku_coverage") }
    var danmakuBottomReserve: Bool { defs.object(forKey: "danmaku_bottom_reserve") as? Bool ?? true }
    func setDanmakuBottomReserve(_ v: Bool) { defs.set(v, forKey: "danmaku_bottom_reserve") }
    var danmakuFontScale: Float { defs.object(forKey: "danmaku_font_scale") as? Float ?? 1.0 }
    func setDanmakuFontScale(_ v: Float) { defs.set(v, forKey: "danmaku_font_scale") }
    // 弹幕外观（SyncWe 式）：不透明度 / 滚动时长（秒，默认 7）/ 描边粗细倍率（1=标准）/ 按类型隐藏
    var danmakuOpacity: Float { defs.object(forKey: "danmaku_opacity") as? Float ?? 1.0 }
    func setDanmakuOpacity(_ v: Float) { defs.set(v, forKey: "danmaku_opacity") }
    var danmakuScrollDuration: Float { defs.object(forKey: "danmaku_scroll_duration") as? Float ?? 7.0 }
    func setDanmakuScrollDuration(_ v: Float) { defs.set(v, forKey: "danmaku_scroll_duration") }
    var danmakuStroke: Float { defs.object(forKey: "danmaku_stroke") as? Float ?? 1.0 }
    func setDanmakuStroke(_ v: Float) { defs.set(v, forKey: "danmaku_stroke") }
    var danmakuHideScroll: Bool { defs.bool(forKey: "danmaku_hide_scroll") }
    func setDanmakuHideScroll(_ v: Bool) { defs.set(v, forKey: "danmaku_hide_scroll") }
    var danmakuHideTop: Bool { defs.bool(forKey: "danmaku_hide_top") }
    func setDanmakuHideTop(_ v: Bool) { defs.set(v, forKey: "danmaku_hide_top") }
    var danmakuHideBottom: Bool { defs.bool(forKey: "danmaku_hide_bottom") }
    func setDanmakuHideBottom(_ v: Bool) { defs.set(v, forKey: "danmaku_hide_bottom") }

    // MARK: 弹幕源（端侧能力，仅本机保存，不随 Syncplay 房间传）

    /// 自建弹幕源：御坂 / 弹弹play 兼容 API，url 填到 /api/v1/<Token> 这一层
    struct DanmakuSource: Codable, Identifiable {
        var id: String
        var name: String
        var url: String
        var enabled: Bool = true
    }

    /// 内置「B站登录搜索」源开关（默认开；朋友端零配置即可用）
    var biliSearchDanmaku: Bool {
        get { defs.object(forKey: "dm_bili_search") as? Bool ?? true }
        set { defs.set(newValue, forKey: "dm_bili_search") }
    }

    var danmakuSources: [DanmakuSource] {
        get {
            guard let s = defs.string(forKey: "danmaku_sources"), let d = s.data(using: .utf8) else { return [] }
            return (try? JSONDecoder().decode([DanmakuSource].self, from: d)) ?? []
        }
        set {
            if let d = try? JSONEncoder().encode(newValue), let s = String(data: d, encoding: .utf8) {
                defs.set(s, forKey: "danmaku_sources")
            }
        }
    }

    func addDanmakuSource(name: String, url: String) -> DanmakuSource {
        let id = "dm_\(Int(Date().timeIntervalSince1970 * 1000))_\(Int.random(in: 1000...9999))"
        let e = DanmakuSource(id: id, name: String(name.trimmingCharacters(in: .whitespaces).prefix(24)),
                              url: url.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                              enabled: true)
        danmakuSources = danmakuSources + [e]
        return e
    }
    func removeDanmakuSource(id: String) {
        danmakuSources = danmakuSources.filter { $0.id != id }
    }
    func setDanmakuSourceEnabled(id: String, on: Bool) {
        danmakuSources = danmakuSources.map { $0.id == id ? DanmakuSource(id: $0.id, name: $0.name, url: $0.url, enabled: on) : $0 }
    }
    var enabledDanmakuSourceCount: Int {
        (biliSearchDanmaku ? 1 : 0) + danmakuSources.filter { $0.enabled }.count
    }

    /// 弹幕屏蔽关键词：逗号/换行/分号分隔，命中即不显示
    var danmakuBlockWords: String {
        get { defs.string(forKey: "dm_block_words") ?? "" }
        set { defs.set(newValue, forKey: "dm_block_words") }
    }

    /// 中文简繁转换：0 不转换 / 1 转简体 / 2 转繁体
    var danmakuConvertMode: Int {
        get { defs.integer(forKey: "dm_convert_mode") }
        set { defs.set(newValue, forKey: "dm_convert_mode") }
    }

    /// 当前片源的手动匹配结果（用户手动选过作品/集后记住，避免下次自动又配错）
    struct DanmakuMatchState: Codable {
        var sourceId: String
        var animeId: String
        var animeTitle: String
        var episodeId: String
        var episodeTitle: String
        var offsetSec: Int = 0
    }

    private func matchKey(_ title: String, _ page: Int, _ pagePart: String) -> String {
        "\(title)|\(page)|\(String(pagePart.prefix(40)))"
    }
    private var matchStateMap: [String: DanmakuMatchState] {
        get {
            guard let s = defs.string(forKey: "dm_match_state"), let d = s.data(using: .utf8) else { return [:] }
            return (try? JSONDecoder().decode([String: DanmakuMatchState].self, from: d)) ?? [:]
        }
        set {
            if let d = try? JSONEncoder().encode(newValue), let s = String(data: d, encoding: .utf8) {
                defs.set(s, forKey: "dm_match_state")
            }
        }
    }
    func danmakuMatchState(title: String, page: Int, pagePart: String) -> DanmakuMatchState? {
        matchStateMap[matchKey(title, page, pagePart)]
    }
    func setDanmakuMatchState(title: String, page: Int, pagePart: String, st: DanmakuMatchState) {
        var map = matchStateMap
        map[matchKey(title, page, pagePart)] = st
        while map.count > 120 {
            if let oldest = map.keys.first { map.removeValue(forKey: oldest) } else { break }
        }
        matchStateMap = map
    }
    func clearDanmakuMatchState(title: String, page: Int, pagePart: String) {
        var map = matchStateMap
        map.removeValue(forKey: matchKey(title, page, pagePart))
        matchStateMap = map
    }
    var hwdecSoftOnly: Bool { defs.object(forKey: "hwdec_soft_only") as? Bool ?? true }
    func setHwdecSoftOnly(_ v: Bool) { defs.set(v, forKey: "hwdec_soft_only") }
    /// 一次性迁移：iDroid 上 VideoToolbox 硬解在 seek 时不可靠，把历史遗留的硬解设置重置回软解
    /// （对齐早期「随拖随放」的 avcodec-hw=none + network-caching=1500）；之后用户仍可手动切硬解。
    func migrateHwdecSoftOnce() {
        let key = "hwdec_soft_migrated_v1"
        guard !defs.bool(forKey: key) else { return }
        defs.set(true, forKey: key)
        if !(defs.object(forKey: "hwdec_soft_only") as? Bool ?? true) {
            defs.set(true, forKey: "hwdec_soft_only")
        }
    }
}


// MARK: - 房间销毁（房主与成员全部退出后 5 分钟销毁，销毁后无法用该房间码重建）

extension LocalStore {
    private var destroyPendingKey: String { "room_destroy_pending" }
    private var destroyedKey: String { "room_destroyed" }

    /// 记录/读取某房间的房主昵称（房主本机创建时写入；用于房主重进/改名后仍认自己是房主）
    func setRoomOwner(_ code: String, nickname: String) {
        defs.set(nickname, forKey: "room_owner_\(LocalStore.normRoom(code))")
    }
    func roomOwner(_ code: String) -> String {
        defs.string(forKey: "room_owner_\(LocalStore.normRoom(code))") ?? ""
    }
    func clearRoomOwner(_ code: String) {
        defs.removeObject(forKey: "room_owner_\(LocalStore.normRoom(code))")
    }

    private func longMap(_ key: String) -> [String: Int64] {
        guard let s = defs.string(forKey: key), let d = s.data(using: .utf8),
              let m = try? JSONDecoder().decode([String: Int64].self, from: d) else { return [:] }
        return m
    }
    private func saveLongMap(_ key: String, _ m: [String: Int64]) {
        if let d = try? JSONEncoder().encode(m) { defs.set(String(data: d, encoding: .utf8), forKey: key) }
    }

    /// 尚未到期、等待销毁的房间：房间码 -> 到期时间戳（毫秒）
    func pendingDestroyDeadlines() -> [String: Int64] { longMap(destroyPendingKey) }
    func isRoomDestroyed(_ code: String) -> Bool { longMap(destroyedKey)[LocalStore.normRoom(code)] != nil }

    /// 清除已销毁标记：建房入口（connect createAsOwner）显式重建时允许同码重新使用
    func clearRoomDestroyed(_ code: String) {
        let c = LocalStore.normRoom(code)
        var d = longMap(destroyedKey)
        if d.removeValue(forKey: c) != nil { saveLongMap(destroyedKey, d) }
    }
    /// 房间已空：登记 5 分钟后销毁
    func scheduleRoomDestroy(_ code: String, afterMs: Int64 = 300_000) {
        let c = LocalStore.normRoom(code)
        guard !c.isEmpty else { return }
        var m = longMap(destroyPendingKey)
        m[c] = Int64(Date().timeIntervalSince1970 * 1000) + afterMs
        saveLongMap(destroyPendingKey, m)
    }
    func cancelRoomDestroy(_ code: String) {
        let c = LocalStore.normRoom(code)
        var m = longMap(destroyPendingKey)
        if m.removeValue(forKey: c) != nil { saveLongMap(destroyPendingKey, m) }
    }
    /// 立即销毁：删除房间记录/片源记录/历史加入，并标记为已销毁（之后无法用该房间码重建）
    func destroyRoomNow(_ code: String) {
        let c = LocalStore.normRoom(code)
        guard !c.isEmpty else { return }
        removeRoom(c)
        removeJoinedRoom(c)
        defs.removeObject(forKey: "room_src_\(c)")
        defs.removeObject(forKey: "room_owner_\(c)")
        var m = longMap(destroyPendingKey); m.removeValue(forKey: c); saveLongMap(destroyPendingKey, m)
        var d = longMap(destroyedKey); d[c] = Int64(Date().timeIntervalSince1970 * 1000); saveLongMap(destroyedKey, d)
    }
}
