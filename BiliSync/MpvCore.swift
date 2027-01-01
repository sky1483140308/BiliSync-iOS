import Foundation
import UIKit
import AVFoundation
import Darwin
import MPVKit

/**
 * mpv 原生内核（三端统一，对齐 PC MpvPlayer.cs / 安卓 MpvView）。
 *
 * 为什么上 mpv：
 * - 与 PC / 安卓同构，彻底去掉 iOS 独有的 LocalMediaProxy 中继；
 * - libmpv 原生支持 http-header-fields 注入 Cookie/Referer/UA，夸克/B 站直链直连；
 * - 中继消失后，夸克 TS 直链因上游 200 分片 + Connection: close 反复重连导致的
 *   TS discontinuity / no reference clock / 时间轴基准重置归零从根上消除。
 *
 * 渲染：vo=avfoundation（streamyfin/MPVKit 内置），把 AVSampleBufferDisplayLayer
 * 的指针作为 wid 交给 mpv，支持 VideoToolbox 硬解 / HDR / Dolby Vision。
 *
 * 触点对齐 AVPlayerCore：load / seek / play / pause / setRate / position / duration /
 * playingNow / isBufferingNow / failedNow + onEvent 状态回调。
 */
final class MpvCore: NSObject {
    enum Ev { case playing, paused, buffering, ended, error }
    var onEvent: ((Ev, Double, Double) -> Void)?

    /// 每次 load 独立的运行令牌：teardown 只停止本轮事件线程，避免旧线程误读新一轮的
    /// running=true 而永不退出（曾导致销毁旧 handle 时与旧事件线程竞争）
    private final class RunToken {
        private let lock = NSLock()
        private var stopped = false
        func stop() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    private var handle: OpaquePointer?
    private var runToken: RunToken?
    /// 保护 handle / eventThread / teardown 的串行化，避免 load 与 deinit 并发销毁
    private let lifeLock = NSLock()
    /// eventLoop 退出信号：teardown 先 mpv_wakeup 唤醒 wait_event，等该信号后再销毁
    private var doneSem: DispatchSemaphore?
    /// mpv 销毁串行队列：不得在主线程同步 mpv_terminate_destroy —— vo_avfoundation 的 uninit()
    /// 在非 composite 模式下会 dispatch_sync(main_queue)，主线程若正阻塞在销毁调用上会死锁。
    /// 异步销毁同时保留旧 displayLayer 生命周期到销毁完成，避免 vo 访问已释放图层。
    private let destroyQueue = DispatchQueue(label: "MpvCore.destroy", qos: .utility)
    private var displayLayer: AVSampleBufferDisplayLayer?
    private weak var layerView: UIView?
    /// DASH 独立音频轨：mpv 的 audio-file 是 CLI 别名（OPT_CLI_ALIAS），libmpv API 设置不生效，
    /// 必须在 MPV_EVENT_FILE_LOADED 后用 audio-add 命令挂载（与安卓 MpvView 对齐）。
    private var pendingAudio: String?
    private var audioAdded = false
    /// 最近一次 mpv 失败原因（init/loadfile/end_file/解码器错误），供 player_i.log 诊断
    private(set) var lastError: String = ""
    /// VideoToolbox 初始化失败且连续 no frame：PlayerEngine 用它立即切软件解码，不能等缓冲超时。
    private(set) var hardwareDecodeFailed = false
    private var noFrameErrorCount = 0
    private var lastNoFrameAt = Date.distantPast

    private(set) var lastPos: Double = 0
    private(set) var lastDur: Double = 0
    /// 已稳定播放的可信位置：非主动 seek 的向下突降判为时钟错乱归零，用锚点兜底
    /// （与之前讨论的 AVPlayer anchorPos 同款，mpv 下作为额外保险层）
    private var anchorPos: Double = 0
    private let posDropGuard: Double = 5.0

