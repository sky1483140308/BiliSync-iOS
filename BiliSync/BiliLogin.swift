import Foundation
import CoreImage
import UIKit

/** B 站扫码登录：qrcode/generate -> 本地 CIQRCodeGenerator 渲染二维码 -> 轮询 qrcode/poll -> 提取 SESSDATA */
enum BiliLogin {
    private static let defs = UserDefaults.standard
    private static let ua = "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"

    struct QrSession {
        let url: String
        let key: String
        let image: UIImage?
    }
    struct AccountInfo {
        let uname: String
        let isVip: Bool
        let vipLabel: String
    }
    enum PollResult {
        case waiting(String)
        case success(String, String, AccountInfo)  // sessdata, cookie, account
        case expired(String)
        case error(String)
    }

    static var isLoggedIn: Bool { !getSessdata.isEmpty }
    static var sessdata: String { defs.string(forKey: "sessdata") ?? "" }
    static var getSessdata: String { sessdata }
    static var cookie: String { defs.string(forKey: "cookie") ?? "" }
    static var uname: String { defs.string(forKey: "uname") ?? "" }
    static var isVip: Bool { defs.bool(forKey: "isVip") }
    static var vipLabel: String { defs.string(forKey: "vipLabel") ?? "" }

    static func logout() {
        for k in ["sessdata", "cookie", "uname", "isVip", "vipLabel"] { defs.removeObject(forKey: k) }
    }

    static func generateQr() throws -> QrSession {
        guard let json = Net.json("https://passport.bilibili.com/x/passport-login/web/qrcode/generate",
                                  headers: ["User-Agent": ua]),
              json["code"] as? Int == 0, let data = json["data"] as? [String: Any],
              let url = data["url"] as? String, let key = data["qrcode_key"] as? String else {
            throw NSError(domain: "BiliLogin", code: 1, userInfo: [NSLocalizedDescriptionKey: "生成二维码失败"])
        }
        return QrSession(url: url, key: key, image: renderQr(url, 480))
    }

    static func poll(_ key: String) -> PollResult {
        Thread.sleep(forTimeInterval: 1.5)
        let r = Net.request("https://passport.bilibili.com/x/passport-login/web/qrcode/poll?qrcode_key=\(key)",
                            headers: ["User-Agent": ua, "Referer": "https://passport.bilibili.com/"])
        guard let d = r.body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              json["code"] as? Int == 0, let data = json["data"] as? [String: Any] else {
            return .error("网络异常，请重试")
        }
        switch data["code"] as? Int ?? -1 {
        case 0:
            var parts: [String: String] = [:]
            for h in r.headers("Set-Cookie") {
                let first = h.components(separatedBy: ";").first ?? ""
                if let idx = first.firstIndex(of: "=") {
                    parts[String(first[..<idx]).trimmingCharacters(in: .whitespaces)] =
                        String(first[first.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            guard let sess = parts["SESSDATA"], !sess.isEmpty else { return .error("未获取到 SESSDATA，请重试") }
            let cookieHeader = ["SESSDATA", "bili_jct", "DedeUserID", "buvid3", "buvid4"]
                .filter { parts[$0] != nil }
                .map { "\($0)=\(parts[$0]!)" }
                .joined(separator: "; ")
            return .success(sess, cookieHeader, fetchAccountInfo(cookieHeader))
        case 86101: return .waiting("等待扫码…")
        case 86090: return .waiting("已扫码，请在手机确认登录…")
        case 86038: return .expired("二维码已过期")
        default: return .waiting(data["message"] as? String ?? "等待中…")
        }
    }

    static func save(_ sessdata: String, _ cookie: String, _ account: AccountInfo) {
        defs.set(sessdata, forKey: "sessdata")
        defs.set(cookie, forKey: "cookie")
        defs.set(account.uname, forKey: "uname")
        defs.set(account.isVip, forKey: "isVip")
        defs.set(account.vipLabel, forKey: "vipLabel")
    }

    static func refreshAccount() -> AccountInfo {
        let info = fetchAccountInfo(cookie)
        defs.set(info.isVip, forKey: "isVip")
        defs.set(info.vipLabel, forKey: "vipLabel")
        if !info.uname.isEmpty { defs.set(info.uname, forKey: "uname") }
        return info
    }

    private static func fetchAccountInfo(_ cookie: String) -> AccountInfo {
        let r = Net.request("https://api.bilibili.com/x/web-interface/nav", headers: [
            "User-Agent": ua, "Referer": "https://www.bilibili.com/", "Cookie": cookie
        ])
        guard let d = r.body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let data = json["data"] as? [String: Any] else {
            return AccountInfo(uname: "", isVip: false, vipLabel: "")
        }
        let uname = data["uname"] as? String ?? ""
        let isVip = (data["vipStatus"] as? Int ?? 0) == 1 && (data["vipType"] as? Int ?? 0) > 0
        let vipLabel = (((data["vipInfo"] as? [String: Any])?["label"] as? [String: Any])?["text"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? (isVip ? "大会员" : "")
        return AccountInfo(uname: uname, isVip: isVip, vipLabel: vipLabel)
    }

    private static func renderQr(_ text: String, _ size: Int) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(text.data(using: .utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage else { return nil }
        let scale = CGFloat(size) / out.extent.width
        let scaled = out.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
