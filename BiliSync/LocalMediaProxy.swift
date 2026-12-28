import Foundation
import Dispatch
import Darwin

/**
 * 本机回环 HTTP 中继（专为 MobileVLCKit 播夸克直链用）
 *
 * 背景（iDroid 实测 + VLC 3.0 源码核对）：
 * - 夸克 m3u8 与每个 .ts 分片都强制校验 Cookie，不带 Cookie 一律 HTTP 412（Precondition Failed）；
 * - MobileVLCKit 3.6 基于 VLC 3.0.x，其 HTTP/adaptive 模块没有任何「从播放选项注入 Cookie」的入口：
 *   `http-cookie` 字符串选项在 3.0 已被移除（只剩 `http-referrer` / `http-user-agent` 生效），
 *   Cookie 只存在内部 jar，仅由 HTTP 响应的 Set-Cookie 填充；
 * - 结果：iOS 端 VLC 请求夸克全部 412 → state=error → 黑屏（player_i.log / vlc_i.log 铁证）。
 *
 * 解法：App 在 127.0.0.1 起一个最小 HTTP 中继：
 * - VLC 播 `http://127.0.0.1:PORT/s/<base64url(原始m3u8 URL)>.m3u8`
 * - 中继用 URLSession 向上游拉取，注入 Cookie / Referer / User-Agent / Range
 * - m3u8 响应体中的每个 URI（相对/绝对，含 URI="..." 属性）改写成中继地址
 * - 分片请求同样走中继（透传 Range 与 206/Content-Range）
 * 只监听回环地址，随 App 进程存活。
 */
final class LocalMediaProxy {
    static let shared = LocalMediaProxy()
    private init() {}

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var port: UInt16 = 0
    private var cookie = ""
    private var referrer = ""
    private var userAgent = ""

    private let logLock = NSLock()
    private let logURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("proxy_i.log")

