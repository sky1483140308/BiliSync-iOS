import Foundation
import MobileVLCKit
import UIKit

/**
 * 播放内核：MobileVLCKit（对应 Android libmpv）
 * - 支持自定义请求头：Cookie / Referer / User-Agent（夸克私有文件、B 站 DASH 必需）
 * - 支持 HLS（夸克会员 m3u8）、单文件 MP4、DASH 音视频分轨（input-slave 挂载副轨）
 * - 支持软解/硬解切换（--avcodec-hw=none / videotoolbox）
 * - 落盘诊断日志 Documents/player_i.log：记录 VLC 状态/选项/URL 探测，便于 iDroid 环境排障
 *
 * iDroid 实测结论（日志铁证）：
 * 1) 同一个 VLCMediaPlayer 实例在 paused/stopped 后「替换 media」或 stop()+drawable=nil，
 *    会永久停留在 paused/stopped，之后 play() 不再产生任何 state 事件（只有 probe OK）；
 *    而全新创建的 VLCMediaPlayer 实例 + 全新 drawable 视图可以 100% 正常起播。
 * 2) 因此现在「换片源」一律重建全新实例 + 全新 drawable（旧实例仅退役、后台释放，不在主线程析构），
 *    同片源复播仍走 pause→play 复用当前实例；一旦复播 3.5s 内没有进入 opening/buffering/playing，
 *    看门狗自动重建全新实例重试，彻底杜绝「重启 App 才能恢复」。
 * 3) 统一由状态机在首次进入 playing 时执行待定 seek，避免起播瞬间 seek 把 VLC 打回 0。
 */
final class PlayerEngine: NSObject {
    static let shared = PlayerEngine()

    private(set) var player: VLCMediaPlayer
    private(set) var hasStarted = false  // 当前片源是否真正开始播放过（用于缓冲期不误报位置）
    var onStateChange: ((Bool, Double, Double) -> Void)?  // playing, position, duration
    var onEnd: (() -> Void)?
    private var tickTimer: Timer?
    private let logLock = NSLock()
    private var logHandle: FileHandle?
    private var lastDiagLine = ""
    private var lastDiagAt = Date.distantPast
    private let logURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("player_i.log")
    private let vlcLogURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("vlc_i.log")
    // 防止 handleList / onConnection / onRemoteDirectLink 多路径在短时间内对同一片源重复起播
    private var lastPlayURL: String = ""
    private var lastPlayMediaKey: String = ""
    private var lastPlayAt: Date = Date.distantPast
    private var vlcLogEnabled = false
    // 当前已装载到 VLC 的媒体标识（同片源复播：只 seek+play，不重建）
    private var loadedMediaKey: String = ""
    // 退出播放器后的待命态：VLC 仅暂停、保留实例与 drawable，期间忽略一切恢复播放请求
    private var suspended = false
    var isSuspended: Bool { suspended }
    // 起播看门狗 / 重试 / 待定 seek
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
    private var playGeneration = 0
    private var watchdog: DispatchWorkItem?
    // ---- 换源/加载/卡顿周期看门狗（对齐安卓 PlayerActivity tick 的 load/stall 自愈）----
    // 旧实现只有 startFresh 后的一次性 3.5s 检查：只要 VLC 进了 opening/buffering 就放行，
    // 之后无论卡在缓冲、报错还是 stopped 都没人再管 —— 夸克单文件 MP4 的 moov 头可达 90MB，
    // 读完前一直 opening/buffering，真失败时却又停在 error 黑屏。
    // 现在改为 2s 周期巡查：加载期给夸克 120s / 普通片源 22s 预算，超时才重建重试；
    // 播放中位置连续 25s/12s 不前进也重建续播；重建多次仍失败才提示用户。
    private var monitorTimer: Timer?
    private var loadingSince: Date?
    private var lastAdvanceAt = Date.distantPast
    private var lastAdvancePos: Double = -1
    /// 播放器应处于的倍速：暂停中收到倍速同步时先记录，恢复播放时应用（VLC 对 paused player 设置 rate>0 会直接开播）
    private(set) var currentRate: Float = 1.0

    // MARK: 三内核（mpv 默认 / AVPlayer / VLC 兜底），顶栏可切换，选择持久化
    // mpv 与 PC/安卓同构，直连带 Cookie、不依赖 LocalMediaProxy，根治夸克 TS 直链归零
    enum EngineKind: String { case mpv, avplayer, vlc }
    /// 当前偏好（切换在下次 play/switchEngine 生效）
    var engineKind: EngineKind {
        // 默认 mpv 内核（三端统一）；AVPlayer / VLC 留作顶栏一键兜底
        EngineKind(rawValue: UserDefaults.standard.string(forKey: "player_engine") ?? "") ?? .mpv
    }
    static func setEngineKind(_ k: EngineKind) {
        UserDefaults.standard.set(k.rawValue, forKey: "player_engine")
    }
    /// 实际加载当前片源所用的引擎（运行时 getter 以此为准）
    private(set) var loadedEngine: EngineKind = .mpv
    private(set) lazy var av = AVPlayerCore()
    private(set) lazy var mpv = MpvCore()
    /// AV 事件标记：ended/error 由事件置位，tickMonitor 用 coreStateKind 读取
    private var avEndedFlag = false
    private var avFailedFlag = false

    /// 最后一次确认在推进的播放位置：VLC 报错挂掉后 position 会读出 0，
    /// 重建续播时用这个兜底——否则「网络错误 → 内核重建 → 从 0 起播」＝播放中归零
    private var lastGoodPos: Double = 0
    private var rebuildCount = 0
    private var lastRebuildAt = Date.distantPast
    private var ignoreStaleUntil = Date.distantPast
    /// 换源/加载重试耗尽时回调（上层弹 toast）
    var onLoadTimeout: ((String) -> Void)?
    private var pendingSeek: Double?
    private var intendedPaused = false
    private var stateObs: NSObjectProtocol?
    /// 内嵌字幕轨已枚举的播放代次（避免每次 playing 回调重复枚举）
    private var embeddedReportedGen: Int = -1
    // 本地拖动进度：记录目标与开始时间，seek 生效前不把旧位置回调给 UI/同步层（否则进度条被 tick 拉回=「拖动没反应」）
    private var seekTargetPos: Double?
    private var seekStartedAt = Date.distantPast
    var isSeeking: Bool { seekTargetPos != nil }
    var seekingTarget: Double? { seekTargetPos }

