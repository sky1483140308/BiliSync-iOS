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

    override init() {
        self.player = VLCMediaPlayer()
        super.init()
        diag("=== PlayerEngine init ===")
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged(_:)),
                                               name: Notification.Name("VLCMediaPlayerStateChanged"), object: player)
        self.tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, self.player.isPlaying else { return }
            self.hasStarted = true
            let pos = Double(self.player.time.intValue) / 1000.0
            let dur = Double(self.player.media?.length.intValue ?? 0) / 1000.0
            self.onStateChange?(true, pos, dur)
        }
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
        // iDroid / SwiftUI 布局完成前可能把承载 view 压成 0×0，VLC 无有效输出尺寸即黑屏。
        // 兜底强制铺满全屏，并触发布局后再绑定 drawable。
        if view.bounds.width < 1 || view.bounds.height < 1 {
            let sb = view.superview?.bounds ?? .zero
            let full = (sb.width >= 1 && sb.height >= 1) ? sb : UIScreen.main.bounds
            view.frame = full
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
        player.drawable = view
        diag("attach drawable=\(view.bounds) layer=\(String(describing: view.layer))")
    }

    func detach() {
        diag("detach (stop)")
        player.stop()
        player.drawable = nil
    }

    /** 播放：主 URL（或 DASH 视频轨）+ 可选音频副轨 + 请求头 */
    func play(url: String, audioUrl: String? = nil, startSec: Double = 0,
              paused: Bool = false, speed: Float = 1.0,
              cookie: String = "", referrer: String = "", userAgent: String = "",
              softOnly: Bool = false, isQuark: Bool = false) {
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
        opts.append("network-caching=1500")
        opts.append("no-video-title-show")
        // VLC 详细日志落盘，便于定位 vout/aout/解码失败
        if let lp = logURL?.path {
            opts.append("file-logging")
            opts.append("logfile=\(lp)")
            opts.append("verbose=2")
        }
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
        if paused { player.pause() } else { player.play() }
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
        onStateChange?(playing, position, duration)
        if state == .ended { onEnd?() }
    }
}
