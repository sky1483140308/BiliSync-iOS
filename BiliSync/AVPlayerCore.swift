import AVFoundation
import UIKit

/// AVPlayer 原生内核（PlayerEngine 第二引擎，VLC 兜底可切换）。
/// 与 VLC 触点对齐：load / seek / pause / play / rate / position / duration + 状态事件回调。
/// 约束：
///  · AVPlayer 不能带自定义 HTTP 头（Cookie/Referer/UA）——带头直链必须先过 LocalMediaProxy
///    （由 PlayerEngine.avStart 负责）；
///  · B 站 DASH 视频/音频分离双流无法合流（VLC 用 input-slave），上层已换成 mp4 合流直链；
///  · 暂停意图由 PlayerEngine 维护（intendedPaused），本类只如实上报状态。
final class AVPlayerCore: NSObject {
    enum Ev { case playing, paused, buffering, ended, error }

    /// (事件, pos, dur)；pos/dur 为已知时带值，未知带 lastPos/lastDur
    var onEvent: ((Ev, Double, Double) -> Void)?

    private var player: AVPlayer?
    private var layer: AVPlayerLayer?
    private var layerView: UIView?
    private var timeObs: Any?
    private var rateObs: NSKeyValueObservation?
    private var statusObs: NSKeyValueObservation?
    private var endedObs: NSObjectProtocol?
    private var stalledObs: NSObjectProtocol?
    private var rateIntent: Float = 1.0
    private var pausedIntent = false
    private var bufferObs: NSKeyValueObservation?
    private var seekGen = 0
    private(set) var lastPos: Double = 0
    private(set) var lastDur: Double = 0

    var position: Double {
        // 必须用 AVPlayer.currentTime()：AVPlayerItem.currentTime() 读不出真实播放时间（恒 0）——
        // 曾导致同步层与 applyPendingSeek 把本机当成 0 秒，反复把播放拽回 2 分钟前的旧 pendingSeek。
        guard let p = player else { return lastPos }
        let t = p.currentTime().seconds
        if t.isFinite && t >= 0 {
            lastPos = t
            return t
        }
        return lastPos
    }
    var duration: Double {
        if let item = player?.currentItem {
            let d = item.duration.seconds
            if d.isFinite && d > 0 { lastDur = d }
        }
        return lastDur
    }
    var playingNow: Bool { player?.timeControlStatus == .playing }
    var isBufferingNow: Bool {
        (player?.timeControlStatus == .waitingToPlayAtSpecifiedRate)
            || (player?.currentItem?.isPlaybackBufferEmpty ?? false)
    }
    var failedNow: Bool { player?.currentItem?.status == .failed }

    /// 渲染层挂到共享 surface（与 VLC drawable 同一视图容器；VLC renew 重建视图后由 attach 重挂）
    func attach(_ view: UIView) {
        layerView = view
        if layer == nil, let p = player {
            layer = AVPlayerLayer(player: p)
            layer?.videoGravity = .resizeAspect
        }
        guard let l = layer else { return }
        l.frame = view.bounds
        if l.superlayer !== view.layer {
            view.layer.addSublayer(l)
        }
    }

    /// 整载新片源（AVPlayer 重建开销低，不做实例复用，避开 VLC 实例复用的坑）
    func load(url: URL, startSec: Double, paused: Bool, rate: Float, into view: UIView) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        teardown()
        pausedIntent = paused
        rateIntent = rate
        lastPos = 0
        lastDur = 0
        let item = AVPlayerItem(url: url)
        // 缓冲策略（iDroid 实测：起播 1.7s → 可压到近乎瞬时）：不等"攒够"才播，
        // 靠两级纠偏兜底；同时把前瞻缓冲放宽到 30s，减少中段卡顿
        item.preferredForwardBufferDuration = 30
        let p = AVPlayer(playerItem: item)
        p.actionAtItemEnd = .none
        p.automaticallyWaitsToMinimizeStalling = false
        player = p
        attach(view)

        let emit: (AVPlayerCore.Ev) -> Void = { [weak self] ev in
            guard let self = self else { return }
            self.lastPos = self.position
            self.onEvent?(ev, self.lastPos, self.duration)
        }

