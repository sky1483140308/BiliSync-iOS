import Foundation

/** HTTP 工具：对齐 OkHttp 的同步/异步请求，统一 UA / Referer / Cookie 处理 */
enum Net {
    static let biliUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
    static let biliReferer = "https://www.bilibili.com/"

    struct Resp {
        let code: Int
        let body: String
        let data: Data
        let headers: [String: [String]]
        var ok: Bool { (200..<300).contains(code) }
        func header(_ name: String) -> String? {
            for (k, v) in headers where k.lowercased() == name.lowercased() { return v.first }
            return nil
        }
        func headers(_ name: String) -> [String] {
            for (k, v) in headers where k.lowercased() == name.lowercased() { return v }
            return []
        }
    }

    static func request(_ url: String, method: String = "GET", headers: [String: String] = [:],
                        body: Data? = nil, timeout: TimeInterval = 15, followRedirects: Bool = true) -> Resp {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.timeoutInterval = timeout
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body

        // 使用同步 URLSession（带重定向控制）
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
        let session = URLSession(configuration: cfg, delegate: RedirectDelegate(follow: followRedirects), delegateQueue: nil)
        let sem = DispatchSemaphore(value: 0)
        var result: Resp = Resp(code: 0, body: "", data: Data(), headers: [:])
        let task = session.dataTask(with: req) { data, response, error in
            defer { sem.signal(); session.invalidateAndCancel() }
            if let http = response as? HTTPURLResponse {
                var hs: [String: [String]] = [:]
                for (k, v) in http.allHeaderFields {
                    let key = "\(k)"
                    hs[key] = [ "\(v)" ]
                }
                let d = data ?? Data()
                result = Resp(code: http.statusCode, body: String(data: d, encoding: .utf8) ?? "",
                              data: d, headers: hs)
            } else {
                result = Resp(code: -1, body: error?.localizedDescription ?? "网络错误", data: Data(), headers: [:])
            }
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        return result
    }

    static func json(_ url: String, method: String = "GET", headers: [String: String] = [:],
                     body: Data? = nil, timeout: TimeInterval = 15) -> [String: Any]? {
        let r = request(url, method: method, headers: headers, body: body, timeout: timeout)
        guard r.ok, let d = r.body.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o
    }

    static func postJSON(_ url: String, obj: [String: Any], headers: [String: String]) -> Resp {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        var h = headers
        h["Content-Type"] = "application/json;charset=UTF-8"
        return request(url, method: "POST", headers: h, body: data)
    }

    /** 探测连通性：Range 请求前 32KB，成功返回耗时毫秒，失败返回 -1 */
    static func probeLatency(_ url: String) -> Int64 {
        let t0 = Date().timeIntervalSince1970
        let r = request(url, headers: [
            "User-Agent": biliUA,
            "Referer": biliReferer,
            "Range": "bytes=0-32767"
        ], timeout: 4)
        if r.code == 200 || r.code == 206 {
            return Int64((Date().timeIntervalSince1970 - t0) * 1000)
        }
        return -1
    }

    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        let follow: Bool
        init(follow: Bool) { self.follow = follow }
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(follow ? request : nil)
        }
    }
}