    // 状态镜像：由事件循环切到主队列更新，PlayerEngine 在主线程读，避免数据竞争
    private var mpvPaused = false
    private var mpvIdle = true
    private var mpvSeeking = false
    private var mpvEnded = false
    private var mpvFailed = false
    private var pausedIntent = false
    private var rateIntent: Float = 1.0

    var position: Double {
        guard let h = handle else { return lastPos }
        var t: Double = 0
        if mpv_get_property(h, "time-pos", MPV_FORMAT_DOUBLE, &t) == 0 {
            return sanitized(t)
        }
        return lastPos
    }
    var duration: Double {
        guard let h = handle else { return lastDur }
        var d: Double = 0
        if mpv_get_property(h, "duration", MPV_FORMAT_DOUBLE, &d) == 0, d.isFinite, d > 0 {
            lastDur = d
        }
        return lastDur
    }
    var playingNow: Bool { !mpvIdle && !mpvPaused && !mpvEnded && !mpvFailed }
    var isBufferingNow: Bool { mpvSeeking || (mpvIdle && !mpvPaused && !mpvEnded && !mpvFailed) }
    var failedNow: Bool { mpvFailed }
    var endedNow: Bool { mpvEnded }

    private func sanitized(_ t: Double) -> Double {
        guard t.isFinite, t >= 0 else { return lastPos }
        if anchorPos > 0.5 && t < anchorPos - posDropGuard { return anchorPos }
        if t > 0.5 { anchorPos = max(anchorPos, t) }
        lastPos = t
        return t
    }

    /// 把渲染层挂到共享 surface（与 VLC/AVPlayer 同一视图容器）
    func attach(_ view: UIView) {
        layerView = view
        guard let l = displayLayer else { return }
        l.frame = view.bounds
        if l.superlayer !== view.layer {
            view.layer.addSublayer(l)
        }
    }

    /// 整载新片源（mpv 重建开销低，不做实例复用）
    func load(url: URL, headers: [String: String], audioUrl: String? = nil,
              startSec: Double, paused: Bool, rate: Float,
              softOnly: Bool, isQuark: Bool, into view: UIView) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        teardown()
        pausedIntent = paused
        rateIntent = rate
        lastPos = startSec > 0.5 ? startSec : 0
        lastDur = 0
        anchorPos = startSec > 0.5 ? startSec : 0
        mpvPaused = paused
        mpvIdle = true
        mpvSeeking = false
        mpvEnded = false
        mpvFailed = false
        lastError = ""
        hardwareDecodeFailed = false
        noFrameErrorCount = 0
        lastNoFrameAt = .distantPast
        pendingAudio = (audioUrl?.isEmpty == false) ? audioUrl : nil
        audioAdded = false
        layerView = view

        // 创建 AVSampleBufferDisplayLayer 作为 vo=avfoundation 的绘制目标
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        displayLayer = layer

