import Foundation
import AVFoundation
import UIKit

/**
 * 播放内核：libmpv（streamyfin MPVKit，vo=avfoundation → AVSampleBufferDisplayLayer）
 * 对应 Android 端 libmpv，seek 为播放中即时跳转（absolute+exact），无需暂停、不重建实例，
 * 彻底解决 iDroid 上 MobileVLCKit「必须暂停才可 seek、seek 卡 buffering」的问题。
 *
 * 对外接口与旧 VLC 版完全一致，SyncController / PlayerView / MediaCenter / 字幕 / 弹幕 无需改动。
 * 诊断日志落盘 Documents/player_i.log。
 */
final class PlayerEngine: NSObject {
    static let shared = PlayerEngine()

    var onStateChange: ((Bool, Double, Double) -> Void)?  // playing, position, duration
    var onEnd: (() -> Void)?
    private var bridge: MpvBridge?
    private var attachedLayer: AVSampleBufferDisplayLayer?
    private(set) var hasStarted = false
    private var lastReportAt = Date.distantPast
    private var lastReportedPos: Double = -1
    private let logLock = NSLock()
    private var logHandle: FileHandle?
    private var lastDiagLine = ""
    private var lastDiagAt = Date.distantPast
    private let logURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("player_i.log")
    private var lastPlayURL: String = ""
    private var lastPlayMediaKey: String = ""
    private var lastPlayAt = Date.distantPast
    private var loadedMediaKey: String = ""
    private var suspended = false
    var isSuspended: Bool { suspended }
    private var intendedPaused = false
    private var currentSpeed: Float = 1.0
    private var currentDuration: Double = 0
    private var currentPos: Double = 0
    private var isBufferingFlag = false
    private var isPlayingFlag = false
    private var isPausedFlag = false
    private var seekTargetPos: Double?
    private var seekStartedAt = Date.distantPast
    var isSeeking: Bool { seekTargetPos != nil }
    var seekingTarget: Double? { seekTargetPos }
    private var playGeneration = 0

    private struct PlaySpec {
        var url: String
        var audioUrl: String?
        var startSec: Double
        var paused: Bool
        var speed: Float
        var cookie: String
        var referrer: String
        var userAgent: String
        var softOnly: Bool
        var isQuark: Bool
    }
    private var lastSpec: PlaySpec?

    var isBuffering: Bool { isBufferingFlag }
    var isActive: Bool { bridge != nil }
    var isPlaying: Bool { isPlayingFlag }
    var position: Double { bridge?.position ?? currentPos }
    var duration: Double { bridge?.duration ?? currentDuration }

    func mediaKey(_ url: String) -> String {
        guard let u = URL(string: url), let last = u.path.split(separator: "/").last else { return url }
        return String(last)
    }

    override init() {
        super.init()
        diag("=== PlayerEngine (libmpv) init ===", force: true)
    }

    private func diag(_ msg: String, force: Bool = false) {
        guard let url = logURL else { return }
        let now = Date()
        if !force, msg == lastDiagLine, now.timeIntervalSince(lastDiagAt) < 0.05 { return }
        lastDiagLine = msg
        lastDiagAt = now
        let line = String(format: "%.6f %@\n", now.timeIntervalSince1970, msg)
        if logHandle == nil {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            logHandle = try? FileHandle(forWritingTo: url)
            logHandle?.seekToEndOfFile()
        }
        if let data = line.data(using: .utf8) {
            try? logHandle?.write(contentsOf: data)
        }
    }

    /// 由视频承载视图调用：取出其 AVSampleBufferDisplayLayer，供后续起播使用
    func attach(_ view: UIView) {
        if let layer = view.layer as? AVSampleBufferDisplayLayer {
            attachedLayer = layer
            layer.videoGravity = .resizeAspect
            diag("attach layer=\(layer)", force: true)
            return
        }
        // 兜底：动态创建一个 AVSampleBufferDisplayLayer 加到 view 上
        let l = AVSampleBufferDisplayLayer()
        l.frame = view.bounds
        l.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        l.videoGravity = .resizeAspect
        view.layer.addSublayer(l)
        attachedLayer = l
        diag("attach: added AVSampleBufferDisplayLayer \(l)", force: true)
    }

    func detach() {
        diag("detach (terminate mpv)", force: true)
        suspended = true
        playGeneration += 1
        bridge?.terminate()
        bridge = nil
        isPlayingFlag = false
        isBufferingFlag = false
        isPausedFlag = true
        MediaCenter.shared.update(title: AppState.shared.result?.title ?? "BiliSync",
                                  cover: AppState.shared.result?.cover ?? "",
                                  pos: 0, dur: 0, rate: 1, playing: false)
    }

    func play(url: String, audioUrl: String? = nil, startSec: Double = 0,
              paused: Bool = false, speed: Float = 1.0,
              cookie: String = "", referrer: String = "", userAgent: String = "",
              softOnly: Bool = false, isQuark: Bool = false) {
        let now = Date()
        let mkey = mediaKey(url)
        let spec = PlaySpec(url: url, audioUrl: audioUrl, startSec: startSec, paused: paused,
                            speed: speed, cookie: cookie, referrer: referrer, userAgent: userAgent,
                            softOnly: softOnly, isQuark: isQuark)
        // 同一片源 3s 内且已在播：忽略重复调用，避免打断起播
        if mkey == lastPlayMediaKey, now.timeIntervalSince(lastPlayAt) < 3.0, isActive, !suspended {
            diag("skip dup play (same media within 3s)", force: true)
            return
        }
        lastPlayURL = url
        lastPlayMediaKey = mkey
        lastPlayAt = now
        lastSpec = spec
        loadedMediaKey = mkey
        suspended = false
        intendedPaused = paused
        currentSpeed = speed
        startFresh(spec: spec)
    }

