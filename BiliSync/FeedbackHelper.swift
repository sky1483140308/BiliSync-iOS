import Foundation
import UIKit
import SwiftUI

/** 日志反馈码 & GitHub 发布页更新检测（对齐安卓端「我的 → 反馈与更新」） */
enum FeedbackHelper {
    static let appVersion = "0.48-clean.1"
    static let releasesURL = "https://github.com/sky1483140308/BiliSync-iOS/releases"
    static let latestAPI = "https://api.github.com/repos/sky1483140308/BiliSync-iOS/releases/latest"
    static let checkKey = "bilisync_last_update_check_at"
    static let latestTagKey = "bilisync_latest_release_tag"

    /** 组装反馈码：版本/设备/环境 + 最近脱敏日志 */
    static func buildFeedbackCode() -> String {
        var sb = "【BiliSync 反馈码】\n"
        sb += "版本: \(appVersion) (48)\n"
        let dev = UIDevice.current
        sb += "设备: \(dev.model) (\(dev.systemName) \(dev.systemVersion))\n"
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        sb += "时间: \(fmt.string(from: Date()))\n"
        sb += "同步服: \(LocalStore.shared.syncHost)\n"
        let st = AppState.shared
        sb += "账号: \(st.isLoggedIn ? "已登录" : "未登录")\(st.isVip ? "·大会员" : "")\n"
        sb += "解码: \(st.hwdecSoftOnly ? "软解" : "硬解")\n"
        sb += "--- 最近日志(已脱敏) ---\n"

        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        var lines: [String] = []
        for name in ["sync_i.log", "player_i.log", "vlc_i.log", "proxy_i.log"] {
            if let url = doc?.appendingPathComponent(name),
               let text = try? String(contentsOf: url, encoding: .utf8) {
                for l in text.split(separator: "\n").suffix(25) {
                    lines.append("\(name): \(sanitize(String(l)))")
                }
            }
        }
        if lines.isEmpty {
            sb += "(暂无日志文件)\n"
        } else {
            lines.suffix(70).forEach { sb += "\($0)\n" }
        }
        sb += "--- END ---"
        return sb
    }

    /** 脱敏：抹掉 Cookie / SESSDATA / 签名 / URL token / 长数字 ID */
    private static let rules: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: "(?i)(SESSDATA|bili_jct|DedeUserID|cookie|token|sign|auth_key|access_key|password|ptoken|stoken)[=:]\\s*[^&\\s,;\"]+"), "$1=***"),
        (try! NSRegularExpression(pattern: "https?://[^\\s\"]+"), "<URL>"),
        (try! NSRegularExpression(pattern: "\\b\\d{8,}\\b"), "<ID>")
    ]

    static func sanitize(_ raw: String) -> String {
        var s = raw
        for (re, rep) in rules {
            s = re.stringByReplacingMatches(in: s, options: [], range: NSRange(s.startIndex..<s.endIndex, in: s), withTemplate: rep)
        }
        if s.count > 240 { s = String(s.prefix(240)) + "…" }
        return s
    }

    /** 版本比较：>0 表示远端更新 */
    static func compareVersion(_ remote: String, _ local: String) -> Int {
        func nums(_ s: String) -> [Int] {
            let digits = s.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }
            return digits.compactMap { Int($0) }
        }
        let a = nums(remote), b = nums(local)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x - y }
        }
        return 0
    }

    static var latestTag: String {
        UserDefaults.standard.string(forKey: latestTagKey) ?? ""
    }

    static var hasNewVersion: Bool {
        !latestTag.isEmpty && compareVersion(latestTag, appVersion) > 0
    }

    static func badgeText() -> String {
        if hasNewVersion { return "发现新版本 \(latestTag)" }
        return latestTag.isEmpty ? "v\(appVersion)" : "已是最新"
    }

    /** 检测更新：manual=true 忽略节流；回调在主线程 */
    static func checkForUpdates(manual: Bool, completion: ((String, Bool) -> Void)? = nil) {
        let ud = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        if !manual && now - ud.double(forKey: checkKey) < 6 * 3600 { return }
        ud.set(now, forKey: checkKey)
        DispatchQueue.global(qos: .utility).async {
            var tag = ""
            var req = URLRequest(url: URL(string: latestAPI)!)
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("BiliSync-iOS", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 8
            let sem = DispatchSemaphore(value: 0)
            let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
                defer { sem.signal() }
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                tag = obj["tag_name"] as? String ?? ""
            }
            task.resume()
            _ = sem.wait(timeout: .now() + 10)
            let hasNew = !tag.isEmpty && compareVersion(tag, appVersion) > 0
            DispatchQueue.main.async {
                if !tag.isEmpty { ud.set(tag, forKey: latestTagKey) }
                completion?(tag, hasNew)
            }
        }
    }
}