        // 周期回调：位置推进 + 渲染层尺寸跟随（.common 防滑动停摆）
        timeObs = p.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] t in
            guard let self = self else { return }
            if t.seconds.isFinite, t.seconds >= 0 { self.lastPos = t.seconds }
            if let l = self.layer, let v = self.layerView, l.frame != v.bounds {
                l.frame = v.bounds
            }
            self.onEvent?(self.pausedIntent && p.timeControlStatus == .paused ? .paused :
                            (p.timeControlStatus == .playing ? .playing : .buffering),
                          self.lastPos, self.duration)
        }
        // 播放状态 KVO（buffering/playing/paused 精确沿）
        rateObs = p.observe(\.timeControlStatus, options: [.new]) { [weak self] pl, _ in
            guard let self = self else { return }
            switch pl.timeControlStatus {
            case .playing:
                self.onEvent?(self.pausedIntent ? .paused : .playing, self.position, self.duration)
            case .waitingToPlayAtSpecifiedRate:
                self.onEvent?(.buffering, self.position, self.duration)
            case .paused:
                self.onEvent?(.paused, self.position, self.duration)
            @unknown default:
                break
            }
        }
        // 条目失败
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            if it.status == .failed, let self = self {
                self.onEvent?(.error, self.position, self.duration)
            }
        }
        // 播完
        endedObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.onEvent?(.ended, self.position, self.duration)
        }
        // 原生缓冲洞察：bufferEmpty 比 timeControlStatus 更早感知卡顿（喂 isBuffering 提前进纠偏静默）
        bufferObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] it, _ in
            guard let self = self, it.isPlaybackBufferEmpty, !self.pausedIntent else { return }
            self.onEvent?(.buffering, self.position, self.duration)
        }
        // 卡顿
        stalledObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.onEvent?(.buffering, self.position, self.duration)
        }

        if let s = startSec > 0.5 ? startSec : nil {
            // HLS 起播即定位：宽容差 seek（零容差会让 HLS 反复拉分片表拖慢起播）
            p.seek(to: CMTime(seconds: s, preferredTimescale: 600),
                   toleranceBefore: CMTime(value: 1, timescale: 2),
                   toleranceAfter: CMTime(value: 1, timescale: 2))
        }
        if paused {
            p.pause()
        } else {
            p.rate = rateIntent
        }
    }

    func play() {
        player?.play()
        if let p = player, !pausedIntent, p.rate != rateIntent { p.rate = rateIntent }
    }

    func pause() {
        player?.pause()
    }

    func seek(to sec: Double) {
        guard sec >= 0, let p = player, let item = p.currentItem else { return }
        // 拖动风暴防护（对齐 SyncWe 队列丢弃陈旧）：取消尚未完成的旧 seek，只让最新目标生效，
        // 防旧 seek 晚到把画面拽回去（「突然回跳」类问题）
        item.cancelPendingSeeks()
        seekGen += 1
        let g = seekGen
        let d = item.duration.seconds
        let clamped = (d.isFinite && d > 0) ? min(sec, d - 0.25) : sec
        let target = max(0, clamped)
        p.seek(to: CMTime(seconds: target, preferredTimescale: 600),
               toleranceBefore: CMTime(value: 1, timescale: 2),
               toleranceAfter: CMTime(value: 1, timescale: 2)) { [weak self] finished in
            guard let self = self, finished, self.seekGen == g else { return }
            DispatchQueue.main.async { self.lastPos = target }
        }
    }

    func setRate(_ r: Float) {
        rateIntent = r
        guard let p = player, p.timeControlStatus != .paused else { return }
        // 幂等守卫：已在该倍速不再写——写 rate 会同步触发 timeControlStatus KVO，
        // 回调里若再次 setRate 会造成无限递归（栈溢出闪退）
        if abs(p.rate - r) < 0.01 { return }
        p.rate = r
    }

    func teardown() {
        if let t = timeObs { player?.removeTimeObserver(t); timeObs = nil }
        rateObs?.invalidate(); rateObs = nil
        statusObs?.invalidate(); statusObs = nil
        bufferObs?.invalidate(); bufferObs = nil
        if let e = endedObs { NotificationCenter.default.removeObserver(e); endedObs = nil }
        if let s = stalledObs { NotificationCenter.default.removeObserver(s); stalledObs = nil }
        player?.pause()
        player = nil
        layer?.removeFromSuperlayer()
        layer = nil
        layerView = nil
        lastPos = 0
        lastDur = 0
    }
}