    private let uriAttrRegex: NSRegularExpression? = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\"")

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 45
        return URLSession(configuration: cfg)
    }()

    // MARK: - 对外接口

    /// 原始 URL → 中继 URL（入口带 .m3u8 后缀，便于 VLC 识别 HLS）；失败返回 nil
    func proxied(_ originalURL: String, cookie: String, referrer: String, userAgent: String) -> String? {
        lock.lock()
        self.cookie = cookie
        self.referrer = referrer
        self.userAgent = userAgent
        lock.unlock()
        guard ensureListening() else { return nil }
        lock.lock()
        let p = port
        lock.unlock()
        guard p > 0 else { return nil }
        // 只有真·HLS 才带 .m3u8 后缀（让 VLC 选 HLS 解复用）；原画直链 mp4 若也带 .m3u8，
        // VLC 会把二进制 mp4 当播放列表解析 → 立刻 state=ended / dur=0。
        let isHls = originalURL.lowercased().contains(".m3u8")
        return "http://127.0.0.1:\(p)/s/\(Self.b64url(originalURL))" + (isHls ? ".m3u8" : ".mp4")
    }

    static func b64url(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func b64urlDecode(_ s: String) -> String? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let d = Data(base64Encoded: b), let str = String(data: d, encoding: .utf8) else { return nil }
        return str
    }

    // MARK: - 监听

    private func ensureListening() -> Bool {
        lock.lock()
        if listenFD >= 0 { lock.unlock(); return true }
        lock.unlock()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { log("socket() failed errno=\(errno)"); return false }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let rc = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { log("bind failed errno=\(errno)"); close(fd); return false }
        guard listen(fd, 32) == 0 else { log("listen failed errno=\(errno)"); close(fd); return false }

        var bound = sockaddr_in()
        var blen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let grc = withUnsafeMutablePointer(to: &bound) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &blen)
            }
        }
        guard grc == 0 else { log("getsockname failed errno=\(errno)"); close(fd); return false }
        let p = UInt16(bigEndian: bound.sin_port)

        lock.lock()
        listenFD = fd
        port = p
        lock.unlock()
        log("proxy listening 127.0.0.1:\(p)")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop(fd)
        }
        return true
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            var caddr = sockaddr_in()
            var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(fd, sa, &clen)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                log("accept failed errno=\(errno)")
                break
            }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.handle(cfd)
            }
        }
    }

    // MARK: - 请求处理

    private func handle(_ fd: Int32) {
        var handedOff = false
        defer { if !handedOff { close(fd) } }
        // 客户端（VLC）提前断开时不能触发 SIGPIPE 杀进程
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // 读到请求头结束（\r\n\r\n）
        var head = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let sep = Data([13, 10, 13, 10])
        while head.range(of: sep) == nil {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { return }
            head.append(contentsOf: buf.prefix(n))
            if head.count > 131072 { return }
        }
        guard let text = String(data: head, encoding: .utf8) else { return }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { sendSimple(fd, 400, "Bad Request"); return }
        let path = String(parts[1])
        guard let mark = path.range(of: "/s/") else { sendSimple(fd, 404, "Not Found"); return }
        var encPart = String(path[mark.upperBound...])
        if let q = encPart.firstIndex(of: "?") { encPart = String(encPart[..<q]) }
        if let dot = encPart.firstIndex(of: ".") { encPart = String(encPart[..<dot]) }
        guard let upstreamString = Self.b64urlDecode(encPart), !upstreamString.isEmpty else {
            sendSimple(fd, 400, "Bad Request"); return
        }
        var rangeHeader: String?
        for l in lines.dropFirst() {
            let low = l.lowercased()
            if low.hasPrefix("range:") {
                rangeHeader = l.dropFirst(6).trimmingCharacters(in: .whitespaces)
            }
        }

        // 夸克分片 URL 的 x-oss-process 参数带 `{}`（如 if_status_eq_404{hls/ts,from_...}）；
        // 老 URL 解析器会直接返回 nil → 400。这里先显式转义再用作上游 URL（实测 %7B/%7D 返回 206）。
        var safeUp = upstreamString
        for (bad, good) in [("{", "%7B"), ("}", "%7D"), (" ", "%20"), ("\"", "%22"),
                            ("|", "%7C"), ("\\", "%5C"), ("^", "%5E"), ("<", "%3C"), (">", "%3E")] {
            safeUp = safeUp.replacingOccurrences(of: bad, with: good)
        }
        guard let upURL = URL(string: safeUp) else { sendSimple(fd, 400, "Bad URL"); return }
        var rq = URLRequest(url: upURL)
        rq.httpMethod = "GET"
        rq.timeoutInterval = 30
        lock.lock()
        let ck = cookie, rf = referrer, ua = userAgent
        lock.unlock()
        if !ck.isEmpty { rq.setValue(ck, forHTTPHeaderField: "Cookie") }
        if !rf.isEmpty { rq.setValue(rf, forHTTPHeaderField: "Referer") }
        if !ua.isEmpty { rq.setValue(ua, forHTTPHeaderField: "User-Agent") }
        if let r = rangeHeader, !r.isEmpty { rq.setValue(r, forHTTPHeaderField: "Range") }
        rq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        // 非 HLS 直链（夸克 flag=ho 原画直链，常见为 GB 级 mp4/mkv 转封装）：
        // 旧实现用 dataTask 把整个响应收完才回给 VLC，40 秒等待超时 → 504（player 日志全是 buffering）。
        // 改为边收边转发、透传 Range/206，VLC 可以立刻起播和任意 seek。
        let lowerUp = upstreamString.lowercased()
        let looksPlaylist = lowerUp.contains(".m3u8") || lowerUp.contains("mpegurl")
        if !looksPlaylist {
            handedOff = true
            startStream(fd: fd, request: rq, upstream: upstreamString)
            return
        }

        let box = RespBox()
        let sem = DispatchSemaphore(value: 0)
        session.dataTask(with: rq) { d, r, e in
            box.data = d
            box.resp = r as? HTTPURLResponse
            box.err = e
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + 40) == .timedOut {
            log("upstream timeout \(upstreamString.prefix(90))")
            sendSimple(fd, 504, "Gateway Timeout")
            return
        }
        if let e = box.err {
            log("upstream err=\(e.localizedDescription) url=\(upstreamString.prefix(90))")
            sendSimple(fd, 502, "Bad Gateway")
            return
        }
        guard let http = box.resp else { sendSimple(fd, 502, "No Response"); return }
        let body = box.data ?? Data()
        let isM3U8 = upstreamString.lowercased().contains(".m3u8")
            || (http.mimeType ?? "").lowercased().contains("mpegurl")
        if isM3U8 && (200..<300).contains(http.statusCode) {
            let txt = String(data: body, encoding: .utf8) ?? ""
            let rewritten = Data(rewriteM3U8(txt, base: upURL).utf8)
            log("m3u8 status=\(http.statusCode) in=\(body.count) out=\(rewritten.count)")
            send(fd, 200, "OK", [
                ("Content-Type", "application/vnd.apple.mpegurl"),
                ("Content-Length", "\(rewritten.count)"),
                ("Accept-Ranges", "none"),
            ], rewritten)
            return
        }
        if http.statusCode >= 400 {
            log("upstream status=\(http.statusCode) mime=\(http.mimeType ?? "") url=\(upstreamString.prefix(90))")
        }
        var hdrs: [(String, String)] = [
            ("Content-Type", http.mimeType ?? "application/octet-stream"),
            ("Content-Length", "\(body.count)"),
            ("Accept-Ranges", "bytes"),
        ]
        if let cr = http.value(forHTTPHeaderField: "Content-Range") {
            hdrs.append(("Content-Range", cr))
        }
        let reason: String
        switch http.statusCode {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 416: reason = "Range Not Satisfiable"
        default: reason = http.statusCode < 500 ? "Error" : "Server Error"
        }
        send(fd, http.statusCode, reason, hdrs, body)
    }

    private final class RespBox {
        var data: Data?
        var resp: HTTPURLResponse?
        var err: Error?
    }

    // MARK: - m3u8 重写

    private func rewriteM3U8(_ text: String, base: URL) -> String {
        var out: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                out.append(rewriteAttrURIs(line, base: base))
            } else if let p = proxyString(for: line, base: base) {
                out.append(p)
            }
        }
        out.append("")
        return out.joined(separator: "\n")
    }

    private func rewriteAttrURIs(_ line: String, base: URL) -> String {
        guard line.contains("URI=\""), let regex = uriAttrRegex else { return line }
        let ns = line as NSString
        let matches = regex.matches(in: line, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return line }
        let result = NSMutableString(string: line)
        for m in matches.reversed() {
            let r = m.range(at: 1)
            let uri = ns.substring(with: r)
            if let p = proxyString(for: uri, base: base) {
                result.replaceCharacters(in: r, with: p)
            }
        }
        return result as String
    }

    private func proxyString(for uri: String, base: URL) -> String? {
        // 不能用 URL(string: uri, relativeTo: base)：它会把分片 URL 里已有的 %2B/%3D 转义成 %252B/%253D（签名失效 → 上游 400）。
        // 这里按字符串规则解析相对地址并保留原有百分号转义，只补花括号/空格等非法字符。
        let absString: String
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") {
            absString = uri
        } else if uri.hasPrefix("//") {
            let baseStr = base.absoluteString
            if let schemeEnd = baseStr.range(of: "://") {
                absString = String(baseStr[..<schemeEnd.lowerBound]) + ":" + uri
            } else { absString = uri }
        } else if uri.hasPrefix("/") {
            let baseStr = base.absoluteString
            if let schemeEnd = baseStr.range(of: "://"),
               let hostEnd = baseStr[schemeEnd.upperBound...].firstIndex(of: "/") {
                absString = String(baseStr[..<hostEnd]) + uri
            } else { absString = uri }
        } else {
            // 相对路径：拼到 base 所在目录（base 为 m3u8 自身的 URL）
            let baseStr = base.absoluteString
            if let slash = baseStr.lastIndex(of: "/") {
                absString = String(baseStr[...slash]) + uri
            } else { absString = uri }
        }
        let safe = absString
            .replacingOccurrences(of: "{", with: "%7B")
            .replacingOccurrences(of: "}", with: "%7D")
            .replacingOccurrences(of: " ", with: "%20")
        lock.lock()
        let p = port
        lock.unlock()
        guard p > 0 else { return nil }
        return "http://127.0.0.1:\(p)/s/\(Self.b64url(safe))"
    }

    // MARK: - 非 HLS 直链：边收边转发（支持 Range / 206，不整文件缓冲）

    private func startStream(fd: Int32, request: URLRequest, upstream: String) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 6 * 3600
        let relay = StreamRelay(fd: fd, upstream: upstream, proxy: self)
        let session = URLSession(configuration: cfg, delegate: relay, delegateQueue: nil)
        relay.session = session
        let task = session.dataTask(with: request)
        relay.task = task
        task.resume()
    }

    final class StreamRelay: NSObject, URLSessionDataDelegate {
        private let fd: Int32
        private let upstream: String
        private weak var proxy: LocalMediaProxy?
        var session: URLSession?
        var task: URLSessionDataTask?
        private var headersSent = false
        private var finished = false
        private let lock = NSLock()

        init(fd: Int32, upstream: String, proxy: LocalMediaProxy) {
            self.fd = fd
            self.upstream = upstream
            self.proxy = proxy
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard !finished else { completionHandler(.cancel); return }
            guard let http = response as? HTTPURLResponse else {
                proxy?.log("stream bad response url=\(upstream.prefix(90))")
                completionHandler(.cancel)
                finish()
                return
            }
            let ct = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            let cl = http.value(forHTTPHeaderField: "Content-Length")
            var head = "HTTP/1.1 \(http.statusCode) \(LocalMediaProxy.reason(http.statusCode))\r\n"
            head += "Content-Type: \(ct)\r\n"
            if let cl = cl { head += "Content-Length: \(cl)\r\n" }
            if let cr = http.value(forHTTPHeaderField: "Content-Range") { head += "Content-Range: \(cr)\r\n" }
            head += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
            proxy?.log("stream status=\(http.statusCode) ct=\(ct) len=\(cl ?? "-") url=\(upstream.prefix(90))")
            if LocalMediaProxy.writeAll(fd: fd, data: Data(head.utf8)) {
                headersSent = true
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
                finish()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !finished else { return }
            if !LocalMediaProxy.writeAll(fd: fd, data: data) {
                proxy?.log("stream client closed url=\(upstream.prefix(90))")
                dataTask.cancel()
                finish()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let e = error, !finished {
                proxy?.log("stream err=\(e.localizedDescription) url=\(upstream.prefix(90))")
            }
            finish()
        }

        private func finish() {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            session?.invalidateAndCancel()
            close(fd)
        }
    }

    static func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 416: return "Range Not Satisfiable"
        default: return code < 500 ? "Error" : "Server Error"
        }
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        if data.isEmpty { return true }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { ok = false; return }
            var sent = 0
            let total = data.count
            while sent < total {
                let n = write(fd, base.advanced(by: sent), total - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    ok = false
                    return
                }
                if n == 0 { ok = false; return }
                sent += n
            }
        }
        return ok
    }

    // MARK: - 响应输出

    private func sendSimple(_ fd: Int32, _ code: Int, _ reason: String) {
        let body = Data((reason + "\n").utf8)
        send(fd, code, reason, [
            ("Content-Type", "text/plain"),
            ("Content-Length", "\(body.count)"),
        ], body)
    }

    private func send(_ fd: Int32, _ code: Int, _ reason: String, _ headers: [(String, String)], _ body: Data) {
        var head = "HTTP/1.1 \(code) \(reason)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            let total = out.count
            while sent < total {
                let n = write(fd, base.advanced(by: sent), total - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    break
                }
                sent += n
            }
        }
    }

    // MARK: - 日志

    fileprivate func log(_ msg: String) {
        guard let url = logURL else { return }
        let line = "\(Date().timeIntervalSince1970) \(msg)\n"
        guard let d = line.data(using: .utf8) else { return }
        logLock.lock()
        defer { logLock.unlock() }
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write(d)
            try? fh.close()
        } else {
            try? d.write(to: url)
        }
    }
}