    /// 真实暂停意图（由 setPaused / play(spec) 维护），与 UI 镜像 state.paused 区分。
    /// 拖动 seek 进 buffering 时 onStateChange 不回调，UI 镜像会滞留旧值；同步上报必须以本属性为准，
    /// 否则缓冲期会把过期的 paused=true 广播给房间，把安卓掐停并陷入「暂停回声」永不复播。
    var pauseIntended: Bool { intendedPaused }
    /// 是否处于 opening/buffering（等价于安卓 pausedForCache/loading）
    var isBuffering: Bool {
        switch loadedEngine {
        case .mpv: return mpv.isBufferingNow
        case .avplayer: return av.isBufferingNow
        case .vlc: return player.state == .opening || player.state == .buffering
        }
    }
    /// 是否处于起播/播放中（用于同步层幂等判断，不含 stopped/paused）
    var isActive: Bool {
        switch loadedEngine {
        case .mpv: return mpv.playingNow || mpv.isBufferingNow
        case .avplayer: return av.playingNow || av.isBufferingNow
        case .vlc: return player.state == .opening || player.state == .buffering || player.state == .playing
        }
    }
    private var corePlaying: Bool {
        switch loadedEngine {
        case .mpv: return mpv.playingNow
        case .avplayer: return av.playingNow
        case .vlc: return player.isPlaying
        }
    }
    private enum CoreState { case playing, buffering, paused, ended, error, idle }
    private var coreStateKind: CoreState {
        switch loadedEngine {
        case .mpv:
            if mpv.endedNow { return .ended }
            if mpv.failedNow { return .error }
            if mpv.playingNow { return .playing }
            if mpv.isBufferingNow { return .buffering }
            return intendedPaused ? .paused : .buffering
        case .avplayer:
            if avEndedFlag { return .ended }
            if avFailedFlag { return .error }
            if av.playingNow { return .playing }
            if av.isBufferingNow { return .buffering }
            // 加载窗内未预期 paused 按 buffering 处理（交给监控超时自愈，避免误判起播失败）
            return intendedPaused ? .paused : .buffering
        case .vlc:
            switch player.state {
            case .playing: return .playing
            case .opening, .buffering: return .buffering
            case .paused: return .paused
            case .ended: return .ended
            case .error: return .error
            case .stopped: return .idle
            @unknown default: return .idle
            }
        }
    }

    /// 提取片源标识：忽略 CDN 域名与签名 query，保留完整路径。
    /// 不能只取路径末段文件名：B 站 DASH 的文件名本身唯一（如 44720720149-1-192.mp4），
    /// 但夸克 HLS 所有集/所有画质的路径末段都是 media.m3u8，只取末段会把「切集」「换画质」
    /// 误判成同一片源 → play() 直接 already playing same media 忽略，表现为 iOS 端不切集、
    /// 成员端却切到了新集；也会让换画质无效。
    func mediaKey(_ url: String) -> String {
        guard let u = URL(string: url) else { return url }
        let p = u.path
        return p.isEmpty ? url : p
    }

