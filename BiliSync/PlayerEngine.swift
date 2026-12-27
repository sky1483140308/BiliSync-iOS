import Foundation
import MobileVLCKit
import UIKit

/**
 * 播放内核：MobileVLCKit（对应 Android libmpv）
 * - 支持自定义请求头：Cookie / Referer / User-Agent（夸克私有文件、B 站 DASH 必需）
 * - 支持 HLS（夸克会员 m3u8）、单文件 MP4、DASH 音视频分轨（input-slave 挂载副轨）
 * - 支持软解/硬解切换（--avcodec-hw=none / videotoolbox）
 * - 落盘诊断日志 Documents/player_i.log：记录 VLC 状态/选项/URL 探测，便于 iDroid 环境排障
 */
final class PlayerEngine: NSObject {
    static let shared = PlayerEngine()

    private(set) var player: VLCMediaPlayer
    private(set) var hasStarted = false  // 当前片源是否真正开始播放过（用于缓冲期不误报位置）
    var onStateChange: ((Bool, Double, Double) -> Void)?  // playing, position, duration
    var onEnd: (() -> Void)?
    private var tickTimer: Timer?
    private let logLock = NSLock()
    private let logURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("player_i.log")
    private let vlcLogURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("vlc_i.log")
    // 防止 handleList / onConnection / onRemoteDirectLink 多路径在短时间内对同一片源重复 stop+play，
    // 把刚起播的 VLC 不断打断在 opening/buffering，永远进不了稳定播放。
    // 关键：B 站每次解析/CDN 调度给同一视频的域名与签名都不同，必须按「片源标识」去重而非完整 URL。
    private var lastPlayURL: String = ""
    private var lastPlayMediaKey: String = ""
    private var lastPlayAt: Date = Date.distantPast
    private var vlcLogEnabled = false

    /// VLC 是否处于 opening/buffering（等价于安卓 pausedForCache/loading）
    var isBuffering: Bool {
        player.state == .opening || player.state == .buffering
    }

    /// 提取片源标识：忽略 CDN 域名与签名 query，只保留路径里的资源文件名（如 44720720149-1-192.mp4）
    func mediaKey(_ url: String) -> String {
        guard let u = URL(string: url), let last = u.path.split(separator: "/").last else { return url }
        return String(last)
    }

