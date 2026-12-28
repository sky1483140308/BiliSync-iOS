import Foundation

/**
 * 外挂字幕解析：SRT / WebVTT / ASS(SSA) 统一转成与 B 站字幕一致的 SubtitleCue 时间轴。
 * 文件可能为 UTF-8（带/不带 BOM）、UTF-16（BOM）或 GBK/GB18030，按字节自动识别。
 */
enum SubtitleParser {
    private static let htmlTag = try! NSRegularExpression(pattern: "<[^>]+>")
    private static let assTag = try! NSRegularExpression(pattern: "\\{[^}]*\\}")

    static func decode(_ data: Data) -> String {
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFF && b1 == 0xFE {
                if let s = String(data: data, encoding: .utf16LittleEndian) { return stripBOM(s) }
            } else if b0 == 0xFE && b1 == 0xFF {
                if let s = String(data: data, encoding: .utf16BigEndian) { return stripBOM(s) }
            }
        }
        if let s = String(data: data, encoding: .utf8) { return stripBOM(s) }
        // 很多中文外挂字幕是 GBK/GB18030 编码
        let gb = String.Encoding(rawValue: UInt(CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))
        if let s = String(data: data, encoding: gb) { return stripBOM(s) }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static func stripBOM(_ s: String) -> String {
        if s.hasPrefix("\u{FEFF}") { return String(s.dropFirst()) }
        return s
    }

    static func parse(_ text: String, hintName: String = "") -> [SubtitleCue] {
        let t = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lower = hintName.lowercased()
        let isAss = lower.hasSuffix(".ass") || lower.hasSuffix(".ssa") || t.contains("[Events]")
        let list = isAss ? parseASS(t) : parseBlocks(t)
        return list.sorted { $0.from < $1.from }
    }

    private static func parseBlocks(_ t: String) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        let lines = t.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            guard let arrow = line.range(of: "-->") else { i += 1; continue }
            let left = String(line[..<arrow.lowerBound])
            let rightRaw = String(line[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
            let right = rightRaw.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            guard let from = parseTime(left), let to = parseTime(right) else { i += 1; continue }
            var j = i + 1
            var textLines: [String] = []
            while j < lines.count && !lines[j].trimmingCharacters(in: .whitespaces).isEmpty {
                let c = cleanText(lines[j])
                if !c.isEmpty { textLines.append(c) }
                j += 1
            }
            let content = textLines.joined(separator: "\n")
            if !content.isEmpty && to > from {
                out.append(SubtitleCue(from: from, to: to, content: content))
            }
            i = j
        }
        return out
    }

    private static func parseASS(_ t: String) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        var inEvents = false
        for raw in t.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = line.lowercased() == "[events]"
                continue
            }
            if !inEvents { continue }
            guard line.lowercased().hasPrefix("dialogue:") else { continue }
            let body = String(line.dropFirst("dialogue:".count)).trimmingCharacters(in: .whitespaces)
            let f = body.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard f.count >= 10 else { continue }
            guard let from = parseTime(String(f[1])), let to = parseTime(String(f[2])) else { continue }
            let rawDialogue = String(f[9])
            let stripped = rawDialogue.replacingOccurrences(of: assTagPattern, with: "", options: .regularExpression)
            let content = cleanText(stripped)
            if !content.isEmpty && to > from {
                out.append(SubtitleCue(from: from, to: to, content: content))
            }
        }
        return out
    }

    private static var assTagPattern: String { "\\{[^}]*\\}" }
    private static var htmlTagPattern: String { "<[^>]+>" }

    private static func cleanText(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        s = s.replacingOccurrences(of: htmlTagPattern, with: "", options: .regularExpression)
        return s.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 解析时间戳：00:00:31,440 / 00:00:31.440 / 0:00:31.44 / 00:01.500
    private static func parseTime(_ token: String) -> Double? {
        let s = token.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        if s.isEmpty { return nil }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        if parts.count < 2 || parts.count > 3 { return nil }
        var nums: [Double] = []
        for p in parts {
            let t = p.trimmingCharacters(in: .whitespaces)
            var numStr = ""
            var seenDot = false
            for ch in t {
                if ch.isNumber { numStr.append(ch) }
                else if ch == "." && !seenDot { seenDot = true; numStr.append(ch) }
                else { break }
            }
            guard let v = Double(numStr) else { return nil }
            nums.append(v)
        }
        if nums.count == 3 { return nums[0] * 3600 + nums[1] * 60 + nums[2] }
        return nums[0] * 60 + nums[1]
    }
}
