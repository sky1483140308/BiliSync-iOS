import Foundation

/**
 * B 站弹幕拉取与解析：protobuf 分段接口（主）+ XML 接口（兜底）。
 * DmSegMobileReply { repeated DanmakuElem elem = 1; }
 * DanmakuElem { int64 id=1; int32 progress=2(ms); int32 mode=3; int32 fontsize=4;
 *               uint32 color=5; string midHash=6; string content=7; }
 * 模式：1/2/3 滚动，4 底部固定，5 顶部固定，6 逆向滚动
 */
enum BiliDanmaku {
    struct Item {
        var timeMs: Int64
        var mode: Int
        var color: Int
        var fontSize: Int
        var text: String
    }

    private static let ua = "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"

    static func fetch(_ cid: Int64, cookie: String = "") -> [Item] {
        var all: [Item] = []
        var prevRaw: Data? = nil
        for seg in 1...40 {
            var h = ["User-Agent": ua, "Referer": "https://www.bilibili.com/"]
            if !cookie.isEmpty { h["Cookie"] = cookie }
            let r = Net.request("https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid=\(cid)&segment_index=\(seg)",
                                headers: h, timeout: 15)
            if r.code == 304 || r.code == 204 || r.data.isEmpty { break }
            if !r.ok { if seg == 1 && all.isEmpty { break }; break }
            if let p = prevRaw, p == r.data { break }
            prevRaw = r.data
            let list = parseSeg(r.data)
            if list.isEmpty { break }
            all.append(contentsOf: list)
        }
        if all.isEmpty {
            // XML 兜底
            var h = ["User-Agent": ua, "Referer": "https://www.bilibili.com/"]
            if !cookie.isEmpty { h["Cookie"] = cookie }
            let r = Net.request("https://api.bilibili.com/x/v1/dm/list.so?oid=\(cid)", headers: h)
            if r.ok, let body = r.body.data(using: .utf8) {
                all = parseXml(body)
            }
        }
        return all
    }

    /** 极简 protobuf 解析器：只提取 field 1 (elem) -> 内部 progress(2)/mode(3)/fontsize(4)/color(5)/content(7) */
    private static func parseSeg(_ data: Data) -> [Item] {
        var items: [Item] = []
        let bytes = [UInt8](data)
        var pos = 0
        func readVarint(_ p: inout Int) -> UInt64 {
            var val: UInt64 = 0, shift = 0
            while p < bytes.count && shift < 64 {
                let b = bytes[p]; p += 1
                val |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { break }
                shift += 7
            }
            return val
        }
        func skipField(_ p: inout Int, wire: Int) {
            switch wire {
            case 0: _ = readVarint(&p)
            case 1: p += 8
            case 2:
                let len = Int(readVarint(&p))
                p += len
            case 5: p += 4
            default: break
            }
        }
        while pos < bytes.count {
            let tag = readVarint(&pos)
            let field = Int(tag >> 3), wire = Int(tag & 7)
            if field == 1 && wire == 2 {
                let len = Int(readVarint(&pos))
                let end = min(pos + len, bytes.count)
                if let item = parseElem(bytes, pos, end, readVarint: readVarint, skipField: skipField) {
                    items.append(item)
                }
                pos = end
            } else {
                skipField(&pos, wire: wire)
            }
        }
        return items
    }

    private static func parseElem(_ bytes: [UInt8], _ start: Int, _ end: Int,
                                  readVarint: (inout Int) -> UInt64,
                                  skipField: (inout Int, Int) -> Void) -> Item? {
        var p = start
        var timeMs: Int64 = 0, mode = 1, color = 0xFFFFFF, fontSize = 25, text = ""
        while p < end {
            let tag = readVarint(&p)
            let field = Int(tag >> 3), wire = Int(tag & 7)
            switch field {
            case 2 where wire == 0: timeMs = Int64(readVarint(&p))
            case 3 where wire == 0: mode = Int(readVarint(&p))
            case 4 where wire == 0: fontSize = Int(readVarint(&p))
            case 5 where wire == 0: color = Int(readVarint(&p))
            case 7 where wire == 2:
                let len = Int(readVarint(&p))
                let e = min(p + len, end)
                text = String(decoding: bytes[p..<e], as: UTF8.self)
                p = e
            default: skipField(&p, wire)
            }
        }
        if text.isEmpty { return nil }
        return Item(timeMs: timeMs, mode: mode, color: color, fontSize: fontSize, text: text)
    }

    private static func parseXml(_ data: Data) -> [Item] {
        guard let s = String(data: data, encoding: .utf8) else { return [] }
        let regex = try? NSRegularExpression(pattern: "<d p=\"([^\"]+)\">([^<]*)</d>")
        let ns = s as NSString
        let matches = regex?.matches(in: s, range: NSRange(location: 0, length: ns.length)) ?? []
        var items: [Item] = []
        for m in matches {
            guard m.numberOfRanges >= 3 else { continue }
            let attr = ns.substring(with: m.range(at: 1))
            let text = ns.substring(with: m.range(at: 2))
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
            let parts = attr.components(separatedBy: ",")
            let timeMs = Int64(Double(parts.first ?? "0") ?? 0) * 1000
            let mode = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
            let fontSize = parts.count > 2 ? Int(parts[2]) ?? 25 : 25
            let color = parts.count > 3 ? (Int(parts[3]) ?? 0xFFFFFF) : 0xFFFFFF
            items.append(Item(timeMs: timeMs, mode: mode, color: color, fontSize: fontSize, text: text))
        }
        return items
    }
}
