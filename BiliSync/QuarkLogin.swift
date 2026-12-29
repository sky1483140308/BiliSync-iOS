import Foundation
import CoreImage
import UIKit

/**
 * 夸克网盘扫码登录（对齐开源方案 quark-drive / QuarkPan 的官方扫码链路）：
 * 1) uop.quark.cn/cas/ajax/getTokenForQrcodeLogin → token
 * 2) 渲染二维码 https://su.quark.cn/4_eMHBJ?token=...&client_id=532&ssb=weblogin
 * 3) 轮询 getServiceTicketByQrcodeToken → service_ticket（50004001 等待 / 50004002 过期）
 * 4) pan.quark.cn/account/info?st=<ticket>&lw=scan → Set-Cookie 提取 __pus/__puus/__uid 等
 * 说明：扫码拿到的仍是会话 Cookie，同样会过期，但过期后 App 内扫一下即可续期，无需手动抠 Cookie。
 */
enum QuarkLogin {
    private static let clientId = "532"
    private static let ua = QuarkParser.ua
    private static let referer = "https://pan.quark.cn/"

    struct QrSession {
        let token: String
        let image: UIImage?
    }
    enum PollResult {
        case waiting(String)
        case success(String)   // 拼好的 Cookie 字符串
        case expired(String)
        case error(String)
    }

    static func generateQr() throws -> QrSession {
        let reqId = UUID().uuidString
        let url = "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin?client_id=\(clientId)&v=1.2&request_id=\(reqId)"
        guard let json = Net.json(url, headers: ["User-Agent": ua, "Referer": referer]),
              json["status"] as? Int == 2000000,
              let tok = (((json["data"] as? [String: Any])?["members"] as? [String: Any])?["token"] as? String),
              !tok.isEmpty else {
            throw NSError(domain: "QuarkLogin", code: 1, userInfo: [NSLocalizedDescriptionKey: "生成夸克登录二维码失败"])
        }
        let qrUrl = "https://su.quark.cn/4_eMHBJ?token=\(tok)&client_id=\(clientId)&ssb=weblogin&uc_param_str=&uc_biz_str=S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0"
        return QrSession(token: tok, image: renderQr(qrUrl, 480))
    }

    static func poll(_ token: String) -> PollResult {
        Thread.sleep(forTimeInterval: 2.0)
        let reqId = UUID().uuidString
        let url = "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken?client_id=\(clientId)&v=1.2&token=\(token)&request_id=\(reqId)"
        guard let json = Net.json(url, headers: ["User-Agent": ua, "Referer": referer]) else {
            return .error("网络异常，请重试")
        }
        let status = json["status"] as? Int ?? -1
        switch status {
        case 50004001: return .waiting("等待扫码…（请用夸克 App 扫码并在手机上确认）")
        case 50004002: return .expired("二维码已过期，请点「刷新二维码」")
        case 50004003: return .expired("登录失败，请重新扫码")
        case 50004004: return .expired("已取消登录")
        case 2000000:
            guard let st = (((json["data"] as? [String: Any])?["members"] as? [String: Any])?["service_ticket"] as? String),
                  !st.isEmpty else { return .error("未获取到登录凭证，请重试") }
            // 用 service_ticket 换取完整登录 Cookie
            let infoUrl = "https://pan.quark.cn/account/info?st=\(st)&lw=scan"
            let r = Net.request(infoUrl, headers: ["User-Agent": ua, "Referer": referer])
            var parts: [String: String] = [:]
            for h in r.headers("Set-Cookie") {
                // Set-Cookie 可能是逗号拼接的多条，逐条取 key=value
                for seg in h.components(separatedBy: ",") {
                    let first = seg.components(separatedBy: ";").first ?? ""
                    if let idx = first.firstIndex(of: "=") {
                        let k = String(first[..<idx]).trimmingCharacters(in: .whitespaces)
                        let v = String(first[first.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                        if !k.isEmpty { parts[k] = v }
                    }
                }
            }
            // 关键登录态字段（__pus/__puus/__uid 等）；保留全部以覆盖播放 CDN 校验所需签名
            let cookie = parts.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            guard !parts.isEmpty, parts["__pus"] != nil || parts["__puus"] != nil || parts["__uid"] != nil else {
                return .error("未从登录响应拿到 Cookie，请重新扫码或手动粘贴")
            }
            return .success(cookie)
        default:
            return .waiting(json["message"] as? String ?? "等待扫码…")
        }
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