    private func startFresh(spec: PlaySpec) {
        playGeneration += 1
        let gen = playGeneration
        bridge?.terminate()
        bridge = nil

        guard let layer = attachedLayer else {
            diag("play: no attached layer, defer", force: true)
            return
        }

        // 组装 mpv 选项
        var opts: [String: String] = [:]
        opts["hwdec"] = spec.softOnly ? "no" : "videotoolbox"
        opts["speed"] = String(format: "%.3f", spec.speed)
        // 防盗链请求头（Cookie / Referer / UA）
        var headers: [String] = []
        if !spec.cookie.isEmpty { headers.append("Cookie: \(spec.cookie)") }
        let effReferrer = spec.referrer.isEmpty ? (spec.isQuark ? "" : Net.biliReferer) : spec.referrer
        let effUA = spec.userAgent.isEmpty ? (spec.isQuark ? "" : Net.biliUA) : spec.userAgent
        if !effReferrer.isEmpty { headers.append("Referer: \(effReferrer)") }
        if !effUA.isEmpty { headers.append("User-Agent: \(effUA)") }
        if !headers.isEmpty {
            // mpv 的 http-header-fields 是逗号分隔的 "Name: Value" 列表（B站 Cookie/Referer/UA 不含逗号）
            opts["http-header-fields"] = headers.joined(separator: ",")
        }
        // DASH 音画分离：用 audio-file 挂载音频轨
        if let audio = spec.audioUrl, !audio.isEmpty {
            opts["audio-file"] = audio
        }
        if spec.isQuark {
            opts["http-reconnect"] = "no"
        }

        diag("play url=\(spec.url.prefix(160)) audio=\(spec.audioUrl?.prefix(60) ?? "nil") start=\(spec.startSec) paused=\(spec.paused) softOnly=\(spec.softOnly) mpv#\(gen)", force: true)
        let b = MpvBridge(layer: layer, options: opts, stateHandler: { [weak self] playing, pos, dur, buffering, paused, eof in
            self?.handleState(playing: playing, pos: pos, dur: dur, buffering: buffering, paused: paused, eof: eof, gen: gen)
        }, logHandler: { [weak self] level, message in
            self?.diag("mpv[\(level)] \(message.prefix(200))")
        })
        if b == nil {
            diag("MpvBridge init FAILED", force: true)
            return
        }
        bridge = b
        currentPos = spec.startSec
        currentDuration = 0
        hasStarted = false
        isBufferingFlag = true
        isPlayingFlag = false
        isPausedFlag = spec.paused
        seekTargetPos = nil
        b!.loadURL(spec.url, startSec: spec.startSec, paused: spec.paused)
        syncMediaCenter(playing: false)
    }

    private func handleState(playing: Bool, pos: Double, dur: Double,
                             buffering: Bool, paused: Bool, eof: Bool, gen: Int) {
        guard playGeneration == gen, !suspended else { return }
        currentPos = pos
        if dur > 0 { currentDuration = dur }
        isBufferingFlag = buffering
        isPausedFlag = paused
        isPlayingFlag = playing
        if playing { hasStarted = true }
        diag("state playing=\(playing) pos=\(pos) dur=\(dur) buf=\(buffering) paused=\(paused) eof=\(eof)")
        // seek 生效前屏蔽旧位置回调（避免进度条被拉回）
        if let tgt = seekTargetPos {
            let elapsed = Date().timeIntervalSince(seekStartedAt)
            if abs(pos - tgt) <= 2.0 || elapsed > 2.0 {
                seekTargetPos = nil
            } else {
                return
            }
        }
        let now = Date()
        if now.timeIntervalSince(lastReportAt) >= 0.2 || abs(pos - lastReportedPos) > 0.5 {
            lastReportAt = now
            lastReportedPos = pos
            onStateChange?(playing, pos, currentDuration)
        }
        syncMediaCenter(playing: playing)
        if eof { onEnd?() }
    }

    private func syncMediaCenter(playing: Bool) {
        let res = AppState.shared.result
        MediaCenter.shared.update(title: res?.title ?? "BiliSync",
                                  cover: res?.cover ?? "",
                                  pos: currentPos, dur: currentDuration,
                                  rate: currentSpeed, playing: playing)
    }

    /// mpv 播放中即时跳转，无需暂停
    func seek(_ sec: Double) {
        guard sec >= 0 else { return }
        seekTargetPos = sec
        seekStartedAt = Date()
        currentPos = sec
        diag("seek \(sec)", force: true)
        bridge?.seek(sec)
    }

    func setPaused(_ paused: Bool) {
        if suspended { return }
        intendedPaused = paused
        isPausedFlag = paused
        bridge?.setPaused(paused)
        syncMediaCenter(playing: !paused)
    }

    func setSpeed(_ speed: Float) {
        currentSpeed = speed
        bridge?.setSpeed(Double(speed))
    }
}
