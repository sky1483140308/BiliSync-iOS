import Foundation

/** 本地持久化：我的房间 / 播放历史 / 昵称 / 同步服务器 / 夸克 Cookie / 播放器偏好（UserDefaults + JSON） */
final class LocalStore {
    static let shared = LocalStore()
    private let defs = UserDefaults.standard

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

    // MARK: 播放历史（最多 24 条）
    func history() -> [HistoryEntry] {
        guard let s = defs.string(forKey: "history"), let d = s.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([HistoryEntry].self, from: d)) ?? []
    }
    func addHistory(_ e: HistoryEntry) {
        var list = history().filter { $0.bvid != e.bvid }
        list.insert(e, at: 0)
        if let d = try? JSONEncoder().encode(Array(list.prefix(24))) {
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

    // MARK: 夸克 Cookie
    var quarkCookie: String { (defs.string(forKey: "quark_cookie") ?? "").trimmingCharacters(in: .whitespaces) }
    func setQuarkCookie(_ c: String) { defs.set(QuarkParser.cleanCookie(c), forKey: "quark_cookie") }

    // MARK: 播放器偏好
    var danmakuCoverage: Float { defs.object(forKey: "danmaku_coverage") as? Float ?? 1.0 }
    func setDanmakuCoverage(_ v: Float) { defs.set(v, forKey: "danmaku_coverage") }
    var danmakuBottomReserve: Bool { defs.object(forKey: "danmaku_bottom_reserve") as? Bool ?? true }
    func setDanmakuBottomReserve(_ v: Bool) { defs.set(v, forKey: "danmaku_bottom_reserve") }
    var danmakuFontScale: Float { defs.object(forKey: "danmaku_font_scale") as? Float ?? 1.0 }
    func setDanmakuFontScale(_ v: Float) { defs.set(v, forKey: "danmaku_font_scale") }
    var hwdecSoftOnly: Bool { defs.object(forKey: "hwdec_soft_only") as? Bool ?? true }
    func setHwdecSoftOnly(_ v: Bool) { defs.set(v, forKey: "hwdec_soft_only") }
}