        guard let handle = mpv_create() else {
            lastError = "mpv_create failed"
            mpvLog("mpv_create FAILED")
            mpvFailed = true
            DispatchQueue.main.async { self.onEvent?(.error, self.lastPos, self.lastDur) }
            return
        }
        lifeLock.lock()
        self.handle = handle
        lifeLock.unlock()
        _ = mpv_set_option_string(handle, "config", "no")
        // MPVKit 这个分支删掉了上游「默认关闭 TLS 校验」补丁，tls-verify 默认 true；
        // 但内嵌 GnuTLS 无 iOS 系统根证书库，连 B站/夸克 HTTPS 直链全部报
        // 「Peer certificate failed verification」(-13)。必须显式关闭校验
        // （对齐 Streamyfin：每个播放器都要自行设置 tls-verify/tls-ca-file）。
        _ = mpv_set_option_string(handle, "tls-verify", "no")
        // wid 必须是 AVSampleBufferDisplayLayer 对象指针（mpv vo_avfoundation 协议）
        var wid = Int64(bitPattern: UInt64(UInt(bitPattern: Unmanaged.passUnretained(layer).toOpaque())))
        _ = mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
        _ = mpv_set_option_string(handle, "vo", "avfoundation")
        _ = mpv_set_option_string(handle, "ao", "audiounit")
        // 当前 iOS 27.2.1 现场已实锤部分设备的 VideoToolbox H.264 初始化失败：
        // "Failed setup for format videotoolbox_vld" + "no frame!"。softOnly 必须真正生效，
        // 否则 mpv 会一直停在 idle/buffering，主界面看起来像卡死。
        // 默认仍保留 auto-safe；检测到连续 no-frame 后由 PlayerEngine 立即重启为 hwdec=no。
        _ = mpv_set_option_string(handle, "hwdec", softOnly ? "no" : "auto-safe")
        _ = mpv_set_option_string(handle, "hwdec-codecs", "all")
        _ = mpv_set_option_string(handle, "hr-seek", "yes")
        _ = mpv_set_option_string(handle, "sub-auto", "fuzzy")
        _ = mpv_set_option_string(handle, "slang", "zh-CN,zh,chi,Chinese")
        // 网络容错参数对齐 PC MpvPlayer.cs（夸克线路 reconnect=0 避免重连打乱 TS 时钟）
        _ = mpv_set_option_string(handle, "network-timeout", "12")
        if isQuark {
            _ = mpv_set_option_string(handle, "stream-lavf-o", "reconnect=0")
            _ = mpv_set_option_string(handle, "demuxer-readahead-secs", "4")
            _ = mpv_set_option_string(handle, "demuxer-max-bytes", "320MiB")
            _ = mpv_set_option_string(handle, "demuxer-max-back-bytes", "24MiB")
            _ = mpv_set_option_string(handle, "cache-pause-wait", "0.4")
        } else {
            _ = mpv_set_option_string(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
            _ = mpv_set_option_string(handle, "demuxer-readahead-secs", "20")
            _ = mpv_set_option_string(handle, "demuxer-max-bytes", "96MiB")
            _ = mpv_set_option_string(handle, "demuxer-max-back-bytes", "24MiB")
            _ = mpv_set_option_string(handle, "cache-pause-wait", "1.5")
        }
        // 自定义请求头：mpv 的 http-header-fields 是逗号分隔的字符串列表，值里逗号/反斜杠需转义
        let hdrFields = headers.map { Self.escapeListValue("\($0): \($1)") }
            .joined(separator: ",")
        if !hdrFields.isEmpty {
            _ = mpv_set_option_string(handle, "http-header-fields", hdrFields)
        }
        if let audio = audioUrl, !audio.isEmpty {
            // 注意：不能在这里设 audio-file —— 它是 CLI 别名（OPT_CLI_ALIAS）libmpv 无效；
            // 已记入 pendingAudio，等 FILE_LOADED 后由 audio-add 命令挂载
            mpvLog("mpv pending audio url=\(audio.prefix(80))")
        }
        // start 让 mpv 打开流时直接定位，避免起播后 seek 被吞
        if startSec > 0.5 {
            _ = mpv_set_option_string(handle, "start", "\(startSec)")
        }
        _ = mpv_set_option_string(handle, "pause", paused ? "yes" : "no")
        _ = mpv_set_option_string(handle, "speed", "\(rate)")
        mpv_request_log_messages(handle, "warn")
        // 观察状态属性（position 由 PlayerEngine 的 tickTimer 主动读，避免高频事件）
        for prop in ["pause", "core-idle", "seeking", "eof-reached"] {
            _ = mpv_observe_property(handle, 0, prop, MPV_FORMAT_FLAG)
        }
        _ = mpv_observe_property(handle, 0, "duration", MPV_FORMAT_DOUBLE)
        let initRc = mpv_initialize(handle)
        mpvLog("mpv init rc=\(initRc) url=\(url.absoluteString.prefix(90)) headers=[\(headers.keys.joined(separator: ","))] start=\(startSec) softOnly=\(softOnly) isQuark=\(isQuark)")
        if initRc < 0 {
            mpvFailed = true
            lastError = "mpv_initialize rc=\(initRc)"
            mpvLog("mpv initialize FAILED rc=\(initRc)")
            DispatchQueue.main.async { self.onEvent?(.error, self.lastPos, self.lastDur) }
            return
        }
        let a0 = strdup("loadfile")
        let a1 = strdup(url.absoluteString)
        var args: [UnsafePointer<CChar>?] = [UnsafePointer(a0), UnsafePointer(a1), nil]
        let loadRc = mpv_command(handle, &args)
        free(a0); free(a1)
        mpvLog("mpv loadfile rc=\(loadRc)")
        if loadRc < 0 {
            mpvFailed = true
            lastError = "loadfile rc=\(loadRc)"
            DispatchQueue.main.async { self.onEvent?(.error, self.lastPos, self.lastDur) }
            return
        }
        let sem = DispatchSemaphore(value: 0)
        let token = RunToken()
        doneSem = sem
        runToken = token
        let th = Thread { [weak self] in self?.runEventLoop(handle, done: sem, token: token) }
        th.name = "MpvCore.events"
        th.stackSize = 512 * 1024
        eventThread = th
        th.start()
    }