/** 系统分享面板（复制/分享反馈码） */
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/** 日志反馈码底部浮层 */
struct FeedbackSheet: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var state = AppState.shared
    @State private var code = FeedbackHelper.buildFeedbackCode()
    @State private var share = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("日志反馈码").font(.system(size: 20, weight: .bold)).foregroundColor(Theme.text1)
                Spacer()
                Button("关闭") { dismiss() }.font(.system(size: 14)).foregroundColor(Theme.text3)
            }
            Text("报 Bug 时复制这段码发给开发者，已自动隐藏登录凭据与直链。")
                .font(.system(size: 12)).foregroundColor(Theme.text3)
            ScrollView {
                Text(code).font(.system(size: 10, design: .monospaced))
                    .foregroundColor(Theme.text1).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).background(Theme.surface2).cornerRadius(12)
            }
            .frame(maxHeight: 320)
            HStack(spacing: 10) {
                PrimaryButton(title: "复制反馈码") {
                    UIPasteboard.general.string = code
                    state.toast("反馈码已复制")
                }
                SecondaryButton(title: "分享…") { share = true }
            }
            Text("反馈码只包含设备信息与最近日志片段，不含播放链接、Cookie 或密码。")
                .font(.system(size: 11)).foregroundColor(Theme.text3)
        }
        .padding(20).background(Theme.bg)
        .sheet(isPresented: $share) { ActivityShareSheet(items: [code]) }
    }
}

/** 检查更新底部浮层 */
struct UpdateSheet: View {
    @Environment(\.dismiss) var dismiss
    @ObservedObject var state = AppState.shared
    @Environment(\.openURL) var openURL
    @State private var tag = FeedbackHelper.latestTag
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("检查更新").font(.system(size: 20, weight: .bold)).foregroundColor(Theme.text1)
                Spacer()
                Button("关闭") { dismiss() }.font(.system(size: 14)).foregroundColor(Theme.text3)
            }
            Text("当前版本 v\(FeedbackHelper.appVersion)").font(.system(size: 12)).foregroundColor(Theme.text3)
            meUpdateCard(title: "当前版本", value: "v\(FeedbackHelper.appVersion)")
            meUpdateCard(title: "最新版本", value: checking ? "检查中…" : (tag.isEmpty ? "暂无发布" : tag))
            PrimaryButton(title: "前往 GitHub 发布页") {
                if let url = URL(string: FeedbackHelper.releasesURL) { openURL(url) }
                dismiss()
            }
            SecondaryButton(title: "重新检查") {
                checking = true
                FeedbackHelper.checkForUpdates(manual: true) { t, hasNew in
                    checking = false
                    tag = t
                    state.toast(t.isEmpty ? "暂时无法获取版本信息（暂无发布或网络不可用）"
                                : (hasNew ? "发现新版本 \(t)" : "已是最新版本 v\(FeedbackHelper.appVersion)"))
                }
            }
            Text("发布页可查看历史版本与更新说明。")
                .font(.system(size: 11)).foregroundColor(Theme.text3)
        }
        .padding(20).background(Theme.bg)
        .onAppear {
            FeedbackHelper.checkForUpdates(manual: true) { t, _ in tag = t }
        }
    }

    private func meUpdateCard(title: String, value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text2)
            Spacer()
            Text(value).font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1)
        }
        .padding(.vertical, 11).padding(.horizontal, 14)
        .background(Theme.surface).cornerRadius(14)
    }
}
