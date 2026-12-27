import Foundation
import MobileVLCKit
import UIKit

/**
 * 播放内核：MobileVLCKit（对应 Android libmpv）
 * - 支持自定义请求头：Cookie / Referer / User-Agent（夸克私有文件、B 站 DASH 必需）
 * - 支持 HLS（夸克会员 m3u8）、单文件 MP4、DASH 音视频分轨（input-slave 挂载副轨）
 * - 支持软解/硬解切换（--avcodec-hw=none / videotoolbox）
 */
final class PlayerEngine: NSObject {
    static let shared = PlayerEngine()

    private(set) var player: VLCMediaPlayer
    private(set) var hasStarted = false  // 当前片源是否真正开始播放过（用于缓冲期不误报位置）
    var onStateChange: ((Bool, Double, Double) -> Void)?  // playing, position, duration
    var onEnd: (() -> Void)?
    private var tickTimer: Timer?

    override init() {
        self.player = VLCMediaPlayer()
        super.init()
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

    func attach(_ view: UIView) {
        player.drawable = view
    }

    func detach() {
        player.stop()
        player.drawable = nil
    }

    /** 播放：主 URL（或 DASH 视频轨）+ 可选音频副轨 + 请求头 */
    func play(url: String, audioUrl: String? = nil, startSec: Double = 0,
              paused: Bool = false, speed: Float = 1.0,
              cookie: String = "", referrer: String = "", userAgent: String = "",
              softOnly: Bool = false, isQuark: Bool = false) {
        player.stop()
        hasStarted = false
        // P0：先挂载 drawable，确保 VLC 初始化视频输出时已有有效视图（避免首次进入黑屏）
        if player.drawable == nil {
            player.drawable = VlcDrawableHolder.shared.view
        }
        var opts: [String] = []
        opts.append(softOnly ? "avcodec-hw=none" : "avcodec-hw=videotoolbox")
        opts.append("network-caching=1500")
        opts.append("no-video-title-show")
        if isQuark {
            opts.append("http-reconnect=0")
            opts.append("adaptive-logic=predictive")
        }
        if !cookie.isEmpty { opts.append("http-cookie=\(cookie)") }
        if !referrer.isEmpty { opts.append("http-referrer=\(referrer)") }
        if !userAgent.isEmpty { opts.append("http-user-agent=\(userAgent)") }

        guard let u = URL(string: url) else { return }
        let media = VLCMedia(url: u)
        for o in opts { media.addOption(":\(o)") }
        if let audio = audioUrl, !audio.isEmpty, let au = URL(string: audio) {
            media.addOption(":input-slave=\(au.absoluteString)")
        }
        player.media = media
        player.rate = speed
        player.play()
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
        if playing { hasStarted = true }
        onStateChange?(playing, position, duration)
        if state == .ended { onEnd?() }
    }
}