    private var eventThread: Thread?

    private static func escapeListValue(_ v: String) -> String {
        v.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: ",", with: "\\,")
    }

    private func runEventLoop(_ h: OpaquePointer, done: DispatchSemaphore, token: RunToken) {
        // 结束时发信号：teardown 会先 mpv_wakeup 唤醒 wait_event，等本线程彻底退出后
        // 才 mpv_terminate_destroy(h)，杜绝「事件线程还在 mpv_wait_event(h) 时 h 已被释放」的 use-after-free 崩溃
        defer { done.signal() }
        while !token.isStopped {
            guard let ev = mpv_wait_event(h, 0.2) else { continue }
            let e = ev.pointee
            let id = e.event_id
            if id == MPV_EVENT_NONE { continue }
            if id == MPV_EVENT_SHUTDOWN {
                // 非主动 teardown 时收到 SHUTDOWN（token 未停）→ 视为播放错误
                if !token.isStopped {
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.handle == h else { return }
                        self.mpvFailed = true
                        self.lastError = "unexpected shutdown"
                        self.onEvent?(.error, self.position, self.duration)
                    }
                }
                break
            }
            var propName = ""
            var propFlag: Int32 = 0
            var isEof = false
            var endError = 0
            var logLine = ""
            if id == MPV_EVENT_PROPERTY_CHANGE, let data = e.data {
                let p = data.load(as: mpv_event_property.self)
                if let name = p.name { propName = String(cString: name) }
                // MPV_FORMAT_FLAG 的 C 基础类型是 int（32 位）
                if p.format == MPV_FORMAT_FLAG, let pd = p.data { propFlag = pd.load(as: Int32.self) }
            } else if id == MPV_EVENT_END_FILE, let data = e.data {
                let ef = data.load(as: mpv_event_end_file.self)
                isEof = (ef.reason == MPV_END_FILE_REASON_EOF)
                endError = Int(ef.error)
            } else if id == MPV_EVENT_LOG_MESSAGE, let data = e.data {
                let m = data.load(as: mpv_event_log_message.self)
                let prefix = m.prefix.map { String(cString: $0) } ?? ""
                let text = m.text.map { String(cString: $0) } ?? ""
                logLine = "[\(prefix)] \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
            }
            guard !token.isStopped else { break }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.handle == h else { return }
                self.processEvent(id: id, propName: propName, propFlag: propFlag,
                                  isEof: isEof, endError: endError, logLine: logLine)
            }
        }
    }

    private func processEvent(id: mpv_event_id, propName: String, propFlag: Int32,
                              isEof: Bool, endError: Int, logLine: String) {
        if !logLine.isEmpty {
            mpvLog("mpv " + logLine)
            let low = logLine.lowercased()
            let isVideoToolboxFailure = low.contains("failed setup for format videotoolbox_vld")
            let isNoFrame = low.contains("h264: no frame") || low.contains("no frame!")
            if isVideoToolboxFailure || isNoFrame {
                let now = Date()
                if now.timeIntervalSince(lastNoFrameAt) > 5.0 { noFrameErrorCount = 0 }
                noFrameErrorCount += 1
                lastNoFrameAt = now
                // 一次 warning 不立即切换；连续两次说明当前硬解路径确实没有产出帧。
                if noFrameErrorCount >= 2 {
                    hardwareDecodeFailed = true
                    mpvFailed = true
                    lastError = "VideoToolbox H.264 no frame"
                    // 这里不能再读 mpv_get_property：硬解卡住时该同步读本身可能把主线程一起拖死。
                    onEvent?(.error, lastPos, lastDur)
                }
            }
        }
        switch id {
        case MPV_EVENT_FILE_LOADED:
            mpvEnded = false
            mpvFailed = false
            addPendingAudioIfNeeded()
            emitCurrent()
        case MPV_EVENT_PLAYBACK_RESTART:
            mpvEnded = false
            mpvFailed = false
            emitCurrent()
        case MPV_EVENT_PROPERTY_CHANGE:
            switch propName {
            case "pause": mpvPaused = propFlag != 0
            case "core-idle": mpvIdle = propFlag != 0
            case "seeking": mpvSeeking = propFlag != 0
            case "eof-reached": mpvEnded = propFlag != 0
            default: break
            }
            emitCurrent()
        case MPV_EVENT_VIDEO_RECONFIG:
            if let l = displayLayer, let v = layerView { l.frame = v.bounds }
        case MPV_EVENT_END_FILE:
            if isEof {
                mpvEnded = true
                onEvent?(.ended, position, duration)
            } else if endError != 0 {
                mpvFailed = true
                var msg = ""
                if let c = mpv_error_string(Int32(endError)) { msg = String(cString: c) }
                lastError = "end_file error=\(endError) \(msg)"
                mpvLog("mpv end_file error=\(endError) \(msg)")
                onEvent?(.error, position, duration)
            }
        default:
            break
        }
    }

    private func emitCurrent() {
        let pos = position
        let dur = duration
        if mpvFailed { onEvent?(.error, pos, dur); return }
        if mpvEnded { onEvent?(.ended, pos, dur); return }
        if mpvPaused || pausedIntent {
            onEvent?(.paused, pos, dur)
        } else if mpvSeeking || mpvIdle {
            onEvent?(.buffering, pos, dur)
        } else {
            onEvent?(.playing, pos, dur)
        }
    }

    func play() {
        pausedIntent = false
        guard let h = handle else { return }
        var flag: Int32 = 0
        _ = mpv_set_property(h, "pause", MPV_FORMAT_FLAG, &flag)
        var rate = Double(rateIntent)
        _ = mpv_set_property(h, "speed", MPV_FORMAT_DOUBLE, &rate)
    }

    func pause() {
        pausedIntent = true
        guard let h = handle else { return }
        var flag: Int32 = 1
        _ = mpv_set_property(h, "pause", MPV_FORMAT_FLAG, &flag)
    }

    func seek(to sec: Double) {
        guard sec >= 0, let h = handle else { return }
        // 主动 seek 放行合法下降（同步抬高锚点，避免被误判为归零）
        anchorPos = max(0, sec)
        lastPos = sec
        var target = sec
        _ = mpv_set_property(h, "time-pos", MPV_FORMAT_DOUBLE, &target)
    }

    func setRate(_ r: Float) {
        rateIntent = r
        guard let h = handle, !pausedIntent else { return }
        if abs(currentRate(h) - r) < 0.01 { return }
        var rate = Double(r)
        _ = mpv_set_property(h, "speed", MPV_FORMAT_DOUBLE, &rate)
    }

    private func currentRate(_ h: OpaquePointer) -> Float {
        var d: Double = 0
        if mpv_get_property(h, "speed", MPV_FORMAT_DOUBLE, &d) == 0 { return Float(d) }
        return rateIntent
    }

    /// 内嵌字幕轨（供 PlayerEngine.reportEmbeddedSubtitles 枚举，避免与本地叠加重复）
    func embeddedSubtitleTracks() -> [(id: Int, name: String)] {
        guard let h = handle,
              let cntCStr = mpv_get_property_string(h, "track-list/count") else { return [] }
        let cnt = Int(String(cString: cntCStr)) ?? 0
        mpv_free(UnsafeMutableRawPointer(cntCStr))
        var out: [(Int, String)] = []
        for i in 0..<cnt {
            guard let tCStr = mpv_get_property_string(h, "track-list/\(i)/type") else { continue }
            let type = String(cString: tCStr)
            mpv_free(UnsafeMutableRawPointer(tCStr))
            guard type == "sub" else { continue }
            var sidStr: String?
            if let p = mpv_get_property_string(h, "track-list/\(i)/id") {
                sidStr = String(cString: p); mpv_free(UnsafeMutableRawPointer(p))
            }
            var titleStr: String?
            if let p = mpv_get_property_string(h, "track-list/\(i)/title") {
                titleStr = String(cString: p); mpv_free(UnsafeMutableRawPointer(p))
            }
            let id = sidStr.flatMap { Int($0) } ?? i
            let name = (titleStr?.isEmpty == false ? titleStr : "字幕 \(id)") ?? "字幕 \(id)"
            out.append((id, name))
        }
        return out
    }

    func setEmbeddedSubtitle(_ id: Int?) {
        guard let h = handle else { return }
        _ = mpv_set_property_string(h, "sid", id.map { "\($0)" } ?? "no")
    }

    /// DASH 独立音轨挂载：audio-file 仅为 CLI 别名，libmpv 无效；FILE_LOADED 后 audio-add（对齐安卓）
    private func addPendingAudioIfNeeded() {
        guard let audio = pendingAudio, !audio.isEmpty, !audioAdded, let h = handle else { return }
        audioAdded = true
        let a0 = strdup("audio-add")
        let a1 = strdup(audio)
        var args: [UnsafePointer<CChar>?] = [UnsafePointer(a0), UnsafePointer(a1), nil]
        let rc = mpv_command(h, &args)
        free(a0); free(a1)
        mpvLog("mpv audio-add rc=\(rc) url=\(audio.prefix(80))")
    }

    func teardown() {
        lifeLock.lock()
        let token = runToken
        let h = handle
        let sem = doneSem
        let oldLayer = displayLayer
        token?.stop()
        runToken = nil
        handle = nil
        doneSem = nil
        eventThread = nil
        displayLayer = nil
        lifeLock.unlock()

        // 立即从视图摘除旧层，但保留强引用到 mpv 销毁完成（vo 仍持有该指针）
        oldLayer?.removeFromSuperlayer()
        if let h = h {
            // 异步销毁：mpv core 线程退出时 vo uninit 会 dispatch_sync(main_queue)，
            // 若主线程正同步阻塞在 mpv_terminate_destroy 上必死锁；放后台队列 + 等事件线程退出后销毁
            destroyQueue.async { [weak self] in
                if let sem = sem {
                    mpv_wakeup(h)
                    if sem.wait(timeout: .now() + 2.0) == .timedOut {
                        self?.mpvLog("mpv teardown wait eventThread timeout")
                    }
                }
                // oldLayer 强引用保持到 mpv 完全销毁（vo 持有其裸指针，提前释放会野指针）
                withExtendedLifetime(oldLayer) {
                    mpv_terminate_destroy(h)
                }
            }
        }
        layerView = nil
        lastPos = 0
        lastDur = 0
        anchorPos = 0
        mpvPaused = false
        mpvIdle = true
        mpvSeeking = false
        mpvEnded = false
        mpvFailed = false
        pendingAudio = nil
        audioAdded = false
    }

    private let mpvLogURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("mpv_i.log")
    private func mpvLog(_ msg: String) {
        guard let url = mpvLogURL else { return }
        let line = "\(Date().timeIntervalSince1970) \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
