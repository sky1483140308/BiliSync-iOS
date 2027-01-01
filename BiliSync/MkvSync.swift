import Foundation

/**
 * MKV 片源三端同步契约（沿用现有 SYNCLINK + Set.file 直链同步流程，仅对 MKV 生效）。
 * 与 PC MkvSync.cs / Android MkvSync.kt 逐字段对齐：
 *  - 仅当 fileFormat == "mkv" 或文件名（不区分大小写）以 .mkv 结尾时才启用 MKV 一致性保障；
 *  - 文件格式、文件名、元数据（分辨率/时长/分P/字幕/封面）由房主 DirectLink 单一权威下发，成员整体采纳、不回广播；
 *  - 重复文件判定：fileKey + sentAt 单调覆盖，忽略自身回显与过期直链；
 *  - 冲突：房主权威（SYNCOWNER）+ 换源保护窗口 + 众数选源，成员绝不回广播 Set.file/直链；
 *  - 失败重试：成员检测到缺口（缺 MKV 字段 / TTL 过期 / fileId 不一致）时发 SYNCMKVREQ 请求房主补发；
 *  - 状态流转与最终一致性：IDLE→WAITING→APPLIED→CONVERGED，缺口回到 RETRY，靠 List/握手补发收敛迟到成员。
 */
enum MkvSync {
    static let formatMkv = "mkv"
    static let mkvReqPrefix = "\u{0001}SYNCMKVREQ|"

    enum State: String {
        case idle = "IDLE", waiting = "WAITING", applied = "APPLIED", converged = "CONVERGED", retry = "RETRY"
    }

    struct MkvInfo {
        var fileId: String
        var fileName: String
        var fileFormat: String
        var durationSec: Int
        var resolution: String
        var page: Int
        var subFid: String
        var sentAt: Int64
        var isMkv: Bool

        var key: String { MkvSync.fileKey(fileId: fileId, fileName: fileName, fileFormat: fileFormat) }
        var fingerprint: String {
            MkvSync.metaFingerprint(fileId: fileId, fileName: fileName, fileFormat: fileFormat,
                                    durationSec: durationSec, resolution: resolution, page: page, subFid: subFid)
        }
    }

    static func isMkv(_ title: String?, _ fileFormat: String?) -> Bool {
        if let f = fileFormat, f.caseInsensitiveCompare(formatMkv) == .orderedSame { return true }
        guard let t = title, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix(".mkv")
    }

    static func canonicalFileName(_ title: String?) -> String {
        guard let t = title, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let norm = t.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        return (norm.components(separatedBy: "/").last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func fileKey(fileId: String, fileName: String, fileFormat: String) -> String {
        "\(fileId)|\(canonicalFileName(fileName).lowercased())|\(fileFormat.lowercased())"
    }

    static func metaFingerprint(fileId: String, fileName: String, fileFormat: String,
                                durationSec: Int, resolution: String, page: Int, subFid: String) -> String {
        [fileId, canonicalFileName(fileName).lowercased(), fileFormat.lowercased(),
         String(durationSec), resolution, String(page), subFid].joined(separator: "|")
    }

    /// 从直链 JSON 解析 MKV 一致性字段（旧版 JSON 缺字段时按空值兼容）
    static func fromJson(_ json: String) -> MkvInfo? {
        guard let data = json.data(using: .utf8),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func str(_ k: String) -> String { o[k] as? String ?? "" }
        func int(_ k: String) -> Int { (o[k] as? NSNumber)?.intValue ?? 0 }
        func lng(_ k: String) -> Int64 { (o[k] as? NSNumber)?.longLongValue ?? 0 }
        let fileId = str("fileId")
        let title = str("title")
        var fileName = str("fileName")
        if fileName.isEmpty { fileName = canonicalFileName(title) }
        var fileFormat = str("fileFormat")
        if fileFormat.isEmpty,
           (title.lowercased().hasSuffix(".mkv") || fileName.lowercased().hasSuffix(".mkv")) {
            fileFormat = formatMkv
        }
        return MkvInfo(fileId: fileId, fileName: fileName, fileFormat: fileFormat,
                       durationSec: int("durationSec"), resolution: str("resolution"), page: int("page"),
                       subFid: str("subFid"), sentAt: lng("sentAt"),
                       isMkv: isMkv(title, fileFormat))
    }

    /// 重复 / 冲突判定：仅接受更新的 sentAt；同 sentAt 不同指纹视为冲突并拒绝
    static func shouldAccept(prev: MkvInfo?, incoming: MkvInfo) -> Bool {
        if incoming.sentAt <= 0 { return false }
        guard let p = prev else { return true }
        return incoming.sentAt > p.sentAt
    }

    static func log(_ from: State, _ to: State, _ info: MkvInfo, _ note: String = "") {
        SyncplayClient.sdiag("MkvSync \(from.rawValue)->\(to.rawValue) key=\(info.key) fp=\(info.fingerprint) sentAt=\(info.sentAt) \(note)")
    }
}
