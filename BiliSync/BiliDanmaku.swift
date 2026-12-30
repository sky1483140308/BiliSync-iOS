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

    // ==================== 弹幕后处理：屏蔽词 + 繁简转换 ====================

    /// 按逗号/换行/分号拆分屏蔽关键词，忽略空白与大小写
    static func parseBlockWords(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",，、;；\n\r"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    /// 常用繁简字对（简→繁），只列有差异的字；iOS 无 ICU Transliterator 时的轻量实现
    private static let simpToTrad: [Character: Character] = [
        "这":"這","个":"個","为":"為","说":"說","时":"時","来":"來","会":"會","还":"還","没":"沒",
        "着":"著","过":"過","们":"們","么":"麼","对":"對","与":"與","于":"於","从":"從","给":"給",
        "让":"讓","进":"進","里":"裡","后":"後","长":"長","爱":"愛","觉":"覺","听":"聽","见":"見",
        "读":"讀","写":"寫","话":"話","语":"語","词":"詞","剧":"劇","场":"場","电":"電","视":"視",
        "网":"網","盘":"盤","书":"書","画":"畫","乐":"樂","声":"聲","开":"開","关":"關","门":"門",
        "车":"車","国":"國","学":"學","师":"師","亲":"親","钱":"錢","买":"買","卖":"賣","贵":"貴",
        "贱":"賤","红":"紅","蓝":"藍","绿":"綠","黄":"黃","颜":"顏","头":"頭","脸":"臉","脚":"腳",
        "发":"發","齿":"齒","气":"氣","风":"風","云":"雲","树":"樹","叶":"葉","鸟":"鳥","鱼":"魚",
        "猫":"貓","马":"馬","鸡":"雞","猪":"豬","龙":"龍","凤":"鳳","龟":"龜","虫":"蟲","万":"萬",
        "亿":"億","几":"幾","谁":"誰","应":"應","该":"該","须":"須","确":"確","实":"實","赞":"贊",
        "顶":"頂","帅":"帥","丑":"醜","咸":"鹹","热":"熱","凉":"涼","干":"乾","湿":"濕","净":"淨",
        "脏":"髒","旧":"舊","儿":"兒","孙":"孫","爷":"爺","妈":"媽","婶":"嬸"
    ]
    private static let tradToSimp: [Character: Character] = simpToTrad.reduce(into: [Character: Character]()) { acc, kv in
        acc[kv.value] = kv.key
    }

    /// 统一后处理：先按屏蔽词过滤，再按 convertMode 做繁简转换。
    /// 0 不转换 / 1 转简体 / 2 转繁体。
    static func postProcess(_ items: [Item], blockWords: String, convertMode: Int) -> [Item] {
        let words = parseBlockWords(blockWords)
        let table: [Character: Character]? = convertMode == 1 ? tradToSimp : (convertMode == 2 ? simpToTrad : nil)
        if words.isEmpty && table == nil { return items }
        var out: [Item] = []
        out.reserveCapacity(items.count)
        for it in items {
            let lower = it.text.lowercased()
            if words.contains(where: { lower.contains($0) }) { continue }
            if let t = table {
                let converted = String(it.text.map { t[$0] ?? $0 })
                if converted != it.text {
                    out.append(Item(timeMs: it.timeMs, mode: it.mode, color: it.color,
                                    fontSize: it.fontSize, text: converted))
                    continue
                }
            }
            out.append(it)
        }
        return out
    }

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