    override init() {
        self.player = VLCMediaPlayer()
        super.init()
        diag("=== PlayerEngine init ===")
        // 官方落盘 API：per-media 的 :file-logging 在 MobileVLCKit 中无效，
        // 需用 VLCLibrary 单例的 setDebugLoggingToFile: 才能拿到 vout/aout/decoder 真实报错。
        // +sharedLibrary 是类方法，perform 返回 Unmanaged，需 takeUnretainedValue 桥接；
        // 逐一尝试常见导入名，全部失败则退回 per-media 日志选项。
        self.vlcLogEnabled = false
        if let vp = vlcLogURL?.path {
            for sel in ["sharedLibrary", "shared", "sharedInstance"] {
                guard let cls = NSClassFromString("VLCLibrary") as? NSObject.Type,
                      cls.responds(to: Selector(sel)),
                      let unmanaged = cls.perform(Selector(sel)),
                      let lib = unmanaged.takeUnretainedValue() as? NSObject else { continue }
                _ = lib.perform(Selector("setDebugLoggingToFile:"), with: vp as NSString)
                self.vlcLogEnabled = true
                diag("VLC debug log file=\(vp) via \(sel) set=yes")
                break
            }
            if !self.vlcLogEnabled {
                diag("VLC debug log: VLCLibrary reflection failed")
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged(_:)),
                                               name: Notification.Name("VLCMediaPlayerStateChanged"), object: player)
        self.tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, self.player.isPlaying else { return }
            self.hasStarted = true
            let pos = Double(self.player.time.intValue) / 1000.0
            let dur = Double(self.player.media?.length.intValue ?? 0) / 1000.0
            self.onStateChange?(true, pos, dur)
            self.syncMediaCenter(playing: true)
        }
    }

    /// 同步系统媒体中心（锁屏/控制中心/灵动岛/系统空间「正在播放」）
    private func syncMediaCenter(playing: Bool) {
        let res = AppState.shared.result
        MediaCenter.shared.update(title: res?.title ?? "BiliSync",
                                  cover: res?.cover ?? "",
                                  pos: position, dur: duration,
                                  rate: player.rate, playing: playing)
    }

    private func diag(_ msg: String) {
        guard let url = logURL else { return }
        let line = "\(Date().timeIntervalSince1970) \(msg)\n"
        logLock.lock()
        defer { logLock.unlock() }
        if FileManager.default.fileExists(atPath: url.path) {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(line.data(using: .utf8) ?? Data())
                try? h.close()
            }
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /** 轻量探测直链可达性（Range 取首字节），区分「网络拿不到」与「解码/渲染失败」 */
    private func probe(_ urlString: String, cookie: String, referrer: String, userAgent: String) {
        guard let u = URL(string: urlString) else { diag("probe BAD URL: \(urlString)"); return }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if !referrer.isEmpty { req.setValue(referrer, forHTTPHeaderField: "Referer") }
        if !userAgent.isEmpty { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        let task = URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            if let e = err {
                self.diag("probe FAIL url=\(urlString) err=\(e.localizedDescription)")
            } else if let http = resp as? HTTPURLResponse {
                self.diag("probe OK url=\(urlString) status=\(http.statusCode) type=\(http.mimeType ?? "") bytes=\(data?.count ?? 0)")
            } else {
                self.diag("probe UNKNOWN url=\(urlString)")
            }
        }
        task.resume()
    }

    func attach(_ view: UIView) {
        // 绝不修改 view.frame：SwiftUI AutoLayout 负责尺寸，强行撑全屏会越界盖住聊天区并致触控失效。
        // 布局完成前 bounds 可能是 0×0，此时跳过，等 VlcVideoContainer.layoutSubviews 拿到有效尺寸再绑定。
        guard view.bounds.width >= 1 && view.bounds.height >= 1 else { return }
        // 同一个 UIView 反复赋给 player.drawable 会让 VLC 重建 vout（表现为起播一秒后卡顿/黑屏）
        if let cur = player.drawable as? UIView, cur === view {
            return
        }
        player.drawable = view
        diag("attach drawable=\(view.bounds) layer=\(String(describing: view.layer))")
    }

    func detach() {
        diag("detach (stop)")
        NotificationCenter.default.removeObserver(self, name: Notification.Name("VLCMediaPlayerStateChanged"), object: player)
        player.stop()
        player.drawable = nil
        // 关键：iDroid 上同一个 VLCMediaPlayer 单例反复 stop/detach/attach 后，vout/aout 会失效，
        // 表现为「进度条在动（VLC 报 playing）但无画面无声，必须杀进程重进才恢复」。
        // 每次退出播放器重建一个干净实例，彻底避免实例状态污染；对外部透明，drawable 仍由 attach() 绑定。
        player = VLCMediaPlayer()
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged(_:)),
                                               name: Notification.Name("VLCMediaPlayerStateChanged"), object: player)
        MediaCenter.shared.clear()
        // 退出播放器后清空去重记忆，否则重进房间时同一片源的 play 会被
        // 「skip dup play」拦掉，VLC 停在 .stopped 永远起不来（表现：第二次进房无法播放）。
        lastPlayURL = ""
        lastPlayMediaKey = ""
        lastPlayAt = Date.distantPast
        hasStarted = false
    }

    /// VLC 是否处于起播/播放中（用于同步层幂等判断，不含 .stopped）
    var isActive: Bool {
        player.state == .opening || player.state == .buffering || player.state == .playing
    }

    /** 播放：主 URL（或 DASH 视频轨）+ 可选音频副轨 + 请求头 */
    func play(url: String, audioUrl: String? = nil, startSec: Double = 0,
              paused: Bool = false, speed: Float = 1.0,
              cookie: String = "", referrer: String = "", userAgent: String = "",
              softOnly: Bool = false, isQuark: Bool = false) {
        // 多路径会同时触发对同一片源的 play，且 B 站 CDN 域名/签名每次都变，
        // 因此按 mediaKey 在 6s 内去重且正在起播/播放中则忽略，避免 player.stop() 反复打断 VLC。
        // 注意：换画质/换源时资源文件名会变（192.mp4 → 30080.m4s），不会被误拦；
        // 用户手动 seek 走 seek() 不经 play，也不受影响。
        let now = Date()
        let mkey = mediaKey(url)
        let sameMedia = (mkey == lastPlayMediaKey) || (url == lastPlayURL)
        // 只在 VLC 真正起播/播放中（opening/buffering/playing）才去重；
        // 绝不含 .stopped！否则 detach() 或 player.stop() 之后同一片源的重新 play 会被拦掉，
        // VLC 停在 stopped 永远起不来（日志铁证：skip dup play (state=0) → 第二次进房无法播放）。
        // 起播期的重复 apply 由 SyncController 层的幂等保护吸收，不靠把 stopped 也算 busy 来掩盖。
        let busy = isActive
        if sameMedia, now.timeIntervalSince(lastPlayAt) < 3.0, busy {
            diag("skip dup play (same media within 3s, state=\(player.state.rawValue))")
            return
        }
        lastPlayURL = url
        lastPlayMediaKey = mkey
        lastPlayAt = now
        diag("play url=\(url.prefix(160)) audio=\(audioUrl?.prefix(80) ?? "nil") start=\(startSec) softOnly=\(softOnly) isQuark=\(isQuark)")
        player.stop()
        hasStarted = false
        // P0：先挂载 drawable，确保 VLC 初始化视频输出时已有有效视图（避免首次进入黑屏）
        if player.drawable == nil {
            attach(VlcDrawableHolder.shared.view)
        }
        var opts: [String] = []
        // iDroid 上对 VideoToolbox/Metal 支持不完整，软解优先最稳
        opts.append(softOnly ? "avcodec-hw=none" : "avcodec-hw=videotoolbox")
        opts.append("network-caching=600")
        opts.append("no-video-title-show")
        // iDroid 上的 VLC 音频输出（AudioToolbox）可能与视频争用导致起播卡死，
        // 先允许 VLC 自动选择可用 aout；关闭不必要的额外解码线程
        opts.append("avcodec-threads=2")
        // VLC 详细日志已改由 VLCLibrary.setDebugLoggingToFile 落盘到 vlc_i.log，
        // 不再用 per-media 的 :file-logging（在 MobileVLCKit 无效且会与 diag 抢写 player_i.log）
        if isQuark {
            opts.append("http-reconnect=0")
            opts.append("adaptive-logic=predictive")
        }
        // B 站公开 CDN 直链强制校验防盗链 Referer / UA（缺失即 403 text/html），
        // Android 版 MpvView 默认带 https://www.bilibili.com/ + 桌面 UA，iOS 版必须对齐。
        // 夸克源由调用方传专属 Referer/UA/Cookie，不能套 B 站默认。
        let effReferrer = referrer.isEmpty ? (isQuark ? "" : Net.biliReferer) : referrer
        let effUA = userAgent.isEmpty ? (isQuark ? "" : Net.biliUA) : userAgent
        if !cookie.isEmpty { opts.append("http-cookie=\(cookie)") }
        if !effReferrer.isEmpty { opts.append("http-referrer=\(effReferrer)") }
        if !effUA.isEmpty { opts.append("http-user-agent=\(effUA)") }

        guard let u = URL(string: url) else { diag("play BAD URL, abort"); return }
        let media = VLCMedia(url: u)
        for o in opts { media.addOption(":\(o)") }
        if let audio = audioUrl, !audio.isEmpty, let au = URL(string: audio) {
            media.addOption(":input-slave=\(au.absoluteString)")
        }
        player.media = media
        player.rate = speed
        player.play()
        diag("play invoked opts=\(opts.joined(separator: " | "))")
        probe(url, cookie: cookie, referrer: effReferrer, userAgent: effUA)
        if startSec > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.seek(startSec)
            }
        }
        if paused {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.player.pause()
            }
        }
    }

    func seek(_ sec: Double) {
        guard sec >= 0 else { return }
        player.time = VLCTime(int: Int32(sec * 1000))
    }

    func setPaused(_ paused: Bool) {
        // 缓冲期（尚未真正起播）忽略房间同步下发的 pause，避免把刚 opening/buffering 的 VLC 卡死在 pos=0
        if paused && !hasStarted && !player.isPlaying {
            diag("ignore pause while buffering (hasStarted=false)")
            return
        }
        if paused {
            if player.state != .paused { player.pause() }
        } else {
            if player.state != .playing { player.play() }
        }
    }

    func setSpeed(_ speed: Float) { player.rate = speed }

    var position: Double { Double(player.time.intValue) / 1000.0 }
    var duration: Double { Double(player.media?.length.intValue ?? 0) / 1000.0 }
    var isPlaying: Bool { player.isPlaying }

    @objc private func stateChanged(_ notification: Notification) {
        let state = player.state
        let playing = (state == .playing)
        let sname: String
        switch state {
        case .opening: sname = "opening"
        case .buffering: sname = "buffering"
        case .playing: sname = "playing"
        case .paused: sname = "paused"
        case .stopped: sname = "stopped"
        case .ended: sname = "ended"
        case .error: sname = "error"
        @unknown default: sname = "unknown(\(state.rawValue))"
        }
        diag("state=\(sname) pos=\(position) dur=\(duration) drawable=\(player.drawable != nil)")
        if playing { hasStarted = true }
        // 关键：VLC 起播期会在 playing↔buffering 间反复抖动，buffering/opening 并不代表用户暂停。
        // 若把 buffering 当 playing=false 回调，PlayerView 会把 state.paused 置 true 并上报房间，
        // 房间再下发 paused 把刚起的播掐停 → 「进房反复暂停/播放」的正反馈抖动。
        // 只在 playing/paused/stopped/ended/error 回调暂停态；进度仍由 tickTimer 持续刷新。
        if state != .buffering && state != .opening {
            onStateChange?(playing, position, duration)
        }
        // 状态切换（起播/暂停/停止/结束）即时刷新系统媒体中心
        if state == .playing || state == .paused || state == .stopped || state == .ended {
            syncMediaCenter(playing: playing)
        }
        if state == .ended { onEnd?() }
    }
}