    override init() {
        self.player = VLCMediaPlayer()
        super.init()
        diag("=== PlayerEngine init ===", force: true)
        // 官方落盘 API：per-media 的 :file-logging 在 MobileVLCKit 中无效，
        // 需用 VLCLibrary 单例的 setDebugLoggingToFile: 才能拿到 vout/aout/decoder 真实报错。
        self.vlcLogEnabled = false
        if let vp = vlcLogURL?.path {
            for sel in ["sharedLibrary", "shared", "sharedInstance"] {
                guard let cls = NSClassFromString("VLCLibrary") as? NSObject.Type,
                      cls.responds(to: Selector(sel)),
                      let unmanaged = cls.perform(Selector(sel)),
                      let lib = unmanaged.takeUnretainedValue() as? NSObject else { continue }
                _ = lib.perform(Selector("setDebugLoggingToFile:"), with: vp as NSString)
                self.vlcLogEnabled = true
                diag("VLC debug log file=\(vp) via \(sel) set=yes", force: true)
                break
            }
            if !self.vlcLogEnabled {
                diag("VLC debug log: VLCLibrary reflection failed", force: true)
            }
        }
        observePlayer(player)
        // 旧 tick 必须先停：这里原先从不 invalidate，切片源/重建实例会累积多个定时器。
        // 挂到 .common 之后它们不再因滑动而停摆，会同时重复回调 onStateChange（进度双写、上报抖动）
        tickTimer?.invalidate()
        tickTimer = nil
        let tick = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self, self.corePlaying else { return }
            // 拖动 seek 生效前：播放器仍会短时间返回旧位置，跳过回调避免进度条被拉回。
            // 必须用引擎无关的 self.position：AV 模式下 self.player 是已退役的 VLC 实例，
            // player.time 恒 0 → abs(0-tgt)>1.5 永远不满足，每次 seek 后进度条都会冻 1.8s。
            if let tgt = self.seekTargetPos {
                let cur = self.position
                let elapsed = Date().timeIntervalSince(self.seekStartedAt)
                if abs(cur - tgt) <= 1.5 || elapsed > 1.8 {
                    self.seekTargetPos = nil
                } else {
                    return
                }
            }
            self.hasStarted = true
            let pos = self.position
            let dur = self.duration
            self.onStateChange?(true, pos, dur)
            self.syncMediaCenter(playing: true)
        }
        // 必须挂到 .common：scheduledTimer 只进 default 模式，手指按住屏幕/滑列表期间
        // 整个取时链会停摆，界面与上报同时冻结（松手才追上 → 跨端进度对不上）
        RunLoop.main.add(tick, forMode: .common)
        self.tickTimer = tick
    }

    private func observePlayer(_ p: VLCMediaPlayer) {
        if let t = stateObs { NotificationCenter.default.removeObserver(t) }
        stateObs = NotificationCenter.default.addObserver(
            forName: Notification.Name("VLCMediaPlayerStateChanged"), object: p, queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                self?.handleStateChange()
            } else {
                DispatchQueue.main.async { self?.handleStateChange() }
            }
        }
    }

    /// 同步系统媒体中心（锁屏/控制中心/灵动岛/系统空间「正在播放」）
    private func syncMediaCenter(playing: Bool) {
        let res = AppState.shared.result
        MediaCenter.shared.update(title: res?.title ?? "BiliSync",
                                  cover: res?.cover ?? "",
                                  pos: position, dur: duration,
                                  rate: currentRate, playing: playing)
    }

    /// 诊断日志：复用文件句柄 + 50ms 内完全相同的行去重（VLC 会在同一毫秒抖出几十条 buffering）
    private func diag(_ msg: String, force: Bool = false) {
        guard let url = logURL else { return }
        let now = Date()
        logLock.lock()
        defer { logLock.unlock() }
        if !force, msg == lastDiagLine, now.timeIntervalSince(lastDiagAt) < 0.05 { return }
        lastDiagLine = msg
        lastDiagAt = now
        let line = "\(now.timeIntervalSince1970) \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        if logHandle == nil {
            if FileManager.default.fileExists(atPath: url.path) {
                logHandle = try? FileHandle(forWritingTo: url)
            } else {
                try? line.write(to: url, atomically: true, encoding: .utf8)
                logHandle = try? FileHandle(forWritingTo: url)
                return
            }
        }
        if let h = logHandle {
            h.seekToEndOfFile()
            h.write(data)
        }
    }

    /** 轻量探测直链可达性（Range 取首字节），区分「网络拿不到」与「解码/渲染失败」 */
    private func probe(_ urlString: String, cookie: String, referrer: String, userAgent: String) {
        guard let u = URL(string: urlString) else { diag("probe BAD URL: \(urlString)", force: true); return }
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if !referrer.isEmpty { req.setValue(referrer, forHTTPHeaderField: "Referer") }
        if !userAgent.isEmpty { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        let task = URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            if let e = err {
                self.diag("probe FAIL url=\(urlString) err=\(e.localizedDescription)", force: true)
            } else if let http = resp as? HTTPURLResponse {
                self.diag("probe OK url=\(urlString.prefix(100)) status=\(http.statusCode) type=\(http.mimeType ?? "") bytes=\(data?.count ?? 0)", force: true)
            } else {
                self.diag("probe UNKNOWN url=\(urlString.prefix(100))", force: true)
            }
        }
        task.resume()
    }

    func attach(_ view: UIView) {
        // 绝不修改 view.frame：SwiftUI AutoLayout 负责尺寸
        guard view.bounds.width >= 1 && view.bounds.height >= 1 else { return }
        // mpv / AVPlayer 内核：渲染层挂到同一 surface 视图（自管尺寸，无 VLC 代次概念）
        if loadedEngine == .mpv {
            mpv.attach(view)
            return
        }
        if loadedEngine == .avplayer {
            av.attach(view)
            return
        }
        // 只接受当前代的 drawable 视图（旧代视图已随旧实例退役，迟到的 layoutSubviews 不能再绑定）
        guard view === VlcDrawableHolder.shared.surface else { return }
        if let cur = player.drawable as? UIView, cur === view {
            return
        }
        player.drawable = view
        diag("attach drawable=\(view.bounds) layer=\(String(describing: view.layer))", force: true)
    }

    func detach() {
        diag("detach (pause, keep instance)", force: true)
        // 退出播放器只暂停、保留当前实例与 drawable；再次进房同片源直接 resume 复用。
        watchdog?.cancel(); watchdog = nil
        stopMonitor()
        rebuildCount = 0
        loadingSince = nil
        ignoreStaleUntil = Date.distantPast
        playGeneration += 1
        suspended = true
        seekTargetPos = nil
        pendingSeek = nil
        switch loadedEngine {
        case .mpv: mpv.pause()
        case .avplayer: av.pause()
        case .vlc:
            if player.state == .playing || player.state == .opening || player.state == .buffering {
                player.pause()
            }
        }
        AppState.shared.paused = true
        MediaCenter.shared.clear()
        hasStarted = false
        lastPlayAt = Date.distantPast
    }

    /** 播放：主 URL（或 DASH 视频轨）+ 可选音频副轨 + 请求头 */
    func play(url: String, audioUrl: String? = nil, startSec: Double = 0,
              paused: Bool = false, speed: Float = 1.0,
              cookie: String = "", referrer: String = "", userAgent: String = "",
              softOnly: Bool = false, isQuark: Bool = false) {
        let now = Date()
        let mkey = mediaKey(url)
        let spec = PlaySpec(url: url, audioUrl: audioUrl, startSec: startSec, paused: paused,
                            speed: speed, cookie: cookie, referrer: referrer, userAgent: userAgent,
                            softOnly: softOnly, isQuark: isQuark)
        // 同一片源 3s 内且已在起播/播放中：忽略重复调用，避免打断起播
        if mkey == lastPlayMediaKey, now.timeIntervalSince(lastPlayAt) < 3.0, isActive {
            diag("skip dup play (same media within 3s, state=\(player.state.rawValue))")
            return
        }
        lastPlayURL = url
        lastPlayMediaKey = mkey
        lastPlayAt = now
        lastSpec = spec
        // 新的播放/换源请求：重置加载超时预算并确保周期看门狗在跑
        rebuildCount = 0
        loadingSince = nil
        lastAdvanceAt = now
        lastAdvancePos = -1
        startMonitor()

        // mpv / AVPlayer 路径无实例复用（重建开销低，避开 VLC 实例复用的坑）；VLC→VLC 才走复播/重建。
        // 偏好为 mpv/AVPlayer，或当前片源已是 mpv/AVPlayer（含用户刚把偏好切回 VLC）→ 整载对应引擎。
        if engineKind != .vlc || loadedEngine != .vlc {
            let use = engineKind
            loadedMediaKey = mkey
            loadedEngine = use
            // lastGoodPos 属于上一部片源（或本次起点），必须随换源清零（同 VLC 路径的防跨片源泄漏）
            lastGoodPos = startSec > 0.5 ? startSec : 0
            suspended = false
            intendedPaused = paused
            hasStarted = false
            avEndedFlag = false
            avFailedFlag = false
            switch use {
            case .mpv: mpvStart(spec: spec)
            case .avplayer: avStart(spec: spec)
            case .vlc: startFresh(spec: spec, retry: 0)
            }
            return
        }

        // 同片源复播（退出播放器后再进同一房间 / 重连后再次 apply）：
        // 复用当前实例，只做 seek+恢复播放；绝不替换 media、不重建。
        let reusableState = suspended || player.state == .paused || player.state == .playing
            || player.state == .opening || player.state == .buffering
        if !loadedMediaKey.isEmpty, mkey == loadedMediaKey, player.media != nil, reusableState {
            if !suspended, player.isPlaying {
                diag("already playing same media, ignore play (paused=\(paused))")
                if paused { player.pause() }
                return
            }
            suspended = false
            intendedPaused = paused
            pendingSeek = startSec > 0.5 ? startSec : nil
            let st = player.state
            diag("resume same media (no stop) start=\(startSec) paused=\(paused) state=\(st.rawValue)", force: true)
            if player.drawable == nil {
                attach(VlcDrawableHolder.shared.surface)
            }
            currentRate = speed
            player.rate = currentRate
            let gen = playGeneration + 1
            playGeneration = gen
            if player.state != .playing && player.state != .opening && player.state != .buffering {
                player.play()
            }
            if pendingSeek != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self = self, self.playGeneration == gen else { return }
                    if self.player.state == .playing { self.applyPendingSeekIfNeeded() }
                }
            }
            if paused {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    guard let self = self, self.playGeneration == gen, self.intendedPaused else { return }
                    if self.player.state == .playing { self.player.pause() }
                }
            } else {
                armWatchdog(gen: gen, retry: 0)
            }
            return
        }

        // 换片源 / 首次播放：重建全新 VLCMediaPlayer + 全新 drawable（iDroid 上唯一稳定起播方式）
        loadedMediaKey = mkey
        // lastGoodPos 属于上一部片源，必须随换源清零——否则新片源加载超时重建时，
        // 兜底会把新片跳到旧片的位置（日志实锤：新片从旧片的 362.74s 开始播）
        lastGoodPos = startSec > 0.5 ? startSec : 0
        suspended = false
        intendedPaused = paused
        hasStarted = false
        startFresh(spec: spec, retry: 0)
    }

    /// 全新实例起播：旧实例退役（后台 stop + 延迟释放，不在主线程析构），新实例配新 drawable
    private func startFresh(spec: PlaySpec, retry: Int) {
        watchdog?.cancel(); watchdog = nil
        // 退役 mpv / AV 实例：切回 VLC / VLC 重建时移除旧渲染层并停止旧内核，防双层同播
        mpv.teardown()
        av.teardown()
        playGeneration += 1
        let gen = playGeneration
        // 新实例起播：重置加载计时；换源后 1.5s 内忽略瞬时 stopped/ended/error
        ignoreStaleUntil = Date().addingTimeInterval(1.5)
        loadingSince = nil
        lastAdvanceAt = Date()
        lastAdvancePos = -1
        startMonitor()
        // 先摘掉旧实例的观察者，防止旧实例迟到事件干扰
        if let t = stateObs { NotificationCenter.default.removeObserver(t); stateObs = nil }
        let old = player
        if let cur = old.drawable as? UIView, cur === VlcDrawableHolder.shared.surface {
            old.drawable = nil
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) {
            old.stop()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5) { _ = old }

        let surface = VlcDrawableHolder.shared.renew()
        // 注意：iDroid 上必须复用共享 VLCLibrary 单例（VLCMediaPlayer() 无参初始化）。
        // owner18 曾改用 VLCMediaPlayer(options:) 分配独立 libVLC 实例以传 freetype-* 选项，
        // 结果每次进房收到直链起播即崩溃（apply 后、play url= 前闪退）。已回退。
        let np = VLCMediaPlayer()
        player = np
        observePlayer(np)
        np.drawable = surface

        diag("play url=\(spec.url.prefix(160)) audio=\(spec.audioUrl?.prefix(80) ?? "nil") start=\(spec.startSec) softOnly=\(spec.softOnly) isQuark=\(spec.isQuark) fresh#\(gen) retry=\(retry)", force: true)
        var opts: [String] = []
        opts.append(spec.softOnly ? "avcodec-hw=none" : "avcodec-hw=videotoolbox")
        // 夸克会员直链是 HLS(m3u8/fMP4 分片)，VLC 默认 1500ms 缓存填不满分片会一直卡缓冲；
        // 放大到 5000ms 并允许 HTTP 断流重连，缓解夸克直链一直缓冲。B 站短连接仍用 1500ms 保即拖即放。
        opts.append("network-caching=\(spec.isQuark ? 5000 : 1500)")
        opts.append("no-video-title-show")
        opts.append("avcodec-threads=2")
        // VLC 3.0 文本内嵌字幕默认 subsdec-encoding="" → 回退 CP1252（不支持中文），
        // GBK/GB18030 内封字幕会解成乱码/□□□。设 GB18030 并保留 subsdec-autodetect-utf8=1。
        opts.append("subsdec-encoding=GB18030")
        opts.append("subsdec-autodetect-utf8=1")
        // iDroid 实测：media option 里的 freetype-font 指向 App 自带并注册进 CoreText 的
        // 单 face 中文字体 HYQiHei-55S，能让繁体/简体内嵌字幕正常显示（owner17 验证）。
        // owner19 回退共享实例时误删了这两行，导致又落回 PingFangUI.ttc - 180 全是 □□□。
        // 注意：只加 media option，绝不用 VLCMediaPlayer(options:)（会分配独立 libVLC 致 iDroid 闪退）。
        opts.append("freetype-font=HYQiHei-55S")
        opts.append("freetype-monofont=HYQiHei-55S")
        if spec.isQuark {
            // http-reconnect=0 会让 HLS 分片一次失败就永久卡缓冲，改为允许重连；
            // 绝不能用 http-continuous=1：它让 VLC HTTP access 走 live 模式（读到 EOF 自动重连重读），
            // 对本地中继返回的有限 m3u8 会每 0.25s 重拉一次播放列表、解析器永远等不到结尾 → 卡 buffering。
            opts.append("http-reconnect=1")
            opts.append("adaptive-logic=predictive")
            // 带房间进度起播时，把起点同时交给 VLC 的 input 选项（秒）：
            // 中继 HLS 在刚建好分片表时 player.time= 有概率被静默忽略 → 卡在开头；
            // start-time 让 VLC 打开流时就直接定位到目标分片，比事后 seek 可靠。
            if spec.startSec > 0.5 {
                opts.append("start-time=\(Int(spec.startSec))")
            }
        }
        let effReferrer = spec.referrer.isEmpty ? (spec.isQuark ? "" : Net.biliReferer) : spec.referrer
        let effUA = spec.userAgent.isEmpty ? (spec.isQuark ? "" : Net.biliUA) : spec.userAgent
        if !spec.cookie.isEmpty { opts.append("http-cookie=\(spec.cookie)") }
        if !effReferrer.isEmpty { opts.append("http-referrer=\(effReferrer)") }
        if !effUA.isEmpty { opts.append("http-user-agent=\(effUA)") }

        guard var u = URL(string: spec.url) else { diag("play BAD URL, abort", force: true); return }
        if spec.isQuark {
            // 夸克 m3u8 / 分片都强制校验 Cookie，而 VLC 3.0（MobileVLCKit 3.6）没有注入 Cookie 的入口
            // （http-cookie 字符串选项已移除，只有 http-referrer/http-user-agent 生效）→ 412 黑屏。
            // 改走本机回环中继（LocalMediaProxy）：由中继带 Cookie 拉上游并重写 m3u8 内的全部分片地址。
            if let proxied = LocalMediaProxy.shared.proxied(spec.url, cookie: spec.cookie,
                                                            referrer: effReferrer, userAgent: effUA),
               let pu = URL(string: proxied) {
                u = pu
                diag("play quark via local proxy \(proxied.prefix(96)) upstream=\(spec.url.prefix(110))", force: true)
            } else {
                diag("local proxy unavailable, fallback direct VLC (quark will 412)", force: true)
            }
        }
        let media = VLCMedia(url: u)
        for o in opts { media.addOption(":\(o)") }
        if let audio = spec.audioUrl, !audio.isEmpty, let au = URL(string: audio) {
            media.addOption(":input-slave=\(au.absoluteString)")
        }
        pendingSeek = spec.startSec > 0.05 ? spec.startSec : nil
        seekTargetPos = nil
        // 暂停起播（新成员预览暂停）：spec.paused 时保持暂停态加载，等第一个 playing 事件立即暂停。
        // 预览暂停期间映射状态以保证「新用户进房即暂停」，不会出现没来得及暂停就出声/走秒。
        np.media = media
        currentRate = spec.speed
        np.rate = currentRate
        np.play()
        diag("play invoked (fresh#\(gen) retry=\(retry)) opts=\(opts.joined(separator: " | "))", force: true)
        probe(spec.url, cookie: spec.cookie, referrer: effReferrer, userAgent: effUA)
        if spec.startSec > 0.05 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, self.playGeneration == gen else { return }
                if self.player.state == .playing { self.applyPendingSeekIfNeeded() }
            }
        }
        if spec.startSec > 0.5 { armStartSeekRetry(spec.startSec, gen: gen) }
        if spec.paused {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self = self, self.playGeneration == gen, self.intendedPaused else { return }
                if self.player.state == .playing || self.player.state == .buffering {
                    self.player.pause()
                }
            }
        } else {
            armWatchdog(gen: gen, retry: retry)
        }
    }

    /// 起播看门狗：3.5s 内未进入 opening/buffering/playing 判定卡死 → 重建全新实例重试（最多 2 次）
    private func armWatchdog(gen: Int, retry: Int) {
        watchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, self.playGeneration == gen, !self.suspended else { return }
            guard let spec = self.lastSpec else { return }
            let st = self.player.state
            if st == .playing || st == .opening || st == .buffering { return }
            if self.intendedPaused && st == .paused { return }
            self.diag("watchdog stalled state=\(st.rawValue) fresh#\(gen) retry=\(retry) -> rebuild", force: true)
            if retry < 2 {
                var next = spec
                // 优先沿用待定 seek 目标；没有时若当前已有播放进度（复播卡死场景）则从当前位置续播，
                // 播放器位置读不出（报错挂掉常为 0）时用最后稳定推进位置兜底，避免从 0 重建
                if let ps = self.pendingSeek {
                    next.startSec = ps
                } else if next.startSec <= 0.5 {
                    let cur = max(self.position, self.lastGoodPos)
                    if cur > 0.5 { next.startSec = cur }
                }
                self.startFresh(spec: next, retry: retry + 1)
            } else {
                self.diag("watchdog give up after \(retry) retries, last try play()", force: true)
                self.player.play()
                self.player.rate = self.currentRate
            }
        }
        watchdog = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: w)
    }

    // MARK: - 换源 / 加载 / 卡顿周期看门狗（对齐安卓 PlayerActivity tick 的 load/stall 自愈）

    private func startMonitor() {
        guard monitorTimer == nil else { return }
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in self?.tickMonitor() }
        // 必须挂 .common：手指按住/滑动期间 default 模式定时器会停摆
        RunLoop.main.add(t, forMode: .common)
        monitorTimer = t
    }

    private func stopMonitor() {
        monitorTimer?.invalidate()
        monitorTimer = nil
    }

    /// 每 2s 巡查：加载超时 / 播放卡住 / 起播失败都在预算内重建续播；预算耗尽才提示用户
    private func tickMonitor() {
        guard !suspended, let spec = lastSpec else { stopMonitor(); return }
        let now = Date()
        // 预览暂停 / 用户主动暂停：有意等待，不计时也不重建
        if intendedPaused || spec.paused {
            loadingSince = nil
            lastAdvancePos = -1
            lastAdvanceAt = now
            return
        }
        let st = coreStateKind
        if st == .playing {
            loadingSince = nil
            let pos = position
            if lastAdvancePos < 0 || abs(pos - lastAdvancePos) > 0.3 {
                lastAdvancePos = pos
                if pos > 0.5 { lastGoodPos = pos }
                lastAdvanceAt = now
                // 稳定播放 20s 后清空重建计数，允许应对后续新的卡顿/错误
                if rebuildCount > 0, now.timeIntervalSince(lastRebuildAt) > 20 { rebuildCount = 0 }
            } else if now.timeIntervalSince(lastAdvanceAt) > (spec.isQuark ? 25.0 : 12.0) {
                diag("monitor stall \(Int(now.timeIntervalSince(lastAdvanceAt)))s pos=\(pos) -> rebuild", force: true)
                recoverRebuild(reason: "画面卡住", pos: pos)
            }
            return
        }
        lastAdvancePos = -1
        lastAdvanceAt = now
        // 换源/重建后 1.5s 内忽略瞬时 stopped/ended/error（旧实例观察者已摘除，这里兜底新实例毛刺）
        if now < ignoreStaleUntil { return }
        if st == .buffering {
            let since = loadingSince ?? now
            if loadingSince == nil { loadingSince = since }
            // 夸克单文件 MP4 要读完 moov 头才起播（可达 90MB+），给 120s；普通片源 22s
            if now.timeIntervalSince(since) > (spec.isQuark ? 120.0 : 22.0) {
                diag("monitor load timeout \(Int(now.timeIntervalSince(since)))s isQuark=\(spec.isQuark) -> rebuild", force: true)
                recoverRebuild(reason: "加载超时", pos: pendingSeek ?? 0)
            }
            return
        }
        loadingSince = nil
        // 正常播完（已起播且接近片尾）不重建
        if st == .ended, hasStarted {
            let dur = duration
            if dur <= 0 || position >= dur - 3.0 { return }
        }
        // 其余非播放态（error / stopped / idle / 非预期 paused）＝起播失败或中途被中断
        recoverRebuild(reason: st == .error ? "播放错误" : "加载失败", pos: pendingSeek ?? max(position, 0))
    }

    /// 重建全新实例续播（保留当前位置）；连续重建仍失败才回调提示，不再无限黑屏重试
    private func recoverRebuild(reason: String, pos: Double) {
        guard !suspended, let spec = lastSpec else { return }
        let maxRetry = spec.isQuark ? 4 : 3
        if rebuildCount >= maxRetry {
            // mpv 在本机（如 iPadOS 15.6）因 vo/解码兼容连续起播失败：自动降级 AVPlayer 兜底，
            // 避免用户卡在「mpv 报错 → 重建 → 崩溃 → 进不去房间」的循环（顶栏仍可手动切回 mpv）
            if loadedEngine == .mpv {
                diag("mpv 连续 \(rebuildCount) 次失败 → 自动降级 AVPlayer", force: true)
                stopMonitor()
                rebuildCount = 0
                PlayerEngine.setEngineKind(.avplayer)
                var next = spec
                next.paused = false
                next.startSec = pos > 0.5 ? pos : (lastGoodPos > 0.5 ? lastGoodPos : 0)
                lastPlayAt = Date.distantPast
                play(url: next.url, audioUrl: next.audioUrl, startSec: next.startSec,
                     paused: false, speed: next.speed, cookie: next.cookie,
                     referrer: next.referrer, userAgent: next.userAgent,
                     softOnly: next.softOnly, isQuark: next.isQuark)
                onLoadTimeout?("mpv 暂不可用，已自动切到 AV 内核（顶栏可切回）")
                return
            }
            diag("monitor give up after \(rebuildCount) rebuilds (\(reason))", force: true)
            stopMonitor()
            onLoadTimeout?(spec.isQuark ? "夸克片源加载超时，请重试" : "视频加载超时，请重试")
            return
        }
        rebuildCount += 1
        lastRebuildAt = Date()
        var next = spec
        next.paused = false
        // 位置兜底顺序：显式目标 > 播放器当前位置 > 最后稳定推进位置。
        // VLC 报错/结束后 position 常读出 0，若不用 lastGoodPos 兜底就会从 0 重建＝播放中归零
        if pos > 0.5 {
            next.startSec = pos
        } else if let ps = pendingSeek, ps > 0.5 {
            next.startSec = ps
        } else {
            next.startSec = lastGoodPos > 0.5 ? lastGoodPos : 0
        }
        diag("monitor recover(\(reason)) rebuild#\(rebuildCount) pos=\(next.startSec) lastGood=\(lastGoodPos)", force: true)
        rebuildWithEngine(spec: next, retry: rebuildCount)
    }

    /// 起播位置补跳：夸克（本机中继 HLS）在起播头几秒最容易出现「seek 被吞」——
    /// 分片表/时长还没建好就 set time，VLC 不报错也不生效，房间进度就永远停在开头。
    /// 这里在 1.8 / 3.4 / 5.5 秒各复查一次：位置没到位就再 seek 一遍。
    /// 期间若本机或房间另发了别的 seek（seekTargetPos 指向别处）则放弃，不抢用户操作。
    private func armStartSeekRetry(_ target: Double, gen: Int) {
        for delay in [1.8, 3.4, 5.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, self.playGeneration == gen, !self.suspended else { return }
                if let t = self.seekTargetPos, abs(t - target) > 1.0 { return }
                guard self.corePlaying else { return }
                if abs(self.position - target) > 2.0 {
                    self.diag("起播位置未生效 cur=\(self.position) target=\(target) → 补跳", force: true)
                    self.seek(target)
                }
            }
        }
    }

    private func applyPendingSeekIfNeeded() {
        guard let target = pendingSeek else { return }
        pendingSeek = nil
        let cur = position
        guard abs(cur - target) > 1.0 else { return }
        diag("apply pending seek \(target) (cur=\(cur))", force: true)
        seek(target)
    }

    /// 兜底：seek 标记最多保留 2s（暂停/卡死时 tick 不跑也要释放，避免永久屏蔽房间纠偏）
    private func armSeekTimeout() {
        let started = seekStartedAt
        let gen = playGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self = self, self.playGeneration == gen else { return }
            if self.seekStartedAt == started { self.seekTargetPos = nil }
        }
    }

    /// 与早期「随拖随放」版本一致：任何状态下都第一时间直接设 player.time，
    /// 不暂停、不 defer、不重建、不轮询状态机。VLC 播放中一 seek 就进 buffering，
    /// 若在 buffering/opening 时把拖动推迟(seek deferred)，连续拖动会全被吞掉=「拖了没反应」；
    /// 直接设 time 则 VLC 带着新起点缓冲播放，真机与 iDroid 均即时生效。
    /// seekTargetPos/isSeeking 仅作为同步层与 UI 的防回弹保护窗口标记，不干预播放器本身。
    func seek(_ sec: Double) {
        guard sec >= 0 else { return }
        pendingSeek = nil
        seekTargetPos = sec
        seekStartedAt = Date()
        armSeekTimeout()
        switch loadedEngine {
        case .mpv: mpv.seek(to: sec)
        case .avplayer: av.seek(to: sec)
        case .vlc: player.time = VLCTime(int: Int32(sec * 1000))
        }
        diag("seek \(sec) (state=\(coreStateKind))", force: true)
    }

    /// 房间进度对齐专用：播放器还没真正跑起来（opening/buffering/媒体未加载）时，
    /// 直接 \`player.time = \`` 会被 VLC 静默丢掉 —— 成员进房「没跟随房主进度、直接从头播」就是这个原因。
    /// 这里改为挂起目标位置：由第一个 playing 事件的 applyPendingSeekIfNeeded 与
    /// armStartSeekRetry 的复查窗口负责落实（与夸克起播补跳共用同一套机制）。
    func seekWhenReady(_ sec: Double) {
        guard sec >= 0 else { return }
        if corePlaying || hasStarted {
            seek(sec)
            return
        }
        pendingSeek = sec
        seekTargetPos = sec
        seekStartedAt = Date()
        armSeekTimeout()
        diag("seekWhenReady 挂起 target=\(sec) state=\(coreStateKind) hasStarted=\(hasStarted)")
    }

    func setPaused(_ paused: Bool) {
        if suspended {
            diag("ignore setPaused(\(paused)) while suspended")
            return
        }
        // 缓冲期也要记住暂停意图：安卓点暂停时 iOS 可能还没起播（hasStarted=false），
        // 若直接 return， intent 不记录，等缓冲结束进入 playing 又会继续播（暂停丢失）。
        // 这里仅记录 intendedPaused 后返回， playing 时 handleStateChange 会据此暂停。
        intendedPaused = paused
        if paused && !hasStarted && !corePlaying {
            diag("remember pause while buffering (hasStarted=false)")
            return
        }
        if paused {
            switch loadedEngine {
            case .mpv: mpv.pause()
            case .avplayer: av.pause()
            case .vlc:
                if player.state != .paused { player.pause() }
            }
        } else {
            lastSpec?.paused = false
            if !corePlaying {
                // 恢复播放：重置加载/卡顿计时（暂停期间不计时），确保周期看门狗在跑
                loadingSince = nil
                lastAdvanceAt = Date()
                lastAdvancePos = -1
                startMonitor()
                switch loadedEngine {
                case .mpv:
                    mpv.play()
                    mpv.setRate(currentRate)
                case .avplayer:
                    av.play()
                    av.setRate(currentRate)
                case .vlc:
                    player.play()
                    // 暂停期间收到的倍速同步（currentRate 已记录但未写入）在此生效
                    if player.rate != currentRate { player.rate = currentRate }
                }
                // 从 paused 恢复若 2.5s 无反应（iDroid 上同类实例复用可能「罢工」）则重建全新实例续播。
                // 仅 VLC 引擎：AV 模式下 VLC 实例恒 stopped(0) 会误判卡死 → 每 2.5s 重建死循环
                if loadedEngine == .vlc, let spec = lastSpec {
                    let gen = playGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                        guard let self = self, self.playGeneration == gen, !self.suspended, !self.intendedPaused else { return }
                        let st = self.player.state
                        if st == .paused || st == .stopped || st == .ended || st == .error {
                            self.diag("resume watchdog stalled state=\(st.rawValue) -> rebuild", force: true)
                            var next = spec
                            next.paused = false
                            next.startSec = max(self.position, 0)
                            self.rebuildWithEngine(spec: next, retry: 1)
                        }
                    }
                }
            }
        }
    }

    /// 倍速设置：VLC 对暂停中的 player 设置 rate>0 会直接开始播放——
    /// 暂停态（房主已暂停）收到成员倍速同步时只记录，恢复播放时再应用。
    func setSpeed(_ speed: Float) {
        currentRate = speed
        switch loadedEngine {
        case .mpv: mpv.setRate(speed)
        case .avplayer: av.setRate(speed)
        case .vlc:
            if !intendedPaused { player.rate = speed }
        }
    }

    // MARK: - 内嵌字幕轨（VLC 原生渲染，选中时 SubtitleStore 隐藏本地叠加层）

    private func readObjc(_ name: String) -> Any? {
        let sel = NSSelectorFromString(name)
        guard player.responds(to: sel), let u = player.perform(sel) else { return nil }
        return u.takeUnretainedValue()
    }

    /// 切换内嵌字幕轨；nil 关闭所有内嵌字幕（避免与本地叠加字幕重复）
    func setEmbeddedSubtitle(_ index: Int?) {
        if loadedEngine == .mpv {
            mpv.setEmbeddedSubtitle(index)
            diag("set embedded subtitle (mpv) sid=\(index.map(String.init) ?? "no")", force: true)
            return
        }
        let setter = NSSelectorFromString("setCurrentVideoSubTitleIndex:")
        guard player.responds(to: setter) else { return }
        let target = index ?? -1
        player.setValue(NSNumber(value: target), forKey: "currentVideoSubTitleIndex")
        diag("set embedded subtitle index=\(target)", force: true)
    }

    private func reportEmbeddedSubtitles() -> Bool {
        if loadedEngine == .mpv {
            let tracks = mpv.embeddedSubtitleTracks()
            let list = tracks.map { EmbeddedSubtitle(id: $0.id, name: $0.name) }
            SubtitleStore.shared.updateEmbedded(list)
            let lan = SubtitleStore.shared.selectedLan
            if lan.hasPrefix("emb:"), let idx = Int(lan.dropFirst(4)), list.contains(where: { $0.id == idx }) {
                setEmbeddedSubtitle(idx)
            } else {
                setEmbeddedSubtitle(nil)
            }
            diag("embedded subtitle tracks (mpv)=\(list.map { "\($0.id):\($0.name)" }.joined(separator: ","))", force: true)
            return !list.isEmpty
        }
        var names: [String] = []
        var indexes: [Int] = []
        if let arr = readObjc("videoSubTitlesNames") as? NSArray {
            names = arr.compactMap { $0 as? String }
        }
        if let arr = readObjc("videoSubTitlesIndexes") as? NSArray {
            indexes = arr.compactMap { ($0 as? NSNumber)?.intValue }
        }
        var list: [EmbeddedSubtitle] = []
        for (i, n) in names.enumerated() {
            let idx = i < indexes.count ? indexes[i] : i
            if idx < 0 { continue }
            let trimmed = n.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "disable" || trimmed == "关闭" { continue }
            list.append(EmbeddedSubtitle(id: idx, name: trimmed))
        }
        SubtitleStore.shared.updateEmbedded(list)
        // 只按 SubtitleStore 的当前选择同步 VLC 内嵌轨；外挂/B站本地叠加时必须保持 -1，
        // 避免内嵌轨与本地叠加字幕同时渲染造成闪烁/重影。
        let lan = SubtitleStore.shared.selectedLan
        if lan.hasPrefix("emb:"), let idx = Int(lan.dropFirst(4)), list.contains(where: { $0.id == idx }) {
            setEmbeddedSubtitle(idx)
        } else {
            setEmbeddedSubtitle(nil)
        }
        diag("embedded subtitle tracks=\(list.map { "\($0.id):\($0.name)" }.joined(separator: ","))", force: true)
        return !list.isEmpty
    }

    var position: Double {
        switch loadedEngine {
        case .mpv: return mpv.position
        case .avplayer: return av.position
        case .vlc: return Double(player.time.intValue) / 1000.0
        }
    }
    var duration: Double {
        switch loadedEngine {
        case .mpv: return mpv.duration
        case .avplayer: return av.duration
        case .vlc: return Double(player.media?.length.intValue ?? 0) / 1000.0
        }
    }

    // MARK: - mpv 内核（默认，三端统一）

    /// mpv 起播：libmpv 原生带 http-header-fields 直连，不走 LocalMediaProxy 中继，
    /// 从根上消除夸克 TS 直链经中继转发导致的归零；参数对齐 PC MpvPlayer.cs。
    private func mpvStart(spec: PlaySpec, retry: Int = 0) {
        playGeneration += 1
        ignoreStaleUntil = Date().addingTimeInterval(1.5)
        loadingSince = nil
        lastAdvanceAt = Date()
        lastAdvancePos = -1
        startMonitor()
        diag("mpv play url=\(spec.url.prefix(140)) start=\(spec.startSec) paused=\(spec.paused) rate=\(spec.speed) softOnly=\(spec.softOnly) isQuark=\(spec.isQuark) retry=\(retry)", force: true)
        // 退役 VLC / AV 实例：绝不能与 mpv 同时活着（防双层同播）
        watchdog?.cancel(); watchdog = nil
        if let t = stateObs { NotificationCenter.default.removeObserver(t); stateObs = nil }
        let oldVlc = player
        if let cur = oldVlc.drawable as? UIView, cur === VlcDrawableHolder.shared.surface {
            oldVlc.drawable = nil
        }
        av.teardown()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { oldVlc.stop() }
        guard let u = URL(string: spec.url) else { diag("mpv play BAD URL, abort", force: true); return }
        let effReferrer = spec.referrer.isEmpty ? (spec.isQuark ? "" : Net.biliReferer) : spec.referrer
        let effUA = spec.userAgent.isEmpty
            ? (spec.isQuark ? "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.20.0 Chrome/112.0.0.0 Safari/537.36" : Net.biliUA)
            : spec.userAgent
        var headers: [String: String] = [:]
        if !spec.cookie.isEmpty { headers["Cookie"] = spec.cookie }
        if !effReferrer.isEmpty { headers["Referer"] = effReferrer }
        if !effUA.isEmpty { headers["User-Agent"] = effUA }
        mpv.onEvent = { [weak self] ev, pos, dur in
            self?.handleMpvEvent(ev, pos: pos, dur: dur)
        }
        mpvEndedReported = false
        mpv.load(url: u, headers: headers, audioUrl: spec.audioUrl,
                 startSec: spec.startSec, paused: spec.paused, rate: spec.speed,
                 softOnly: spec.softOnly, isQuark: spec.isQuark,
                 into: VlcDrawableHolder.shared.surface)
        if !spec.paused {
            armMpvWatchdog(gen: playGeneration, retry: retry, spec: spec)
        }
    }

    /// mpv 起播看门狗：9s 内既没 playing 也没 buffering → 带最后稳定位置重试一次
    private func armMpvWatchdog(gen: Int, retry: Int, spec: PlaySpec) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) { [weak self] in
            guard let self = self, self.playGeneration == gen, !self.suspended,
                  self.loadedEngine == .mpv, let s = self.lastSpec else { return }
            if self.intendedPaused { return }
            if self.mpv.playingNow || self.mpv.isBufferingNow { return }
            if retry < 1 {
                let from = max(self.lastGoodPos, s.startSec)
                self.diag("mpv watchdog stalled -> retry load from \(from)", force: true)
                var next = s
                next.startSec = from
                next.paused = false
                self.mpvStart(spec: next, retry: retry + 1)
            } else {
                self.diag("mpv watchdog give up after retry", force: true)
                self.onLoadTimeout?(s.isQuark ? "夸克片源加载超时，请重试" : "视频加载超时，请重试")
            }
        }
    }

    /// mpv 状态事件：与 AV/VLC 路径对齐副作用（hasStarted / 位置推进 / MediaCenter / 暂停意图）
    private func handleMpvEvent(_ ev: MpvCore.Ev, pos: Double, dur: Double) {
        guard !suspended else { return }
        switch ev {
        case .playing:
            hasStarted = true
            if pos > 0.5 { lastGoodPos = pos }
            scheduleEmbeddedSubtitleProbe()
            if intendedPaused {
                mpv.pause()
            } else {
                applyPendingSeekIfNeeded()
                onStateChange?(true, pos, dur)
                syncMediaCenter(playing: true)
            }
        case .paused:
            onStateChange?(false, pos, dur)
            syncMediaCenter(playing: false)
        case .buffering:
            if pos > 0.5 { lastGoodPos = max(lastGoodPos, pos) }
        case .ended:
            onStateChange?(false, dur, dur)
            syncMediaCenter(playing: false)
            if !mpvEndedReported, Date() >= ignoreStaleUntil {
                mpvEndedReported = true
                onEnd?()
            }
        case .error:
            diag("mpv error event pos=\(pos) err=\(mpv.lastError)", force: true)
        }
    }
    private var mpvEndedReported = false

    /// 首次进入 playing 后枚举内嵌字幕轨（VLC / mpv 共用）：多次固定延迟重试，拿到轨即停，最多 8 秒。
    private func scheduleEmbeddedSubtitleProbe() {
        if embeddedReportedGen != playGeneration {
            let gen = playGeneration
            setEmbeddedSubtitle(nil)
            var done = false
            for delay in [0.4, 1.0, 1.8, 2.8, 4.0, 6.0, 8.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self = self, !done, self.playGeneration == gen, !self.suspended else { return }
                    let got = self.reportEmbeddedSubtitles()
                    if got || delay >= 8.0 {
                        done = true
                        self.embeddedReportedGen = gen
                    }
                }
            }
        }
    }

    // MARK: - AVPlayer 内核（第二引擎，兜底）

    /// AVPlayer 起播：带头直链一律过本地中继（AVPlayer 不能带 Cookie/Referer/UA），
    /// B 站 DASH 双流已由同步层 apply 换成 mp4 合流直链。
    private func avStart(spec: PlaySpec, retry: Int = 0) {
        playGeneration += 1
        ignoreStaleUntil = Date().addingTimeInterval(1.5)
        loadingSince = nil
        lastAdvanceAt = Date()
        lastAdvancePos = -1
        startMonitor()
        diag("av play url=\(spec.url.prefix(140)) start=\(spec.startSec) paused=\(spec.paused) rate=\(spec.speed) retry=\(retry)", force: true)
        // 退役 VLC / mpv 实例：AV 与其他内核绝不能同时活着——否则旧层仍挂在 surface 上继续播
        // （用户实测：切夸克后出现两个视频层，一层 AV 播夸克、一层 VLC 还在播之前的 B 站视频）
        watchdog?.cancel(); watchdog = nil
        if let t = stateObs { NotificationCenter.default.removeObserver(t); stateObs = nil }
        mpv.teardown()
        let oldVlc = player
        if let cur = oldVlc.drawable as? UIView, cur === VlcDrawableHolder.shared.surface {
            oldVlc.drawable = nil
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) { oldVlc.stop() }
        let effReferrer = spec.referrer.isEmpty ? (spec.isQuark ? "" : Net.biliReferer) : spec.referrer
        let effUA = spec.userAgent.isEmpty ? (spec.isQuark ? "" : Net.biliUA) : spec.userAgent
        guard var u = URL(string: spec.url) else { diag("av play BAD URL, abort", force: true); return }
        let needsHeaders = !spec.cookie.isEmpty || !effReferrer.isEmpty || !effUA.isEmpty || spec.isQuark
        if needsHeaders,
           let proxied = LocalMediaProxy.shared.proxied(spec.url, cookie: spec.cookie,
                                                        referrer: effReferrer, userAgent: effUA),
           let pu = URL(string: proxied) {
            u = pu
            diag("av play via local proxy \(proxied.prefix(96)) upstream=\(spec.url.prefix(110))", force: true)
        } else if needsHeaders {
            diag("av play local proxy unavailable, fallback direct (will 403 if headers required)", force: true)
        }
        av.onEvent = { [weak self] ev, pos, dur in
            self?.handleAVEvent(ev, pos: pos, dur: dur)
        }
        av.load(url: u, startSec: spec.startSec, paused: spec.paused, rate: spec.speed,
                into: VlcDrawableHolder.shared.surface)
        if !spec.paused {
            armAVWatchdog(gen: playGeneration, retry: retry, spec: spec)
        }
    }

    /// AV 起播看门狗：9s 内既没 playing 也没 buffering → 带最后稳定位置重试一次，再失败回调提示
    private func armAVWatchdog(gen: Int, retry: Int, spec: PlaySpec) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) { [weak self] in
            guard let self = self, self.playGeneration == gen, !self.suspended,
                  self.loadedEngine == .avplayer, let s = self.lastSpec else { return }
            // 暂停（房主/用户暂停）不是卡死：AVPlayer 暂停时恰好既非 playing 也非 buffering，
            // 原判断把暂停当成「起播停滞」→ 用 paused=false 重载强行开播（进度甩开房间）→
            // 9s 后再误报「视频加载超时」。player_i 日志实锤：18:09:56 房主暂停 @2.5，
            // 18:10:00 av watchdog stalled -> retry load from 2.52（paused=false），18:10:09 give up。
            // 与 tickMonitor 的 intendedPaused 守卫对齐：暂停中直接跳过。
            if self.intendedPaused { return }
            if self.av.playingNow || self.av.isBufferingNow { return }
            if retry < 1 {
                let from = max(self.lastGoodPos, s.startSec)
                self.diag("av watchdog stalled -> retry load from \(from)", force: true)
                var next = s
                next.startSec = from
                next.paused = false
                self.avStart(spec: next, retry: retry + 1)
            } else {
                self.diag("av watchdog give up after retry", force: true)
                self.onLoadTimeout?(s.isQuark ? "夸克片源加载超时，请重试" : "视频加载超时，请重试")
            }
        }
    }

    /// AVPlayer 状态事件：对齐 VLC 路径的关键副作用（hasStarted / 位置推进 / MediaCenter / 暂停意图）
    private func handleAVEvent(_ ev: AVPlayerCore.Ev, pos: Double, dur: Double) {
        guard !suspended else { return }
        switch ev {
        case .playing:
            avEndedFlag = false
            avFailedFlag = false
            hasStarted = true
            if pos > 0.5 { lastGoodPos = pos }
            if intendedPaused {
                av.pause()
            } else {
                // AVPlayer 在 waiting 阶段会清掉 rate：每次进入 playing 重新断言当前倍速
                // （含两级纠偏的 1.06x/0.95x 微调与用户的倍速设置），否则缓冲后倍速悄悄失效
                av.setRate(currentRate)
                applyPendingSeekIfNeeded()
                onStateChange?(true, pos, dur)
                syncMediaCenter(playing: true)
            }
        case .paused:
            onStateChange?(false, pos, dur)
            syncMediaCenter(playing: false)
        case .buffering:
            if pos > 0.5 { lastGoodPos = max(lastGoodPos, pos) }
        case .ended:
            avEndedFlag = true
            onStateChange?(false, dur, dur)
            // 与 VLC 路径对齐：播完通知上层（自动连播下一集用）。AV 路径原先漏了这句，
            // 表现为 AV 内核下自动连播永远不触发。
            if Date() >= ignoreStaleUntil { onEnd?() }
        case .error:
            avFailedFlag = true
        }
        diag("av state=\(ev) pos=\(String(format: "%.1f", pos)) dur=\(String(format: "%.1f", dur))")
    }

    /// 切换内核并从当前位置续播（播放页顶栏入口）
    func switchEngine(to kind: EngineKind) {
        guard kind != engineKind else { return }
        PlayerEngine.setEngineKind(kind)
        let pos = position
        guard var spec = lastSpec, !loadedMediaKey.isEmpty else {
            diag("engine switch -> \(kind.rawValue)（无在播片源，下次起播生效）", force: true)
            return
        }
        spec.startSec = max(pos, 0)
        spec.paused = false
        // 绕过 3s 同片源 dup 保护，否则刚起播就切内核会被忽略
        lastPlayAt = Date.distantPast
        diag("engine switch -> \(kind.rawValue) at \(spec.startSec)", force: true)
        play(url: spec.url, audioUrl: spec.audioUrl, startSec: spec.startSec,
             paused: false, speed: spec.speed, cookie: spec.cookie,
             referrer: spec.referrer, userAgent: spec.userAgent, softOnly: spec.softOnly, isQuark: spec.isQuark)
    }

    /// 按当前实际加载的引擎重建续播（recoverRebuild / 复播看门狗共用）
    private func rebuildWithEngine(spec: PlaySpec, retry: Int) {
        switch loadedEngine {
        case .mpv: mpvStart(spec: spec, retry: retry)
        case .avplayer: avStart(spec: spec, retry: retry)
        case .vlc: startFresh(spec: spec, retry: retry)
        }
    }
    var isPlaying: Bool { corePlaying }

    private func handleStateChange() {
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
        if suspended { return }
        // error 状态不代表用户暂停/位置 0：不要把 0 报给 UI/房间（触发 seek/P 切换失败时尤其常见）
        if state == .error { return }
        if playing {
            hasStarted = true
            watchdog?.cancel(); watchdog = nil
            applyPendingSeekIfNeeded()
            // 首次进入 playing 后枚举内嵌字幕轨（与 mpv 共用的多次延迟探测）
            scheduleEmbeddedSubtitleProbe()
            // 远端暂停/缓冲期暂停意图都应生效，不能只依赖起播时的 lastSpec.paused
            if intendedPaused {
                player.pause()
                return
            }
        }
        // 关键：只在 playing/paused/stopped/ended/error 回调暂停态；buffering/opening 不代表用户暂停
        if state != .buffering && state != .opening {
            // 拖动 seek 生效前屏蔽旧位置回调（否则 UI 进度条被拉回，表现为拖动没反应）
            var staleAfterSeek = false
            if let tgt = seekTargetPos {
                let elapsed = Date().timeIntervalSince(seekStartedAt)
                if abs(position - tgt) > 1.5 && elapsed <= 1.8 {
                    staleAfterSeek = true
                }
            }
            if !staleAfterSeek {
                onStateChange?(playing, position, duration)
            }
        }
        if state == .playing || state == .paused || state == .stopped || state == .ended {
            syncMediaCenter(playing: playing)
        }
        // 换源瞬间（1.5s 内）不把新实例的瞬时 ended 当播放结束上报（对齐安卓 stop 后忽略旧文件 END_FILE）
        if state == .ended, Date() >= ignoreStaleUntil { onEnd?() }
    }
}
