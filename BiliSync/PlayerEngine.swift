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
    // 当前已装载到 VLC 的媒体标识（用于「同片源复播」：退出播放器后再进同一房间时只 seek+play，绝不 stop）
    private var loadedMediaKey: String = ""
    // 退出播放器后的待命态：VLC 仅暂停、保留实例与 drawable，期间忽略一切恢复播放请求
    private var suspended = false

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
        diag("detach (pause, keep instance)")
        // iDroid 日志铁证：同一个 VLCMediaPlayer 一旦 stop() + drawable=nil，之后每次 play() 只有
        // probe OK 而 VLC 不再产生任何 state 事件（opening/buffering/playing 全无），必须杀进程才恢复
        // ——这就是「第二次进入房间无法播放」。而在主线程同步重建 VLCMediaPlayer() 又会把主线程卡死
        // （上一版「点返回整个应用卡死」的回归）。
        // 所以退出播放器只暂停、保留已装载媒体与 drawable；再次进房同片源直接 seek+play 复用同一实例。
        suspended = true
        if player.state == .playing || player.state == .opening || player.state == .buffering {
            player.pause()
        }
        // pause() 的状态回调在待命态被忽略，这里同步把 UI 侧暂停态置上，避免同步心跳继续上报「播放中」
        AppState.shared.paused = true
        MediaCenter.shared.clear()
        hasStarted = false
        lastPlayAt = Date.distantPast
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
        // 因此按 mediaKey 在 3s 内去重且正在起播/播放中则忽略，避免反复打断 VLC。
        // 注意：换画质/换源时资源文件名会变（192.mp4 → 30080.m4s），不会被误拦；
        // 用户手动 seek 走 seek() 不经 play，也不受影响。
        let now = Date()
        let mkey = mediaKey(url)
        let sameMedia = (mkey == lastPlayMediaKey) || (url == lastPlayURL)
        let busy = isActive
        if sameMedia, now.timeIntervalSince(lastPlayAt) < 3.0, busy {
            diag("skip dup play (same media within 3s, state=\(player.state.rawValue))")
            return
        }
        // 同片源复播（退出播放器后再进同一房间 / 重连后再次 apply）：
        // 复用已装载的媒体，只做 seek+恢复播放；绝不 stop()、不重设 media、不动 drawable。
        let reusableState = suspended || (player.state == .paused) || (player.state == .playing)
            || (player.state == .opening) || (player.state == .buffering)
        if !loadedMediaKey.isEmpty, mkey == loadedMediaKey, player.media != nil, reusableState {
            lastPlayURL = url
            lastPlayMediaKey = mkey
            lastPlayAt = now
            if !suspended, player.isPlaying {
                diag("already playing same media, ignore play (paused=\(paused))")
                if paused { player.pause() }
                return
            }
            suspended = false
            diag("resume same media (no stop) start=\(startSec) paused=\(paused) state=\(player.state.rawValue)")
            if player.drawable == nil {
                attach(VlcDrawableHolder.shared.view)
            }
            player.rate = speed
            player.play()
            let startAt = max(0, startSec)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self = self, self.loadedMediaKey == mkey else { return }
                self.seek(startAt)
            }
            if paused {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self = self, self.loadedMediaKey == mkey else { return }
                    self.player.pause()
                }
            }
            return
        }
        lastPlayURL = url
        lastPlayMediaKey = mkey
        lastPlayAt = now
        loadedMediaKey = mkey
        suspended = false
        hasStarted = false
        diag("play url=\(url.prefix(160)) audio=\(audioUrl?.prefix(80) ?? "nil") start=\(startSec) softOnly=\(softOnly) isQuark=\(isQuark)")
        // 注意：不再调用 player.stop()（iDroid 上 stop 后的实例可能再也起不来）；
        // 直接替换 media 再 play，libvlc 设置新媒体时会自行停止旧输入。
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
        // 已退出播放器（只是暂停待命）：禁止同步层/系统媒体中心把播放恢复起来（否则回到首页还在放声音）
        if suspended {
            diag("ignore setPaused(\(paused)) while suspended")
            return
        }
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
        // 待命态（已退出播放器）：pause() 触发的状态回调不再向上抛，避免影响已离开的播放页与媒体中心
        if suspended { return }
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
