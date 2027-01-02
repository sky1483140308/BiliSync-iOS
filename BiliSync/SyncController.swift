import Foundation
import UIKit

/**
 * 同步与播放协调器（对应 Android MainActivity + PlayerActivity 的同步状态机）
 * - 管理 Syncplay 连接、房间片源跟随、直链下发/接收、倍速与进度同步
 * - 夸克私有文件：房主本机有登录 Cookie 时自取链并以发布者身份重新 Set.file + 下发
 */
final class SyncController: ObservableObject, SyncplayClient.Callbacks {
    static let shared = SyncController()
    private init() {
        // 房主匹配到在线字幕后补发直链：成员直接用同一 file_id + 房主 Api-Key 下载，免配 key / 免各自匹配
        SubtitleStore.shared.onOnlineSubtitleActivated = { [weak self] item in
            guard let self = self, self.isOwner, let last = self.state.lastPublishedLink,
                  last.fileId == self.state.result?.roomFileId else { return }
            var dl = last
            dl.sentAt = Int64(Date().timeIntervalSince1970 * 1000)
            dl.onlineSubFileId = String(item.fileId)
            dl.onlineSubKey = LocalStore.shared.openSubtitlesApiKey
            dl.onlineSubLang = item.language
            dl.onlineSubName = item.release
            self.state.lastPublishedLink = dl
            self.sendDirectLink(dl)
        }
    }
    private var client: SyncplayClient?
    private let state = AppState.shared
    private var stateTimer: Timer?
    private var isPublisher = false
    /// 本机是否房主：roomOwner 等于本机昵称（房主创建房间时写入，成员由 OWNER 广播得知）
    var isOwner: Bool {
        !state.roomOwner.isEmpty && state.roomOwner == state.nickname
    }
    private var firstGlobalApplied = false
    private var lastLocalReportAt: Date = Date()
    // 自身聊天回显去重：Syncplay 会把 Chat 广播回发送者，SyncplayClient 已按 username 过滤；
    // 这里再按「本机刚发过的相同文案」兜底，彻底避免显示重复/灰色回文
    private var lastLocalChatText: String = ""
    private var lastLocalChatAt: Date = Date.distantPast
    private var appliedRemoteLinkFor: String = ""
    private var pendingRemoteOnlineSub: DirectLink? = nil
    private var followWork: DispatchWorkItem?
    private var lastWaitToastRoom: String = ""
    private var lastCorrectAt: Date = Date.distantPast
    // 自动连播下一集：房主自然播完后倒计时 4s 自动切下一 P / 下一集 / 夸克下一 P；
    // 期间任何本地操作、切集、换源、断开都取消（autoNextToken 作废）
    private var autoNextWork: DispatchWorkItem?
    private var autoNextToken = 0
    /// 纠偏倍速微调当前生效倍率（0 = 用户倍速，未在追赶）
    private var appliedChaseRate: Float = 0
    // ===== 缓冲/seek 稳定期 + 追赶熔断（参考 SyncWe：连续 3 次追赶不稳定暂停追赶 45 秒） =====
    private var stableUntil: Date = Date.distantPast
    private var chaseFailCount = 0
    private var chaseMutedUntil: Date = Date.distantPast
    private var lastCatchUpJumpAt: Date = Date.distantPast
    private var wasBuffering = false

    /// 对「房间占位暂停」回播态的节流时刻（F2）
    /// 新成员预览暂停中请求房主启播的节流时刻（SYNCREQPLAY|）
    private var lastReqOwnerPlayAt = Date.distantPast
    /// 房主响应成员启播请求的节流时刻
    private var lastOwnerAutoPlayAt = Date.distantPast
    // 对齐安卓 applyGlobalState：本地操作保护窗口 + 全局暂停态记忆，避免刚点播放就被房间 paused@0 拉停
    private var lastLocalActionAt: Date = Date.distantPast
    private var globalPaused: Bool = false  // 跟随片源默认 autoPlay 起播
    /// 暂停/恢复防抖窗口（替代旧的 localPauseAck 布尔门控）：
    /// 跟随暂停后 pauseDebounceUntil 内忽略在途的 playing 状态；刚恢复后 resumeDebounceUntil 内忽略在途的 paused 状态。
    /// 晚到/交错的 playstate 会让 iOS 反复「暂停↔启播」并把整个房间带着翻（播两秒停两秒）。
    private var pauseDebounceUntil: Date = .distantPast
    private var resumeDebounceUntil: Date = .distantPast
    /// followRemoteFile 进行中的同源跟随守卫：解析尚未返回时再来的并发跟随直接合并，不再二次发起 parse/apply
    private var followInFlightFileId: String = ""
    private var followInFlightAt: Date = .distantPast
    // 幂等保护：多路径（onConnection/onRemoteFile/onRemoteDirectLink）短时间内会对同一片源
    // 反复触发 followRemoteFile/apply，每次重新解析 CDN → play(start=0) 造成状态机风暴
    private var lastAppliedFileId: String = ""
    private var lastAppliedMediaKey: String = ""
    private var lastAppliedAt: Date = Date.distantPast
    private var lastFollowedFileId: String = ""
    private var lastFollowedAt: Date = Date.distantPast
    // MKV 三端同步状态机（重复判定 / 冲突保护 / 失败重试 / 最终一致性）
    private var lastMkvInfo: MkvSync.MkvInfo? = nil
    private var mkvState = MkvSync.State.idle
    private var lastMkvRepublishAt: Date = Date.distantPast
    private var lastMkvReqAt: Date = Date.distantPast
    private func requestMkvRepublish(_ fileId: String) {
        let now = Date()
        if now.timeIntervalSince(lastMkvReqAt) < 1.2 { return }
        lastMkvReqAt = now
        let from = mkvState
        mkvState = .retry
        let info = lastMkvInfo ?? MkvSync.MkvInfo(fileId: fileId, fileName: "", fileFormat: MkvSync.formatMkv,
                                                  durationSec: 0, resolution: "", page: 1, subFid: "", sentAt: 0, isMkv: true)
        MkvSync.log(from, mkvState, info, "request republish")
        client?.sendMkvRepublishRequest(fileId)
    }
    // 对齐安卓 onRoomUsers：检测新成员加入，房主补发直链与房间倍速
    private var lastUsers: [String] = []
    private var roomUsersKnown = false
    // 房间进度优先：进房后以第一条房间 State 的进度为准（先于本机上次退出的记忆进度），
    // 对齐前不上报本机旧进度，避免把房间里正在播放的进度覆盖成上次退出位置。
    private var hasSyncedRoomState = false
    /// joinPreviewPending 的兜底到期时间（进房预览/首次跟随标记）
    private var joinPreviewDeadline = Date.distantPast
    private var connectAt = Date.distantPast
    // 片源切换保护窗口：本机换源(主动/跟随)后短时间内忽略 List 快照里其他成员残留的旧片源，
    // 防止新旧片源来回跳（Set.file 广播的新切换不受影响）
    private var lastLocalPublishAt = Date.distantPast
    private var lastLocalPublishFile = ""
    private var lastSourceSwitchAt = Date.distantPast
    private var lastSourceSwitchFile = ""
    // 房间无在线片源时的本机回退片源（只有 List 确认房间空才使用，绝不先于房间当前片源上报/播放）
    private var fallbackFileId = ""
    private var fallbackPosSec: Double = -1
    private var fallbackTried = false
    private var fallbackToken = 0
    // 同一房间首次握手才主动发布本机片源；断线自动重连后先等 List/Set 对齐房间当前片源，
    // 不再盲目重发旧片源（否则 iOS 作为创房者重连会把房间最新片源覆盖回创房旧链接）
    private var hasConnectedOnce = false
    // 新加入房间的成员先对齐到房间当前进度；房间在播时对账完成自动起播，
    // 房间暂停时保持预览暂停直到房主复播（无需用户手动点播放键）
    private var previewPaused = false
    private var joinPreviewPending = false
    // 新用户预览暂停期间记录「房间最长进度」：房间内各成员进度不一致时取最大（最靠前）的位置对齐，
    // 避免被某个正在缓冲/落后的成员旧进度拉回前面去。
    private var joinPreviewTarget: Double = -1
    /// 新成员进房对齐目标：房主广播的进度是权威基准（优先于其他成员的 max），-1 表示尚未收到
    private var joinHostTarget: Double = -1
    /// 最近一次 apply 实际起播位置：切源窗口保护用它判断“接近新片起播点”的状态放行
    ///（引擎加载中 localPos 读 0，只用 localPos 会误杀新片源的真实房主状态）
    private var lastApplyStart: Double = -1
    /// 房主最近一次 State/List 进度（仅由房主 setBy==roomOwner 的状态更新）。
    /// 切 P / 换源跟随新片源时起播位置只认房主进度，不用房间最长进度 / 旧集残留 / 本地记忆。
    private var ownerStatePosSec: Double = -1
    private var ownerStatePaused: Bool = true
    private var ownerStateAt: Date = .distantPast
    /// 最近一次跟随新片源的时刻：只接受此之后更新的房主 State，避免旧集房主进度套到新集
    private var sourceSwitchAt: Date = .distantPast
    /// 最近加入房间的成员昵称 → 加入时刻：新成员刚进房时的 0 进度/paused@0 占位态不得
    /// 反过来覆盖房主正在播放的进度（房主是基准，新成员向房主对齐，而不是房主被拉到开头）
    private var recentJoinAt: [String: Date] = [:]
    // 房间销毁定时器（房主与成员全部退出后 5 分钟销毁；有人重新进房即取消）
    private var destroyWorks: [String: DispatchWorkItem] = [:]
    // 成员端兜底：已知房主从成员列表消失后的确认计时（防 DESTROY 广播丢失导致成员留在空房间）
    private var ownerGoneWork: DispatchWorkItem?
    /// 房主离线 20 秒轻提示（不解散），与 ownerGoneWork 一起取消
    private var ownerOfflineToastWork: DispatchWorkItem?

    /// 取消房主离线的两级定时器（提示 + 解散），任何房主回到列表/房间状态变化时调用
    private func cancelOwnerGoneChecks() {
        ownerGoneWork?.cancel(); ownerGoneWork = nil
        ownerOfflineToastWork?.cancel(); ownerOfflineToastWork = nil
    }
    // 加入别人的房间前的存在性校验：超时房间里仍只有自己 → 房间码不存在/房间已解散，取消加入
    private var joinVerifyRoom = ""
    private var joinVerifyWork: DispatchWorkItem?

    /// 本地播放/暂停/拖动/±10s 操作后调用：短时间内忽略远端状态覆盖（对齐安卓 lastLocalActionAt）
    func noteLocalAction() {
        cancelAutoNext()
        lastLocalActionAt = Date()
        // 本地暂停/复播要同步 globalPaused
        globalPaused = state.paused
        // 预览暂停中用户主动点播放：解除预览暂停，先把位置对齐到房间最长进度，再恢复正常同步上报
        if previewPaused && !state.paused {
            resumeDebounceUntil = Date().addingTimeInterval(1.2)
            previewPaused = false
            let t = max(0, joinPreviewTarget)
            if t > 0.5, abs(t - state.posSec) > 0.8 {
                state.posSec = t
                PlayerEngine.shared.seekWhenReady(t)
            }
        }
        reportLocalState(true)
    }

    /// 本地播放/暂停键切换：登记防抖窗口，避免刚切完就被在途的相反状态翻回去
    /// （本机暂停后 1.5s 覆盖 PC 房主的暂停佐证延迟；恢复后 1.2s 忽略在途 paused）。
    func noteLocalPauseToggle(_ paused: Bool) {
        let now = Date()
        if paused { pauseDebounceUntil = now.addingTimeInterval(1.5) }
        else { resumeDebounceUntil = now.addingTimeInterval(1.2) }
    }

    /// 成员永不广播 doSeek=true（SyncWe 式权限模型）：房间基准由房主单方维护，
    /// 成员的播放/暂停/拖动只影响自己。成员广播 doSeek=true 会把房主拽到成员位置，
    /// 房主再被拽回去——「反复归零/来回跳」的根源。
    private func reportLocalState(_ doSeek: Bool) {
        client?.reportState(doSeek && isOwner)
    }

    // MARK: 连接

    /// - Parameter createAsOwner: true = 本机正在「建房/建房换源」（房主身份立即确立并写入本地记录）；
    ///   false = 加入别人的房间（房主身份只能由本地房主记录或对端 OWNER 广播确定）
    func connect(room: String, fileId: String = "", durationSec: Double = 0, createAsOwner: Bool = false) {
        // 房间码规范化：去掉全部空白并转大写（「RZ RW4R」与「RZRW4R」必须是同一个房间）
        let room = LocalStore.normRoom(room)
        if room.isEmpty { return }
        disconnect()
        // 有人重新进入该房间：取消待销毁
        LocalStore.shared.cancelRoomDestroy(room)
        destroyWorks[room]?.cancel()
        destroyWorks[room] = nil
        lastWaitToastRoom = ""
        firstGlobalApplied = false
        globalPaused = false
        pauseDebounceUntil = .distantPast
        resumeDebounceUntil = .distantPast
        followInFlightFileId = ""
        followInFlightAt = .distantPast
        lastLocalActionAt = Date.distantPast
        lastUsers = []
        roomUsersKnown = false
        cancelOwnerGoneChecks()
        // 换房/重连前清掉上一个房间的等待态横幅
        ownerWaiting = false
        state.ownerOffline = false
        hasSyncedRoomState = false
        lastReqOwnerPlayAt = Date.distantPast
        lastOwnerAutoPlayAt = Date.distantPast
        connectAt = Date()
        state.roomListWithoutFile = false
        state.currentRoom = room
        state.connected = false
        // 跨房间状态必须全部重置：否则上一房间的 result/isPublisher/直链会残留，
        // 首次握手「有 result 且 isPublisher 就重新 publish」会把旧房间片源发进新房间并抢房主
        isPublisher = false
        state.result = nil
        state.lastPublishedLink = nil
        state.directLink = nil
        state.users = []
        state.roomOwner = ""
        state.pendingRoomFileId = ""
        state.waitingForSource = false
        // 进新房间重置房间进度与跟随/应用幂等记忆，避免跨房间串用旧进度/旧片源
        state.pendingRoomPos = -1
        state.pendingRoomPaused = false
        fallbackFileId = ""
        fallbackPosSec = -1
        fallbackTried = false
        fallbackToken += 1
        hasConnectedOnce = false
        previewPaused = false
        joinPreviewPending = true
        joinPreviewDeadline = Date().addingTimeInterval(12)
        joinPreviewTarget = -1
        joinHostTarget = -1
        resetOwnerState()
        recentJoinAt.removeAll()
        lastSourceSwitchAt = Date.distantPast
        lastSourceSwitchFile = ""
        appliedRemoteLinkFor = ""
        lastAppliedFileId = ""
        lastAppliedMediaKey = ""
        lastAppliedAt = Date.distantPast
        lastFollowedFileId = ""
        lastFollowedAt = Date.distantPast
        state.syncStatus = "正在连接房间…"
        // 默认昵称带随机后缀并持久化：与安卓「观众1234」区分，避免同名被 Syncplay 服务端
        // 当作同一用户覆盖（表现：房间只显示 1 人 / 双方互相顶掉）
        let name: String
        if !state.nickname.isEmpty {
            name = state.nickname
        } else {
            let generated = "iOS\(Int.random(in: 1000...9999))"
            state.nickname = generated
            LocalStore.shared.setNickname(generated)
            name = generated
        }
        // 房主身份：显式建房（createAsOwner）直接把本机确立为房主并写本地记录（同码重建时清掉销毁标记）；
        // 加入别人房间则只认本地记录（本机曾是该房房主，如房主改名重连），否则留空等 OWNER 广播
        if createAsOwner {
            // 二重验证：建房（成为房主）时生成 4 位进房 PIN，编进 Syncplay 房间名实现服务端原生隔离；
            // 已有 PIN 的房间复用旧 PIN，避免房主重进导致已发出的邀请链接失效
            if LocalStore.shared.requirePin && LocalStore.shared.roomPin(room).isEmpty {
                LocalStore.shared.setRoomPin(room, LocalStore.genPin())
            }
            state.roomOwner = name
            LocalStore.shared.setRoomOwner(room, nickname: name)
            LocalStore.shared.clearRoomDestroyed(room)
        } else {
            let savedOwner = LocalStore.shared.roomOwner(room)
            state.roomOwner = (savedOwner == name) ? savedOwner : ""
        }
        // 二重验证：连 Syncplay 用真实房间名（房间码-PIN），让服务端原生房间隔离生效；
        // 本地状态/UI/历史始终用 6 位房间码
        let syncRoom = LocalStore.shared.makeSyncRoom(room)
        let c = SyncplayClient(host: state.syncHost, port: LocalStore.syncPort,
                               username: name, room: syncRoom, callbacks: self)
        c.roomOwner = state.roomOwner
        client = c
        c.start(fileId: fileId, durationSec: durationSec)
        let heart = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.syncTick()
        }
        // 心跳必须挂 .common：scheduledTimer 只进 default 模式，一旦手指按住屏幕
        // （拖进度条、滑房间列表）就停跳；服务器端会按「上次上报位置 + 已过时间」推算，
        // 停跳期间算出来的本机进度是假的，安卓侧就表现为把你拉回老位置
        RunLoop.main.add(heart, forMode: .common)
        stateTimer = heart
        // 加入别人的房间：先确认房间里确实有房主/成员在线，避免输错房间码也能“进入”一个不存在的空房间
        if isOwner {
            cancelJoinVerify()
        } else {
            startJoinVerify(room)
        }
        // 进入房间把合并口令（房间码-进房码）复制到剪贴板，好友粘贴一次即可加入；完整邀请链接在房内「邀请」里
        let passcode = LocalStore.shared.roomPasscode(room)
        UIPasteboard.general.string = passcode
        if isOwner {
            state.toast("已进入房间 \(room)，进房口令 \(passcode) 已复制")
        } else {
            state.toast("正在进入房间 \(room)…")
        }
    }

    /// 进入房间时登记「本房间上次保存的片源」：仅当房间 List 没有任何在线片源时才回退使用，
    /// 绝不早于房间当前片源 Set.file 上报（否则会把旧片源写回服务端/覆盖房间正在播的新片源）
    func setRoomFallback(fileId: String, posSec: Double = -1) {
        fallbackFileId = fileId
        fallbackPosSec = posSec
        fallbackTried = false
    }

    func onRoomOwner(_ nickname: String) {
        // 冲突保护：已有明确的房主（且仍在房间里在线），不接受别人再声明自己是房主。
        // 例外（接受新声明）：本机是房主（保持自己）不适用；原房主已不在用户列表（房主改名重连）
        // 时允许更新为新昵称。避免成员夺权 / 旧广播覆盖。
        if !state.roomOwner.isEmpty, state.roomOwner != nickname, state.roomOwner != state.nickname,
           state.users.contains(state.roomOwner) {
            SyncplayClient.sdiag("ignore conflicting owner \(nickname), keep \(state.roomOwner)")
            return
        }
        cancelOwnerGoneChecks()
        state.roomOwner = nickname
        client?.roomOwner = nickname
        SyncplayClient.sdiag("onRoomOwner \(nickname) my=\(state.nickname) isOwner=\(isOwner)")
    }

    func onMkvRepublishRequest(_ fileId: String) {
        // 仅房主响应成员 MKV 缺口补发（失败重试），800ms 节流防风暴
        guard isOwner else { return }
        let now = Date()
        if now.timeIntervalSince(lastMkvRepublishAt) < 0.8 { return }
        guard let last = state.lastPublishedLink else { return }
        if !fileId.isEmpty && last.fileId != fileId { return }
        lastMkvRepublishAt = now
        MkvSync.log(.waiting, .retry,
                    MkvSync.MkvInfo(fileId: last.fileId, fileName: last.fileName, fileFormat: last.fileFormat,
                                    durationSec: last.durationSec, resolution: last.resolution, page: last.page,
                                    subFid: last.subFid, sentAt: last.sentAt, isMkv: MkvSync.isMkv(last.title, last.fileFormat)),
                    "republish on MKVREQ")
        sendDirectLink(last)
    }

    func onRoomDestroy() {
        // 房主解散房间：成员立即退房、清空状态、标记房间销毁（之后无法用该房间码重建）
        dissolveRoomByOwner("房主已解散房间，已自动退出")
    }

    /// 房主收到新成员「已对齐进度、请求启播」信令：
    /// 由房主统一启播并上报播放态（paused=false），成员跟随房主起播，
    /// 从而避免「房主不启播、成员和房主各自点暂停互相打架」。
    /// 仅在房主本人、片源已加载、当前处于暂停意图时响应，并做 1.5s 节流。
    func onRequestOwnerPlay() {
        guard isOwner else { return }
        guard state.result != nil, !state.waitingForSource else { return }
        guard state.paused || PlayerEngine.shared.pauseIntended else { return }
        let now = Date()
        if now.timeIntervalSince(lastOwnerAutoPlayAt) < 1.5 { return }
        lastOwnerAutoPlayAt = now
        globalPaused = false
        state.paused = false
        lastLocalActionAt = now
        PlayerEngine.shared.setPaused(false)
        client?.reportState(false)
        state.toast("有新成员进房，已自动开始播放")
        SyncplayClient.sdiag("owner autoplay on member request")
    }

    /// 房主解散/离开房间：成员立即停播退房、标记房间销毁并关闭播放页
    private func dissolveRoomByOwner(_ message: String) {
        cancelOwnerGoneChecks()
        exitOwnerWaiting()
        cancelJoinVerify()
        let code = state.currentRoom
        SyncplayClient.sdiag("dissolveRoomByOwner code=\(code) msg=\(message)")
        stateTimer?.invalidate(); stateTimer = nil
        followWork?.cancel(); followWork = nil
        client?.stop(); client = nil
        state.connected = false
        if !code.isEmpty {
            LocalStore.shared.destroyRoomNow(code)
            destroyWorks[code]?.cancel(); destroyWorks[code] = nil
        }
        PlayerEngine.shared.detach()
        state.currentRoom = ""
        state.roomOwner = ""
        state.result = nil
        state.lastPublishedLink = nil
        state.directLink = nil
        state.pendingRoomFileId = ""
        state.showingPlayer = false
        state.waitingForSource = false
        state.roomListWithoutFile = false
        state.users = []
        state.syncStatus = "已退出房间"
        state.toast(message)
        NotificationCenter.default.post(name: .bilisyncRoomChanged, object: nil)
    }

    /// 房主主动退出房间：广播 DESTROY → 立即销毁房间（成员随之退出且无法重建）
    /// 房主解散房间：先广播 DESTROY 并给发送线程留出写出时间，再把本地状态彻底清空。
    /// 注意：不能立刻 disconnect()——stop() 第一行会清空发送队列，DESTROY 将永远发不出去
    /// （成员收不到、房间不销毁）；同时必须清 currentRoom/result/isPublisher，否则下次建房
    /// 因 currentRoom 非空不会生成新房号/不会 connect，房主权限永远丢失。
    func leaveAsOwner() {
        let code = state.currentRoom
        guard !code.isEmpty else { return }
        cancelAutoNext()
        cancelOwnerGoneChecks()
        cancelJoinVerify()
        client?.sendRoomDestroy()
        LocalStore.shared.destroyRoomNow(code)
        destroyWorks[code]?.cancel(); destroyWorks[code] = nil
        stateTimer?.invalidate(); stateTimer = nil
        followWork?.cancel(); followWork = nil
        isPublisher = false
        state.connected = false
        state.syncStatus = "已退出房间"
        state.currentRoom = ""
        state.roomOwner = ""
        state.result = nil
        state.lastPublishedLink = nil
        state.directLink = nil
        state.pendingRoomFileId = ""
        state.waitingForSource = false
        state.roomListWithoutFile = false
        state.users = []
        PlayerEngine.shared.detach()
        state.showingPlayer = false
        NotificationCenter.default.post(name: .bilisyncRoomChanged, object: nil)
        // 延迟 0.25s 再断开连接：让 TX 线程（50ms 轮询）把队列里的 DESTROY 真正写进 socket
        let old = client
        client = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { old?.stop() }
    }

    func disconnect() {
        cancelAutoNext()
        cancelOwnerGoneChecks()
        cancelJoinVerify()
        // 房主与成员全部退出（房间里只剩自己/已无人）→ 5 分钟后销毁；还有人在线则取消销毁
        let code = state.currentRoom
        if !code.isEmpty {
            if state.users.count <= 1 { scheduleRoomDestroy(code) } else { LocalStore.shared.cancelRoomDestroy(code) }
        }
        stateTimer?.invalidate(); stateTimer = nil
        followWork?.cancel(); followWork = nil
        client?.stop(); client = nil
        state.connected = false
        state.syncStatus = "已退出房间"
    }

    // MARK: 加入房间校验（房间是否存在）

    /// 加入别人的房间：5 秒宽限内成员列表除自己外仍无人 → 判为房间码不存在/房间已解散，取消加入。
    /// 连接服务器 + 收到首次成员列表通常 <1.5s；保留宽限避免网络慢误判。
    private func startJoinVerify(_ room: String) {
        joinVerifyWork?.cancel(); joinVerifyWork = nil
        joinVerifyRoom = room
        let w = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.joinVerifyRoom == room, self.state.currentRoom == room else { return }
            let others = self.state.users.contains {
                !$0.isEmpty && $0 != self.state.nickname
            }
            if others {
                SyncplayClient.sdiag("join verified room=\(room) users=\(self.state.users.count)")
                self.cancelJoinVerify()
            } else {
                self.failJoinVerify(room)
            }
        }
        joinVerifyWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: w)
    }

    private func cancelJoinVerify() {
        joinVerifyWork?.cancel(); joinVerifyWork = nil
        joinVerifyRoom = ""
    }

    /// 校验失败：清空本机房间状态并提示；不标记房间销毁（可能是输错码，避免污染本地房间记录）
    private func failJoinVerify(_ room: String) {
        guard joinVerifyRoom == room, state.currentRoom == room else { return }
        joinVerifyRoom = ""
        joinVerifyWork?.cancel(); joinVerifyWork = nil
        SyncplayClient.sdiag("join verify failed room=\(room) users=\(state.users.count)")
        cancelOwnerGoneChecks()
        stateTimer?.invalidate(); stateTimer = nil
        followWork?.cancel(); followWork = nil
        client?.stop(); client = nil
        state.connected = false
        LocalStore.shared.cancelRoomDestroy(room)
        LocalStore.shared.removeJoinedRoom(room)
        PlayerEngine.shared.detach()
        state.currentRoom = ""
        state.roomOwner = ""
        state.result = nil
        state.lastPublishedLink = nil
        state.directLink = nil
        state.pendingRoomFileId = ""
        state.showingPlayer = false
        state.waitingForSource = false
        state.roomListWithoutFile = false
        state.users = []
        state.syncStatus = "未加入房间"
        let hint = (room.contains("B") || room.contains("8")) ? "（注意 8 与 B 不要看混）" : ""
        state.toast("房间 \(room) 不存在或已解散，请检查房间码\(hint)")
        NotificationCenter.default.post(name: .bilisyncRoomChanged, object: nil)
    }

    // MARK: 房间销毁（5 分钟）

    func scheduleRoomDestroy(_ code: String) {
        LocalStore.shared.scheduleRoomDestroy(code)
        armDestroyTimer(code)
    }

    /// 按已登记的到期时间启动本机定时器（App 重启后 resume）
    func resumePendingDestroyTimers() {
        for (code, _) in LocalStore.shared.pendingDestroyDeadlines() { armDestroyTimer(code) }
    }

    private func armDestroyTimer(_ code: String) {
        let c = LocalStore.normRoom(code)
        guard !c.isEmpty else { return }
        destroyWorks[c]?.cancel()
        let deadline = LocalStore.shared.pendingDestroyDeadlines()[c] ?? 0
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let wait = max(0, Double(deadline - nowMs) / 1000.0)
        let w = DispatchWorkItem { [weak self] in
            LocalStore.shared.destroyRoomNow(c)
            self?.destroyWorks[c] = nil
            SyncplayClient.sdiag("room destroyed after idle: \(c)")
            NotificationCenter.default.post(name: .bilisyncRoomChanged, object: nil)
        }
        destroyWorks[c] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: w)
    }

    func setSyncEnabled(_ on: Bool) {
        state.syncEnabled = on
        client?.stateEnabled = on
        if on { firstGlobalApplied = false; reportLocalState(true) }
    }

    func sendChat(_ text: String) {
        client?.sendChat(text)
        let t = text.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty {
            // 记录本机刚发送的内容，供 onChat 兜底去除服务器回显的自身消息
            lastLocalChatText = t
            lastLocalChatAt = Date()
            state.chat.append(ChatMessage(user: state.nickname, text: text, mine: true))
        }
    }

    func setFile(_ fileId: String, durationSec: Double = 0) {
        client?.setFile(fileId, durationSec: durationSec)
    }

    func reportState(_ doSeek: Bool) {
        client?.reportState(doSeek)
    }

    func sendSpeed(_ speed: Float) {
        client?.sendSpeed(speed)
    }

    private func syncTick() {
        // F5：借 1s 心跳做兜底解锁。取链最长等 20s，超时即释放切 P / 换档互斥；
        // 同时递增代际令牌，把仍在途的旧请求作废，迟到回包因令牌不匹配被丢弃，
        // 不会在用户重新发起切换后把播放切回旧集/旧档。
        if quarkPartBusy, Date() > quarkBusyDeadline {
            quarkPartBusy = false
            quarkBusyDeadline = Date.distantPast
            quarkSwitchGen &+= 1
            SyncplayClient.sdiag("busy-timeout 20s 未等到夸克取链结果，释放切P/换档互斥并作废在途令牌")
        }
        if state.syncEnabled && state.connected {
            client?.sendStateNow()
        }
    }

    // MARK: 夸克分 P（同目录整季）

    private var quarkPartBusy = false
    /// busy 的兜底解锁时刻（F5）：QuarkParser.getDownloadUrl 是同步网络调用，链路挂住不返回时
    /// （DNS 抽风、iPad 回前台、412 重试）busy 会永久为真，之后所有切 P / 换档只会提示
    /// 「上一次切换还在进行」，必须退房间或杀进程才能恢复。
    private var quarkBusyDeadline = Date.distantPast
    /// 切 P / 换档的代际令牌（F5）：每次发起切换或超时解锁都自增；
    /// 后台回包只有在令牌仍等于自己发起时的值才允许落地，杜绝迟到旧回包覆盖新播放。
    private var quarkSwitchGen = 0

    /// 夸克切 P：只有房主可以（与 B 站切 P 的权限一致）。
    /// 做法是取同目录下一集的直链，然后完全复用现成的换源管道
    /// （apply(autoPlay:true, startPos:0) → publish → Set.file + 房主代取直链下发），
    /// 因此房间协议零改动，安卓/iOS 成员按「房主换片源」跟随，进度与暂停沿用已修好的链路。
    func switchQuarkPart(_ page: Int) {
        cancelAutoNext()
        guard isOwner else { state.toast("只有房主可以切换分P"); return }
        guard let res = state.result, res.isQuark else { return }
        guard let series = LocalStore.shared.quarkSeries(videoFid: res.sourceFid) else {
            state.toast("本片源没有可用的分P记录"); return
        }
        guard page >= 1, page <= series.parts.count else {
            state.toast(page < 1 ? "已经是第一 P" : "已经是最后一 P"); return
        }
        let part = series.parts[page - 1]
        if part.fid == res.sourceFid { return }
        guard !quarkPartBusy else { state.toast("上一次切换还在取直链，稍等…"); return }
        quarkPartBusy = true
        quarkBusyDeadline = Date().addingTimeInterval(20)
        quarkSwitchGen &+= 1
        let gen = quarkSwitchGen
        state.toast("正在切换到 \(part.name)…")
        let title = res.title
        let seriesParts = series.parts
        // pages 必须始终是「整季」列表：若当前 result.pages 因历史路径退化成单集（旧 restore 兜底），
        // 用本地分 P 映射重建，保证选集面板始终能看到全部分 P。
        let pages: [BiliPage] = (res.pages.count >= seriesParts.count && seriesParts.count >= 2)
            ? res.pages
            : seriesParts.enumerated().map { BiliPage(cid: Int64($0.offset + 1), page: $0.offset + 1,
                                                       part: $0.element.name, duration: 0) }
        let ck = res.httpCookie.isEmpty ? state.quarkCookie : res.httpCookie
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let link = try QuarkParser.getDownloadUrl(ck, fid: part.fid)
                var nres = BiliResult(
                    bvid: "quark|\(part.fid)", cid: 0, title: title, pages: pages,
                    playUrl: link.url, videoUrl: nil, audioUrl: nil, isDash: false,
                    quality: 0, acceptQuality: [0], durationSec: link.durationSec,
                    sourceKind: "quark", sourceFid: part.fid,
                    httpCookie: link.cookie.isEmpty ? ck : link.cookie,
                    httpReferrer: QuarkParser.referer, httpUserAgent: QuarkParser.ua,
                    subFid: part.subFid, subName: part.subName,
                    quarkResolution: link.resolution)
                nres.currentP = page
                DispatchQueue.main.async {
                    guard self.quarkSwitchGen == gen else { return } // F5：超时或被新切换取代，丢弃迟到回包
                    self.quarkPartBusy = false
                    self.quarkBusyDeadline = Date.distantPast
                    // 顺序与 B 站切 P 保持一致；startPos=0 —— 新的一集从片头起播
                    // （上一集的 durationSec/posSec 由 apply 内部按新片源重置）
                    self.apply(nres, autoPlay: true, startPos: 0)
                    self.publish(nres)
                    if !self.state.currentRoom.isEmpty {
                        LocalStore.shared.setRoomSource(self.state.currentRoom, bvid: nres.roomFileId,
                                                        page: page, title: part.name, posMs: 0,
                                                        durMs: Int64(nres.durationSec * 1000))
                    }
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    guard self.quarkSwitchGen == gen else { return } // F5：同上的迟到保护
                    self.quarkPartBusy = false
                    self.quarkBusyDeadline = Date.distantPast
                    self.state.toast("切 P 失败（\(part.name)）：\(msg)")
                    if QuarkParser.looksLikeCookieExpired(msg) { self.state.toast("夸克 Cookie 可能已过期，重新复制后再试") }
                }
            }
        }
    }

    /// 夸克画质换档（只房主）：同一个 fid 用不同 prefer 重新取链再 apply+publish。
    /// fileId 不变而 URL 变化 → mediaKey 不同，不会被 apply 的 3s 同源幂等窗吞掉；
    /// 成员端靠「房主代取直链下发」跟到新链，进度按当前位置续播、不回零。
    func switchQuarkQuality(_ prefer: String) {
        guard isOwner else { state.toast("只有房主可以切换画质"); return }
        guard let res = state.result, res.isQuark, !res.sourceFid.isEmpty else {
            state.toast("B 站片源请在播放页画质面板选档"); return
        }
        guard !quarkPartBusy else { state.toast("上一次切换还在进行，稍等…"); return }
        quarkPartBusy = true
        quarkBusyDeadline = Date().addingTimeInterval(20)
        quarkSwitchGen &+= 1
        let gen = quarkSwitchGen
        state.toast("正在切换到 \(QuarkParser.resolutionLabel(prefer))…")
        let ck = res.httpCookie.isEmpty ? state.quarkCookie : res.httpCookie
        let keepPos = state.posSec
        let pausedNow = state.paused
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let link = try QuarkParser.getDownloadUrl(ck, fid: res.sourceFid, prefer: prefer)
                var nres = res
                nres.playUrl = link.url
                nres.quarkResolution = link.resolution
                // 4.2：换档重取链只返回单文件；若当前 pages 已退化成单集，从本地整季映射还原，
                // 避免「切档后分 P 面板只剩当前集」（对齐安卓 restoreQuarkAsPublisher 的还原逻辑）
                if nres.pages.count <= 1, let series = LocalStore.shared.quarkSeries(videoFid: nres.sourceFid), series.parts.count >= 2 {
                    nres.pages = series.parts.enumerated().map {
                        BiliPage(cid: Int64($0.offset + 1), page: $0.offset + 1, part: $0.element.name, duration: 0)
                    }
                    if let idx = series.parts.firstIndex(where: { $0.fid == nres.sourceFid }) {
                        nres.currentP = idx + 1
                        if nres.subFid.isEmpty { nres.subFid = series.parts[idx].subFid }
                        if nres.subName.isEmpty { nres.subName = series.parts[idx].subName }
                    }
                    if !series.dirName.isEmpty, nres.title.isEmpty || nres.title == "夸克视频" { nres.title = series.dirName }
                }
                // 换档重新取链会下发新的 Video-Auth，必须同步更新 Cookie，否则播放 CDN 412
                if !link.cookie.isEmpty { nres.httpCookie = link.cookie }
                if link.durationSec > 0 { nres.durationSec = link.durationSec }
                DispatchQueue.main.async {
                    guard self.quarkSwitchGen == gen else { return } // F5：超时或被新切换取代，丢弃迟到回包
                    self.quarkPartBusy = false
                    self.quarkBusyDeadline = Date.distantPast
                    self.apply(nres, autoPlay: !pausedNow, startPos: keepPos)
                    self.publish(nres)
                    self.state.toast("已切到 \(QuarkParser.resolutionLabel(link.resolution))")
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    guard self.quarkSwitchGen == gen else { return } // F5：同上的迟到保护
                    self.quarkPartBusy = false
                    self.quarkBusyDeadline = Date.distantPast
                    self.state.toast("夸克换档失败：\(msg)")
                }
            }
        }
    }

    // MARK: B 站切 P / 切集互斥与超时看门狗（对齐安卓 loading 看门狗 + loadGen 代际校验）

    /// 切 P / 切集是否在进行（对齐安卓 loading / PlayerView 原 switchingPart）
    private var biliPartBusy = false
    /// 代际令牌：每次发起切换或超时解锁都自增；后台回包只有令牌仍等于发起时的值才允许落地，
    /// 杜绝迟到回包覆盖当前片源（对齐安卓 loadGen）
    private var biliPartGen = 0
    /// 超时看门狗：解析卡住时强制解锁并按目标 P/集重新解析，打破「锁死无法切换」
    private var biliPartWatchdog: DispatchWorkItem?
    /// 看门狗触发时要重新解析的目标（kind: "page" / "season"，value: 目标序号）
    private var pendingBiliPart: (kind: String, value: Int)?
    /// 同目标自动重试次数上限，避免解析持续失败时无限重解析
    private var biliPartAutoRetry = 0

    /// B 站切 P（对齐安卓 switchPage）：复用已有 pages 元数据只请求 playurl，避免重复请求 view 被风控。
    /// 带 20s 看门狗 + 代际令牌：长时间播放后解析卡住时自动解锁并按目标 P 重解析，不再永久「切不动」。
    func switchBiliPage(_ target: Int, isRetry: Bool = false) {
        cancelAutoNext()
        guard isOwner else { state.toast("只有房主可以切换分P"); return }
        guard let res = state.result, !res.isQuark else { return }
        if target < 1 || target > res.pages.count {
            state.toast(target < 1 ? "已经是第一 P" : "已经是最后一 P"); return
        }
        if target == res.currentP { return }
        guard !biliPartBusy else { state.toast("上一次切换还在解析，稍等…"); return }
        biliPartBusy = true
        if !isRetry { biliPartAutoRetry = 0 }
        pendingBiliPart = ("page", target)
        biliPartGen &+= 1
        let gen = biliPartGen
        armBiliPartWatchdog(gen: gen)
        state.toast("正在切换到 P\(target)…")
        let page = res.pages[target - 1]
        let pages = res.pages
        let bvid = res.bvid
        let title = res.title, cover = res.cover, owner = res.owner
        let qn = state.currentQn
        let cookie = state.biliCookie
        let maxQn = BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                // 优先只请求 playurl，失败再退回完整 parse 一次（极端情况下 cid/接口变动）
                let new: BiliResult
                do {
                    new = try BiliParser.parsePage(bvid: bvid, page: page, pages: pages, title: title,
                                                   cover: cover, owner: owner, qn: qn, cookie: cookie,
                                                   maxAllowedQn: maxQn)
                } catch {
                    new = try BiliParser.parse(bvid, pageIndex: target, qn: qn, cookie: cookie,
                                               maxAllowedQn: maxQn)
                }
                DispatchQueue.main.async {
                    guard self.biliPartGen == gen else { return } // 看门狗/新切换已作废本次回包
                    self.clearBiliPartBusy()
                    self.apply(new, autoPlay: true, startPos: 0)
                    self.publish(new)
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    guard self.biliPartGen == gen else { return }
                    self.clearBiliPartBusy()
                    self.state.toast("切 P 失败（P\(target)）：\(msg)")
                }
            }
        }
    }

    /// B 站视频合集（ugc_season）切集（对齐安卓 switchSeasonEpisode）：每集独立 BV 号，须完整 parse。
    func switchSeasonEpisode(_ target: Int, isRetry: Bool = false) {
        cancelAutoNext()
        guard isOwner else { state.toast("只有房主可以切换剧集"); return }
        guard let res = state.result else { return }
        guard let ep = res.seasonEpisodes.first(where: { $0.index == target }) else { return }
        guard !biliPartBusy else { state.toast("上一次切换还在解析，稍等…"); return }
        biliPartBusy = true
        if !isRetry { biliPartAutoRetry = 0 }
        pendingBiliPart = ("season", target)
        biliPartGen &+= 1
        let gen = biliPartGen
        armBiliPartWatchdog(gen: gen)
        state.toast("正在切换到第 \(ep.index) 集…")
        let qn = state.currentQn
        let cookie = state.biliCookie
        let maxQn = BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip)
        let bvid = ep.bvid
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let new = try BiliParser.parse(bvid, pageIndex: 1, qn: qn,
                                               cookie: cookie, maxAllowedQn: maxQn)
                DispatchQueue.main.async {
                    guard self.biliPartGen == gen else { return }
                    self.clearBiliPartBusy()
                    self.apply(new, autoPlay: true, startPos: 0)
                    self.publish(new)
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    guard self.biliPartGen == gen else { return }
                    self.clearBiliPartBusy()
                    self.state.toast("切换第 \(ep.index) 集失败：\(msg)")
                }
            }
        }
    }

    // MARK: 自动连播下一集（只房主/独立播放生效；成员跟随房主 Set.file）

    /// 播放自然结束回调（AV/VLC ended，由 PlayerView 的 onEnd 转发）：
    /// 只房主触发，4 秒倒计时后切下一集，倒计时期间任何操作都会取消。
    func onPlaybackEnded() {
        // 结束回调可能来自非主线程（播放器通知）：统一切主线程（会碰 @Published 状态与定时器）
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.onPlaybackEnded() }
            return
        }
        guard isOwner else { return }           // 成员不切集：跟房主的 Set.file 走
        guard !PlayerEngine.shared.pauseIntended else { return }
        if autoNextWork != nil { return }        // 已排程（防 VLC ended 重复回调）
        guard let plan = nextEpisodePlan() else { return }
        cancelAutoNext()
        autoNextToken &+= 1
        let token = autoNextToken
        state.toast("4 秒后自动播放：\(plan.label)（暂停/拖动可取消）")
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, self.autoNextToken == token else { return }
            self.autoNextWork = nil
            guard !PlayerEngine.shared.pauseIntended else { return }
            SyncplayClient.sdiag("auto-next -> \(plan.label)")
            plan.run()
        }
        autoNextWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: w)
    }

    /// 取消已排程的自动连播（切集/换源/本地操作/断开/房主收到暂停命令时调用）
    private func cancelAutoNext() {
        autoNextToken &+= 1
        autoNextWork?.cancel()
        autoNextWork = nil
    }

    /// 当前片源是否有下一集（B 站分 P / 合集 / 夸克整季分 P）
    private func nextEpisodePlan() -> (label: String, run: () -> Void)? {
        guard let res = state.result else { return nil }
        if res.isQuark {
            guard let series = LocalStore.shared.quarkSeries(videoFid: res.sourceFid),
                  res.currentP >= 1, res.currentP < series.parts.count else { return nil }
            let next = res.currentP + 1
            return ("第 \(next) P：\(series.parts[next - 1].name)", { [weak self] in self?.switchQuarkPart(next) })
        }
        if !res.seasonEpisodes.isEmpty, res.seasonIndex > 0, res.seasonIndex < res.seasonEpisodes.count {
            let ep = res.seasonEpisodes[res.seasonIndex]
            return ("第 \(ep.index) 集：\(ep.title)", { [weak self] in self?.switchSeasonEpisode(ep.index) })
        }
        if res.pages.count > 1, res.currentP >= 1, res.currentP < res.pages.count {
            let next = res.currentP + 1
            return ("P\(next)：\(res.pages[next - 1].part)", { [weak self] in self?.switchBiliPage(next) })
        }
        return nil
    }

    private func clearBiliPartBusy() {
        biliPartBusy = false
        pendingBiliPart = nil
        biliPartWatchdog?.cancel(); biliPartWatchdog = nil
    }

    /// 20s 看门狗：解析卡住时强制解锁 + 自增代际作废旧回包 + 按目标 P/集重解析一次
    private func armBiliPartWatchdog(gen: Int) {
        biliPartWatchdog?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, self.biliPartBusy, self.biliPartGen == gen else { return }
            let retry = self.pendingBiliPart
            self.biliPartBusy = false
            self.pendingBiliPart = nil
            self.biliPartWatchdog = nil
            self.biliPartGen &+= 1 // 作废仍在途的旧解析回包
            SyncplayClient.sdiag("B站切P/切集 20s 解析超时：强制解锁 + 作废在途令牌")
            if self.biliPartAutoRetry < 1, let r = retry {
                self.biliPartAutoRetry += 1
                self.state.toast("切换/解析超时，正在重新加载…")
                switch r.kind {
                case "season": self.switchSeasonEpisode(r.value, isRetry: true)
                default: self.switchBiliPage(r.value, isRetry: true)
                }
            } else {
                self.biliPartAutoRetry = 0
                self.state.toast("切换超时，请检查网络后重试")
            }
        }
        biliPartWatchdog = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
    }

    // MARK: 房主发布片源与直链

    private func makeDirectLink(_ res: BiliResult) -> DirectLink {
        DirectLink(
            fileId: res.roomFileId,
            videoUrl: res.videoUrl ?? "",
            audioUrl: res.audioUrl ?? "",
            playUrl: res.playUrl,
            isDash: res.isDash,
            quality: res.quality,
            durationSec: res.durationSec,
            title: res.title,
            sentAt: Int64(Date().timeIntervalSince1970 * 1000),
            cookie: res.httpCookie,
            referrer: res.httpReferrer,
            userAgent: res.httpUserAgent,
            sourceKind: res.sourceKind,
            // 夸克整季分 P 也要把 pages 随直链下发，否则成员端 applyDirectLink 拿不到
            // 分 P 元数据、本机又没存过该片，就退化成单 P（表现为「分 P 只显示一集」）。
            // 与 QuarkBrowserSheet.playQuark / 文档 §5.2 一致；60 片×120=7200 字符足够容纳整季。
            pages: res.pages,
            subFid: res.isQuark ? res.subFid : "",
            subName: res.isQuark ? res.subName : "",
            // 封面与夸克档位随直链一起下发：成员跟随缓存直链时无需再请求 view 接口。
            // 这修的是「解析视频后成员端有概率丢掉 B 站封面」——成员命中 dl.fresh() 分支时
            // cover 只能来自本机 sameVideoOld，跨房间/换源那一下没旧结果可继承 → 空封面。
            cover: res.normalizedCover,
            resolution: res.quarkResolution,
            // 当前分 P 序号随直链下发：夸克 fileId=quark|fid 不含集号，成员端只能靠 page 定位当前集；
            // 缺省恒为 1 时，房主切到 P2/P3 后成员端与选集面板仍显示第一 P。
            page: max(1, res.currentP),
            // B 站视频合集（ugc_season）随直链下发：成员端跟随缓存直链时也能看到/切换合集选集。
            // 空合集序列化为省略字段（Gson/安卓端 seasonEpisodes 为 null 时同样省略）。
            seasonTitle: res.seasonTitle,
            seasonEpisodes: res.seasonEpisodes.isEmpty ? nil : res.seasonEpisodes,
            seasonIndex: res.seasonIndex,
            // MKV 三端同步契约：格式与规范化文件名由房主单一权威下发，成员据此做重复/冲突判定
            fileFormat: MkvSync.isMkv(res.title, nil) ? MkvSync.formatMkv : "",
            fileName: MkvSync.canonicalFileName(res.title),
            // 房主匹配到的在线字幕随直链下发：成员用同一 file_id + 房主 Api-Key 直接下载，免配 key / 免各自匹配
            onlineSubFileId: SubtitleStore.shared.activeOnlineSub.map { String($0.fileId) } ?? "",
            onlineSubKey: SubtitleStore.shared.activeOnlineSub != nil ? LocalStore.shared.openSubtitlesApiKey : "",
            onlineSubLang: SubtitleStore.shared.activeOnlineSub?.language ?? "",
            onlineSubName: SubtitleStore.shared.activeOnlineSub?.release ?? ""
        )
    }

    /// 本机解析出片源后：Set.file + 下发 DirectLink（若开关开或是夸克片源）
    func publish(_ res: BiliResult) {
        // 权限门禁：不是房主一律拒绝（房主身份由 connect(createAsOwner:)/本地记录/OWNER 广播确立，
        // 不再允许「房主为空时谁先发布谁就是房主」的抢占通道）
        guard isOwner else {
            state.toast("只有房主可以更换视频")
            return
        }
        isPublisher = true
        // 主动发布片源 = 房主：确立房主身份、记录本地并广播 OWNER 给成员
        state.roomOwner = state.nickname
        client?.roomOwner = state.nickname
        if !state.currentRoom.isEmpty { LocalStore.shared.setRoomOwner(state.currentRoom, nickname: state.nickname) }
        client?.sendOwner(state.nickname)
        state.result = res
        lastLocalPublishAt = Date()
        lastLocalPublishFile = res.roomFileId
        joinPreviewPending = false
        previewPaused = false
        joinPreviewTarget = -1
        markSourceSwitched(res.roomFileId)
        let dl = makeDirectLink(res)
        state.lastPublishedLink = dl
        state.directLink = dl
        // 顺序关键：先 Set.file 再发直链分片（同一连接保序）。安卓 PlayerActivity.onRemoteDirectLink
        // 只在 dl.fileId == followingFile 时接受直链（followingFile 由跟随 Set.file/List 才赋值），
        // 之前 setFile 被丢进主队列 async、直链却同步 emit，导致安卓永远先收到直链而丢弃。
        client?.setFile(res.roomFileId, durationSec: Double(res.durationSec))
        sendDirectLink(dl)
        SyncplayClient.sdiag("publish file=\(res.roomFileId) isPublisher=true")
    }

    /// 本机（成员/重进房时）自行解析出直链后也向房间广播一次：
    /// iOS 重启后以成员身份重进房间只会 Set.file 不再 publish，安卓会一直等不到房主直链。
    private func shareResolvedLink(_ res: BiliResult) {
        let dl = makeDirectLink(res)
        state.lastPublishedLink = dl
        state.directLink = dl
        sendDirectLink(dl)
        SyncplayClient.sdiag("shareResolvedLink file=\(res.roomFileId)")
    }

    /// 下发直链（开关开或夸克片源强制下发）；重发时也走这里
    private func sendDirectLink(_ dl: DirectLink) {
        // 房主制：只有房主可以向房间广播/补发直链；成员只缓存收到的直链，不得广播（避免顶掉房主直链）
        guard isOwner else {
            SyncplayClient.sdiag("sendDirectLink skipped non-owner file=\(dl.fileId)")
            return
        }
        guard state.shareDirectLink || dl.sourceKind == "quark" else {
            SyncplayClient.sdiag("sendDirectLink skipped shareDirectLink=false file=\(dl.fileId)")
            return
        }
        guard let d = try? JSONEncoder().encode(dl), let json = String(data: d, encoding: .utf8) else { return }
        SyncplayClient.sdiag("sendDirectLink file=\(dl.fileId) jsonLen=\(json.count) clientNil=\(client == nil) room=\(state.currentRoom)")
        client?.sendDirectLink(json)
    }

    /// 记录本机片源刚切换（主动发布或跟随远端），用于 List 残留旧片源保护窗口
    private func markSourceSwitched(_ fileId: String) {
        guard !fileId.isEmpty else { return }
        lastSourceSwitchAt = Date()
        lastSourceSwitchFile = fileId
        fallbackToken += 1
    }

    /// 记录房主进度（仅由房主 State/List 调用）：切 P / 换源跟随时作为唯一权威起播基准
    private func recordOwnerState(_ position: Double, paused: Bool, messageAge: Double) {
        let eff = position + (paused ? 0 : max(0, messageAge))
        // 越界（旧集）进度不写入房主基准：否则 expectedOwnerPos 会把上一集的秒数当新集起播点（④）
        let dur = PlayerEngine.shared.duration
        if dur.isFinite, dur > 1.0, eff > dur + 0.8 { return }
        ownerStatePosSec = max(0, eff)
        ownerStatePaused = paused
        ownerStateAt = Date()
    }

    /// 房主离线等待态：成员端暂停播放、横幅常驻；不 sendRoomDestroy、不 destroyRoomNow、
    /// 不写 room_destroyed、不清 room_pin_*，成员不退房、心跳照常。房主 State 到达后自动复播。
    private var ownerWaiting = false

    private func enterOwnerWaiting() {
        guard !ownerWaiting else { return }
        ownerWaiting = true
        state.ownerOffline = true
        if !PlayerEngine.shared.pauseIntended {
            PlayerEngine.shared.setPaused(true)
            state.paused = true
            globalPaused = true
        }
        state.toast("房主离线，已暂停播放，等 TA 回来自动继续")
    }

    private func exitOwnerWaiting() {
        guard ownerWaiting else { return }
        ownerWaiting = false
        state.ownerOffline = false
        SyncplayClient.sdiag("owner back -> exit waiting")
    }

    /// 开始跟随新片源：只认此刻之后更新的房主 State（旧集房主进度由 ownerStateAt 门控过滤）
    private func markOwnerSourceSwitch() {
        sourceSwitchAt = Date()
        // 关键：清掉跨片源残留。上一部片源的房主进度/房间高水位若不清，
        // 会泄漏到新片源：起播位置带出旧视频的秒数（新片直接跳到旧片尾），
        // 成员「同步」按钮永远对齐到旧片位置（605.3 事件）。
        ownerStatePosSec = -1
        ownerStateAt = .distantPast
        state.pendingRoomPos = -1
        joinPreviewTarget = -1
        joinHostTarget = -1
        lastApplyStart = -1
    }

    /// 切 P / 换源跟随起播位置（秒）：只认切换之后更新的房主进度；尚无则归 0 等房主心跳对齐
    private func expectedOwnerPos() -> Double {
        if ownerStatePosSec < 0 || ownerStateAt <= .distantPast || ownerStateAt < sourceSwitchAt { return 0 }
        let extra = ownerStatePaused ? 0 : Date().timeIntervalSince(ownerStateAt)
        return max(0, ownerStatePosSec + extra)
    }

    private func resetOwnerState() {
        ownerStatePosSec = -1
        ownerStatePaused = true
        ownerStateAt = .distantPast
        sourceSwitchAt = .distantPast
    }

    /// 预览锁是否仍然生效（带兜底到期）。
    /// F1：joinPreviewPending 的消费点原来全是可选路径 —— 重连 / 同片源直链命中缓存时，
    /// applyDirectLink 在消费之前就 return、followRemoteFile 又只在 joinPreview=true 时才消费，
    /// 于是一次进房留下的 pending 会永久为真：getLocalState 恒返回 nil（别人看不到本机进度与暂停），
    /// onGlobalState 每帧在预览分支早退（本机完全不跟随），只能换源或杀进程恢复。
    /// 超过兜底时限仍未消费就自动释放并留日志；previewPaused（等用户点播放）不参与超时，那是有意等待。
    private func previewLockActive(now: Date? = nil) -> Bool {
        if joinPreviewPending, (now ?? Date()) > joinPreviewDeadline {
            joinPreviewPending = false
            SyncplayClient.sdiag("preview-expire 兜底释放 joinPreviewPending（首次跟随标记未被任何 apply 消费）")
        }
        return previewPaused || joinPreviewPending
    }

    /// 新加入房间后的第一次远端片源应用：消费「预览暂停」标记
    private func consumeJoinPreview() -> Bool {
        let v = joinPreviewPending
        joinPreviewPending = false
        return v
    }

    /// 片源标识等价判断：兼容旧格式裸 BV 与 bili|BV|cid；cid 为 0 时视为通配
    private func sameFileId(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let ra = RoomFileId.parse(a), rb = RoomFileId.parse(b)
        return !ra.isQuark && !rb.isQuark && !ra.bvid.isEmpty && ra.bvid == rb.bvid
            && (ra.cid == 0 || rb.cid == 0 || ra.cid == rb.cid)
    }

    /// 进房/跟随起播位置：始终优先房间 List/State 给出的进度；
    /// 房间尚未提供状态时从 0 起播，等第一条房间 State 到达后立即对齐到房间正在播放的进度，
    /// 不再用「上次退出时的记忆进度」抢占房间进度。
    private func preferredStartPos(fileId: String = "", isPartSwitch: Bool = false) -> Double {
        // 切 P / 换源跟随（本机已有片源在播，非预览态）：起播位置只认房主进度，
        // 不用房间最长进度 / 旧集残留 / 本地记忆。进房首次跟随不传 isPartSwitch，走原路径。
        if isPartSwitch {
            markOwnerSourceSwitch()
            return expectedOwnerPos()
        }
        // 新加入预览：优先用已见过的「房间最长进度」
        if previewPaused || joinPreviewPending {
            let best = max(max(joinPreviewTarget, state.pendingRoomPos), 0)
            if best > 0.5 { return best }
        }
        let roomPos = state.pendingRoomPos
        guard roomPos >= 0 else { return 0 }
        // 房间记录的位置属于上一个片源时（切换片源瞬间的旧进度）不能套到新片源上，
        // 否则会把 260s 这类超出新视频时长(如 132s)的位置传给新片源，VLC 直接卡死缓冲
        if let cur = state.result?.roomFileId, !fileId.isEmpty, cur != fileId {
            return 0
        }
        return roomPos
    }

    // MARK: SyncplayClient.Callbacks

    func onStatus(_ text: String) { state.syncStatus = text }

    func onConnection(_ connected: Bool) {
        state.connected = connected
        if connected {
            let firstConn = !hasConnectedOnce
            hasConnectedOnce = true
            SyncplayClient.sdiag("onConnection(true) room=\(state.currentRoom) first=\(firstConn) publisher=\(isPublisher) hasResult=\(state.result != nil) hasLastLink=\(state.lastPublishedLink != nil)")
            if firstConn {
                // 首次握手：补发本机片源与直链（publish 内部按「先 Set.file 再直链分片」顺序只发一次）。
                // 必须是本房间房主才补发，避免把上一个房间的旧片源发进当前房间
                if let res = state.result, isPublisher, isOwner {
                    publish(res)
                } else {
                    if isOwner {
                        client?.sendOwner(state.nickname)
                        if let dl = state.lastPublishedLink, dl.fresh(),
                           dl.fileId == state.result?.roomFileId {
                            sendDirectLink(dl)
                        }
                    }
                }
                if let pending = state.pendingRoomFileId.isEmpty ? nil : state.pendingRoomFileId {
                    followRemoteFile(pending, joinPreview: true)
                }
            } else {
                // 自动重连：不主动重发旧片源/旧直链，等 List/Set 带来房间当前片源；
                // 若房间已空，onRoomListWithoutFile 会在延迟后回退本机最新保存片源
                SyncplayClient.sdiag("reconnect: wait List/Set for room current file")
                // SyncHold：重连后播放器/网络都在恢复期，等稳定再参与纠偏（期间 setBy==nil 的
                // join 占位态已被 P0 拦截，不会 seek(0)）
            }
        }
    }

    func onUsers(_ users: [String]) {
        let first = !roomUsersKnown
        let old = lastUsers
        lastUsers = users
        roomUsersKnown = true
        state.users = users
        // 加入校验：房间里出现除自己以外的成员（房主/其他成员）→ 确认房间存在，取消超时取消加入
        if !joinVerifyRoom.isEmpty, joinVerifyRoom == state.currentRoom,
           users.contains(where: { !$0.isEmpty && $0 != state.nickname }) {
            SyncplayClient.sdiag("join verified room=\(joinVerifyRoom) users=\(users.count)")
            cancelJoinVerify()
        }
        // 对齐安卓 onRoomUsers：新成员加入时补发房间倍速与直链（Syncplay 不重放历史 Chat，
        // 后加入的成员否则永远收不到直链 → 找不到直链无法播放）。
        // 成员端兜底：已知房主不在新成员列表里 → 延迟确认仍不在线则按「房主已退出/房间解散」处理。
        // 房主闪断自动重连通常 1.5~4 秒回来，6 秒仍未回才解散；即使 DESTROY 广播丢失成员也能跟着退出。
        let curOwner = state.roomOwner
        cancelOwnerGoneChecks()
        if !state.currentRoom.isEmpty, !curOwner.isEmpty, curOwner != state.nickname, !users.contains(curOwner) {
            // 分级处理：20 秒先给轻提示但不解散，150 秒（2.5 分钟）仍不在线才真正解散。
            // 期间房主重连回到 List → onUsers 会 cancelOwnerGoneChecks() 取消两级定时器。
            // 既避免网络抖动误判，又不让成员在房主真退时无限僵住。
            let toastW = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let o = self.state.roomOwner
                guard !self.state.currentRoom.isEmpty, !o.isEmpty, o == curOwner,
                      o != self.state.nickname, !self.state.users.contains(o) else { return }
                self.state.toast("房主暂时离线，等待重连…")
            }
            ownerOfflineToastWork = toastW
            DispatchQueue.main.asyncAfter(deadline: .now() + 20.0, execute: toastW)

            let w = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let o = self.state.roomOwner
                guard !self.state.currentRoom.isEmpty, !o.isEmpty, o == curOwner,
                      o != self.state.nickname, !self.state.users.contains(o) else { return }
                // 4.1 房主离线等待语义（SyncWe 式）：不再解散房间/写销毁标记——那正是
                // 「房主网络抖 2.5 分钟 → 房间被误解散 → 房间码+口令永久进不去」的根因。
                // 改为：成员端暂停播放 + 常驻横幅「等待房主回来」，房主 State 一到即自动复播。
                SyncplayClient.sdiag("owner \(o) gone -> enter waiting (no dissolve)")
                self.enterOwnerWaiting()
            }
            ownerGoneWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 150.0, execute: w)
        } else if ownerWaiting, !curOwner.isEmpty, users.contains(curOwner) {
            // 房主回到成员列表：清等待态；播放由房主的 paused=false State 经现有链路自动复播
            exitOwnerWaiting()
        }
        let joined = users.filter { !old.contains($0) && $0 != state.nickname && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if !joined.isEmpty {
            let now = Date()
            for u in joined { recentJoinAt[u] = now }
            if recentJoinAt.count > 32 { recentJoinAt = recentJoinAt.filter { now.timeIntervalSince($0.value) < 60 } }
        }
        let hasOther = users.contains { $0 != state.nickname && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if (!first && !joined.isEmpty) || (first && hasOther) {
            guard !state.currentRoom.isEmpty else { return }
            // 稍等 0.2s 再补发：让新成员的客户端先处理完 Set.file/List（安卓跟随该 fileId 后才接收直链），
            // 同时仍落在安卓「跟随片源后等直链」的 600ms 窗口内。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self = self, self.state.connected else { return }
                // 房主先声明身份，新成员据此标记「房主」并只跟随房主片源
                if self.isOwner { self.client?.sendOwner(self.state.nickname) }
                self.client?.sendSpeed(self.state.userSpeed)
                // 只有房主给新成员补发直链；成员不广播直链
                if self.isOwner, let dl = self.state.lastPublishedLink, dl.fresh(),
                   dl.fileId == self.state.result?.roomFileId {
                    self.sendDirectLink(dl)
                }
                // 房主是新成员的进度基准：有新人加入时立即广播一次房主当前进度/暂停态，
                // 让新成员一进房就对齐到房主进度（而不是等房主下一次每秒心跳）。
                if self.isOwner { self.client?.reportState(false) }
            }
        }
    }

    func onChat(_ username: String, _ message: String) {
        // 兜底去重：服务器回显的自身消息（相同文案且 2s 内本机刚发过）直接丢弃
        let t = message.trimmingCharacters(in: .whitespaces)
        if username == state.nickname, t == lastLocalChatText,
           Date().timeIntervalSince(lastLocalChatAt) < 2.0 { return }
        state.chat.append(ChatMessage(user: username, text: message, mine: false))
        if state.chat.count > 200 { state.chat.removeFirst(state.chat.count - 200) }
    }

    func onRemoteSpeed(_ speed: Float) {
        state.userSpeed = speed
        appliedChaseRate = 0
        PlayerEngine.shared.setSpeed(speed)
    }

    func onRemoteDirectLink(_ rawJson: String) {
        // 夸克私有文件兜底（对齐安卓 MainActivity.onRemoteDirectLink）：成员无法各自解析夸克私有文件，
        // 只能靠房主下发；房主响应补发时若沿用首次发布的旧 sentAt（PC/旧版房主补发未刷新），
        // 超过 20 分钟 TTL 会被 fresh() 判过期整条丢弃，连带 onlineSubFileId / onlineSubKey 一起丢失
        // → 没填 Api-Key 的成员收不到房主下发的在线字幕。夸克 URL 自带 auth_key 时效，不该用协议层
        // sentAt 拒收：对「当前片源」的夸克直链归一化过期 sentAt 为当前时间，避免换源后迟到旧链覆盖新片源。
        var json = rawJson
        if rawJson.contains("\"sourceKind\":\"quark\""),
           let obj = try? JSONSerialization.jsonObject(with: Data(rawJson.utf8)) as? [String: Any],
           let sentAt = (obj["sentAt"] as? NSNumber)?.int64Value,
           Int64(Date().timeIntervalSince1970 * 1000) - sentAt > DirectLink.ttlMs,
           let fid = obj["fileId"] as? String,
           (state.result?.roomFileId ?? "").isEmpty || state.result?.roomFileId == fid {
            var m = obj
            m["sentAt"] = Int64(Date().timeIntervalSince1970 * 1000)
            if let data = try? JSONSerialization.data(withJSONObject: m),
               let s = String(data: data, encoding: .utf8) {
                json = s
                SyncplayClient.sdiag("OPENSUB/quark normalize stale sentAt=\(sentAt) fid=\(fid)")
            }
        }
        guard let d = json.data(using: .utf8) else { return }
        let dl: DirectLink
        do {
            dl = try JSONDecoder().decode(DirectLink.self, from: d)
        } catch {
            SyncplayClient.sdiag("onRemoteDirectLink decode failed: \(error) jsonHead=\(json.prefix(180))")
            return
        }
        // 房主下发的在线字幕：必须在 MkvSync.shouldAccept / fresh() 门禁「之前」提取并激活。
        // 同一片源仅补字幕时，房主补发直链的 sentAt 可能未递增或超 TTL，若放在门禁之后会被
        // 「dup-or-conflict ignored」/「stale」整条丢弃，连带 onlineSubFileId/onlineSubKey 一起丢失
        // → 安卓成员能收到在线字幕，iOS 成员却收不到。这里只针对「当前片源」（或本机尚无片源）激活，
        // 避免换源后迟到的旧链字幕覆盖新片源；已在播同一片源立即下载，否则存 pending 待 apply 后消费。
        var handledRemoteOnline = false
        if !isOwner && !dl.onlineSubFileId.isEmpty &&
            ((state.result?.roomFileId ?? "").isEmpty || state.result?.roomFileId == dl.fileId) {
            if state.result?.roomFileId == dl.fileId {
                SubtitleStore.shared.loadRemoteOnline(fileId: dl.onlineSubFileId, key: dl.onlineSubKey,
                    lang: dl.onlineSubLang, name: dl.onlineSubName)
                _ = consumeJoinPreview()
                handledRemoteOnline = true
            } else {
                pendingRemoteOnlineSub = dl
            }
        }
        // 仅对 MKV 启用一致性保障：重复文件判定 + 冲突（同 sentAt 不同元数据拒绝）
        let mkv = MkvSync.fromJson(json)
        if let m = mkv, m.isMkv {
            if !MkvSync.shouldAccept(prev: lastMkvInfo, incoming: m) {
                MkvSync.log(mkvState, mkvState, m, "dup-or-conflict ignored")
                return
            }
            let from = mkvState
            mkvState = .applied
            lastMkvInfo = m
            MkvSync.log(from, mkvState, m)
        }
        guard dl.fresh() else {
            SyncplayClient.sdiag("onRemoteDirectLink stale file=\(dl.fileId) sentAt=\(dl.sentAt)")
            // MKV 直链过期：请求房主补发（失败重试）
            if let m = mkv, m.isMkv { requestMkvRepublish(m.fileId) }
            return
        }
        // 仅补字幕的直链：已在上面激活，不重起播、不打断同步
        if handledRemoteOnline { return }
        // MKV 缺口检测（缺 fileName/fileFormat 字段或 fileId 不一致）：请求房主补发
        if let m = mkv, m.isMkv, (m.fileName.isEmpty || m.fileFormat.isEmpty), !isOwner {
            requestMkvRepublish(m.fileId)
        }
        SyncplayClient.sdiag("onRemoteDirectLink file=\(dl.fileId) pending=\(state.pendingRoomFileId) cur=\(state.result?.roomFileId ?? "") publisher=\(isPublisher)")
        // 先缓存（只保留 sentAt 更新的直链，避免晚到的旧片源直链覆盖新直链）。
        // 注意：安卓换源时「先发直链再发 Set.file」，直链到达瞬间 pending 还是旧片源，
        // 不能丢弃缓存，否则随后 Set.file 到达时找不到新片源直链只能重新解析。
        if state.directLink == nil || dl.sentAt >= (state.directLink?.sentAt ?? 0) {
            state.directLink = dl
        }
        if let m = mkv, m.isMkv {
            let from = mkvState
            mkvState = .converged
            MkvSync.log(from, mkvState, m)
        }
        let expected = state.pendingRoomFileId
        if !expected.isEmpty, !sameFileId(expected, dl.fileId) {
            SyncplayClient.sdiag("defer direct link until Set arrives (cached) expected=\(expected) got=\(dl.fileId)")
            return
        }
        if dl.fileId == state.pendingRoomFileId || dl.fileId == state.result?.roomFileId || sameFileId(state.result?.roomFileId ?? "", dl.fileId) || (!isPublisher && expected.isEmpty) {
            // 同一片源已应用过：只缓存直链，不再重复触发 apply（避免多路径 apply 风暴与进度被拉回）
            if dl.fileId == state.result?.roomFileId, appliedRemoteLinkFor == dl.fileId {
                // 但进房留下的「首次跟随」标记必须在这里消费掉，否则它会卡死上报与跟随（F1）
                _ = consumeJoinPreview()
                return
            }
            // 新加入房间的首次跟随（直链路径同样适用）：先暂停在房间当前进度，等用户点播放
            let pv = joinPreviewPending ? consumeJoinPreview() : false
            applyDirectLink(dl, previewPause: pv)
        }
    }

    func onRemoteFile(_ fileId: String, fromList: Bool) {
        if isPublisher && state.result?.roomFileId == fileId { return }
        // 刚换源(主动发布或跟随新片源)后 4 秒内：List 快照里可能还残留其他成员尚未刷新的旧片源，
        // 忽略这些旧片源；Set.file 广播（fromList=false）是成员主动切换，立即接受。
        if fromList, let cur = state.result?.roomFileId, cur != fileId,
           Date().timeIntervalSince(lastSourceSwitchAt) < 4.0, lastSourceSwitchFile == cur {
            SyncplayClient.sdiag("ignore stale list file during switch window file=\(fileId) cur=\(cur)")
            return
        }
        // F15：切 P 的 List 回灌保护。B 站不同 P 的 fileId 只差 cid，服务端 List（进房 / 重连 /
        // 成员数变化时重发）很容易把「上一次切换之前」的旧 cid 再送回来，而这种回灌与 4 秒窗口无关，
        // 一旦发生就会把刚发起的新 P 起播打断 → 表现就是「长时间播放后切 P 没反应、房主一直缓冲」。
        // 判据保守：只对同一 bvid、不同 cid、且本机当前片源正是刚才切过去的目标时忽略；
        // 用户真换 BV 或主动切回上一集都会刷新 lastSourceSwitchFile，不会被这条挡住。
        if fromList, let cur = state.result?.roomFileId, cur != fileId, lastSourceSwitchFile == cur {
            let a = RoomFileId.parse(cur), b = RoomFileId.parse(fileId)
            if !a.isQuark && !b.isQuark && !a.bvid.isEmpty && a.bvid == b.bvid {
                SyncplayClient.sdiag("ignore stale list page (same bvid, older cid) file=\(fileId) cur=\(cur)")
                return
            }
        }
        // joinPreview 只用于「进房首次跟随」（尚无片源）：中途的 Set/List 跟随不该重入预览态——
        // 否则每次房主重发直链都会把老成员重新摁进预览→对齐→autoplay，位置被反复重置
        let fresh = state.result == nil || state.waitingForSource
        followRemoteFile(fileId, fromList: fromList, joinPreview: fresh)
    }

    func onRoomListWithoutFile() {
        state.roomListWithoutFile = true
        state.pendingRoomFileId = ""
        // 房间当前没有任何在线片源：才回退到本房间上次保存的片源恢复播放（作为新发布者上报 Set.file）
        if !fallbackTried, !fallbackFileId.isEmpty {
            fallbackTried = true
            let token = fallbackToken
            let fb = fallbackFileId
            let fbPos = fallbackPosSec
            // 延迟 2.5s 再回退：房间其他成员可能只是网络闪断正在自动重连，
            // 若立刻用本机旧保存片源重新发布，会把房间里最新的片源覆盖回旧片源
            // （现象：房间改最新链接后苹果又变回创房链接，新用户也跟随旧链接）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self = self, self.fallbackToken == token,
                      self.state.pendingRoomFileId.isEmpty else {
                    SyncplayClient.sdiag("fallback restore cancelled (room source arrived)")
                    return
                }
                SyncplayClient.sdiag("room list empty -> restore local fallback file=\(fb) pos=\(fbPos)")
                self.joinPreviewPending = false
                if fbPos >= 0 { self.state.pendingRoomPos = fbPos }
                self.followRemoteFile(fb)
            }
            return
        }
        // 空房间等待提示：对同一房间去重，避免每轮 List 重复弹出；首页同步状态区也保留持久等待态
        if state.currentRoom.isEmpty || lastWaitToastRoom != state.currentRoom {
            lastWaitToastRoom = state.currentRoom
            state.toast("已加入房间，等待房主发布片源…")
        }
        state.syncStatus = "已加入，等待房主发布片源…"
    }

    func onRoomListState(_ position: Double, _ paused: Bool, _ fromOwner: Bool) {
        // 新成员以房主进度为基准：房主已知时直接用房主进度（fromOwner），不再和其他成员的
        // max 比较/混合；只有房主进度未知时才退回「房间最长进度」兜底。
        if fromOwner {
            joinHostTarget = position
            // 房主 List 快照进度同样记入房主进度基准（切 P 跟随时可早于首条 State 生效）
            recordOwnerState(position, paused: paused, messageAge: 0)
            state.pendingRoomPos = position
            state.pendingRoomPaused = paused
            if joinPreviewPending || previewPaused {
                joinPreviewTarget = position
            } else {
                joinPreviewTarget = max(joinPreviewTarget, position)
            }
            SyncplayClient.sdiag("roomList owner pos=\(position) paused=\(paused)")
            return
        }
        guard joinHostTarget < 0 else { return }
        state.pendingRoomPos = max(state.pendingRoomPos, position)
        state.pendingRoomPaused = paused
        joinPreviewTarget = max(joinPreviewTarget, position)
    }

    /// 成员=跟随房间（SyncWe 式权限模型，与安卓 173de31 对齐）：
    ///  · 位置纠偏/房主拖动(doSeek)只认 setBy==roomOwner；无主占位无视
    ///  · 暂停/复播标志跟随任意非自己回显的房间 playstate（任何成员都能暂停房间，不能只认房主 setBy）
    ///  · 暂停/复播瞬间若本机与房间位置差 >2~2.5s 先 seekWhenReady 对齐，避免恢复后长期错位
    ///  · 之前叠的切源窗口/sync-hold/风暴暂停/nosetby/接近豁免等守卫全部删除——
    ///    它们层层叠加互相打架，正是「同步失效」的根源
    func onGlobalState(_ position: Double, _ paused: Bool, _ doSeek: Bool, _ setBy: String?, _ messageAge: Double) {
        guard state.syncEnabled else { return }
        // ① 自己的回显忽略（服务器会把本机 State 原样广播回发送者）
        if let sb = setBy, sb == state.nickname { return }
        // ② 本机是房主：成员的「暂停/复播权限」保留（Syncplay 协议级）——
        //    只取成员的暂停标志，不取成员位置；位置≈0 的未起播占位暂停忽略。
        //    成员 A 暂停 → 房主暂停；成员 A 复播 → 房主复播。
        if state.roomOwner == state.nickname, let sb = setBy, sb != state.nickname {
            if paused != PlayerEngine.shared.pauseIntended, position > 0.5 {
                cancelAutoNext()
                PlayerEngine.shared.setPaused(paused)
                state.paused = paused
                globalPaused = paused
                SyncplayClient.sdiag("member \(sb) \(paused ? "paused" : "resumed") -> owner follows pause flag")
            }
            return
        }
        // ③ 本机是成员：房主未确立（刚进房/独立播放）时先不处理，等 OWNER 广播后自动开始跟随
        guard !state.roomOwner.isEmpty else { return }

        // ③-a 非房主来源的房间 playstate（例如其他成员 二桥 暂停/复播）：
        //   Syncplay 的 playstate 是「房间级」权威，任何成员暂停都会把房间置 paused=true（setBy=该成员）；
        //   旧实现直接 return 忽略 → 本机继续播并上报 paused=false，把服务端房间态顶回播放中，
        //   暂停方再发 paused=true……全房 paused 每 0.5s 乒乓（安卓日志实锤：二桥 paused@400.57 ↔ 三更 playing@406）。
        //   所以暂停/复播标志跟随任意非自己回显的来源；位置纠偏 / doSeek 仍只认房主，防止成员互拽进度。
        // 必须有明确成员来源（nil 占位状态保持忽略，不触发跟随）
        if let sb = setBy, sb != state.roomOwner {
            let rawT = position + (paused ? 0 : max(0, messageAge))
            let dur = PlayerEngine.shared.duration
            if dur.isFinite, dur > 1.0, rawT > dur + 0.8 {
                SyncplayClient.sdiag("ignore stale member state pos=\(String(format: "%.1f", rawT)) dur=\(String(format: "%.1f", dur))")
                return
            }
            let t = cappedRoomTarget(rawT)
            let now = Date()
            let localPos = reportPosition()
            if paused {
                if !PlayerEngine.shared.pauseIntended {
                    // 刚恢复：短窗口内忽略在途的 paused 状态，防暂停/启播乒乓
                    if now < resumeDebounceUntil {
                        SyncplayClient.sdiag("ignore paused flip (resume debounce) from=\(sb)")
                        return
                    }
                    // 暂停前偏差过大先对齐房间位置再停，避免恢复后差几秒
                    if t > 1.0, abs(localPos - t) > 2.5 {
                        PlayerEngine.shared.seekWhenReady(t)
                        state.posSec = t
                        stableUntil = now.addingTimeInterval(0.8)
                    }
                    cancelAutoNext()
                    PlayerEngine.shared.setPaused(true)
                    state.paused = true
                    globalPaused = true
                    pauseDebounceUntil = now.addingTimeInterval(1.2)
                    state.toast("\(sb) 暂停了播放")
                    SyncplayClient.sdiag("member \(sb) paused -> follow")
                }
                return
            }
            // 本机刚暂停：防抖窗口内忽略在途的 playing 状态（不恢复也不纠偏）
            if PlayerEngine.shared.pauseIntended && now < pauseDebounceUntil {
                SyncplayClient.sdiag("ignore playing flip (pause debounce) from=\(sb)")
                return
            }
            if PlayerEngine.shared.pauseIntended {
                PlayerEngine.shared.setPaused(false)
                state.paused = false
                resumeDebounceUntil = now.addingTimeInterval(1.0)
                if t > 1.0, abs(localPos - t) > 2.0 {
                    PlayerEngine.shared.seekWhenReady(t)
                    state.posSec = t
                    stableUntil = now.addingTimeInterval(0.8)
                }
                state.toast("继续播放")
                SyncplayClient.sdiag("member \(sb) resumed -> follow")
            }
            globalPaused = false
            return
        }
        // 无 setBy 的占位状态保持忽略（下方 recordOwnerState 只应由房主来源进入）
        guard setBy == state.roomOwner else { return }

        // 旧集越界状态丢弃（②）：切 P / 换源瞬间，房主上一集的末尾进度（如 274s）会晚到，
        // 若套到新集（203s）上就会 seek 越界顶到 EOF → 触发假「播完」→ 下次切源必整核重建 mpv。
        // 不再用 cappedRoomTarget 把它夹到片尾，而是整条丢弃（与安卓 ① 对齐）。
        let rawOwnerT = position + (paused ? 0 : max(0, messageAge))
        let curDur = PlayerEngine.shared.duration
        if curDur.isFinite, curDur > 1.0, rawOwnerT > curDur + 0.8 {
            SyncplayClient.sdiag("ignore stale owner state pos=\(String(format: "%.1f", rawOwnerT)) dur=\(String(format: "%.1f", curDur))")
            return
        }

        // 房主进度 = 唯一事实来源
        recordOwnerState(position, paused: paused, messageAge: messageAge)
        let localPos = reportPosition()
        let target = cappedRoomTarget(rawOwnerT)
        let now = Date()

        // 进房首次跟随的预览态：先对齐房主进度，房主在播则自动起播
        if previewLockActive(now: now) {
            if doSeek {
                joinHostTarget = target
                joinPreviewTarget = target
                state.pendingRoomPos = target
            } else {
                joinPreviewTarget = max(joinPreviewTarget, target)
                state.pendingRoomPos = max(state.pendingRoomPos, target)
            }
            hasSyncedRoomState = true
            firstGlobalApplied = true
            state.pendingRoomPaused = paused
            if previewPaused {
                let t = max(0, joinPreviewTarget)
                if abs(t - localPos) > 0.5 {
                    state.posSec = t
                    PlayerEngine.shared.seekWhenReady(t)
                }
                lastCorrectAt = now
                if !paused {
                    previewPaused = false
                    joinPreviewPending = false
                    joinPreviewTarget = -1
                    joinHostTarget = -1
                    state.paused = false
                    globalPaused = false
                    resumeDebounceUntil = now.addingTimeInterval(1.2)
                    lastLocalActionAt = Date()
                    PlayerEngine.shared.setPaused(false)
                    client?.reportState(false)
                    state.toast("已对齐房间进度，开始播放")
                    SyncplayClient.sdiag("preview autoplay after align pos=\(t) paused=\(paused)")
                } else {
                    state.paused = true
                    globalPaused = true
                    if !isOwner, now.timeIntervalSince(lastReqOwnerPlayAt) >= 2.5 {
                        lastReqOwnerPlayAt = now
                        client?.sendRequestOwnerPlay()
                        SyncplayClient.sdiag("preview request owner play pos=\(t)")
                    }
                }
            }
            return
        }

        hasSyncedRoomState = true
        firstGlobalApplied = true

        // 房主显式拖动：无条件立即跟随（穿透缓冲/操作保护）
        if doSeek {
            restoreChaseSpeed()
            PlayerEngine.shared.seekWhenReady(target)
            state.posSec = target
            lastCorrectAt = now
            stableUntil = now.addingTimeInterval(0.8)   // seek 稳定期：刚跳完不急着再次纠偏
            chaseFailCount = 0
            chaseMutedUntil = Date.distantPast
            if paused != PlayerEngine.shared.pauseIntended {
                PlayerEngine.shared.setPaused(paused)
                state.paused = paused
                globalPaused = paused
                if paused { pauseDebounceUntil = now.addingTimeInterval(1.2) }
                else { resumeDebounceUntil = now.addingTimeInterval(1.0) }
            }
            SyncplayClient.sdiag("owner seek -> follow target=\(String(format: "%.1f", target)) local=\(String(format: "%.1f", localPos))")
            return
        }

        // 房主暂停/复播：无条件跟随，且必须穿透缓冲保护——iDroid 上每次 seek 后缓冲 10s+，
        // 若被 isBuffering 挡住，房主暂停会被吞掉 → iOS 把暂停期间的内容播完才停（抢跑数秒），
        // 两边停在不同位置 =「进度条不同步」（sync_i.log 实锤：房主 327.4 暂停、iOS 播到 333.5）。
        // 暂停只镜像位置不 seek：房主 paused@0 也不会把成员拽回开头。
        // 判断用播放器真实暂停意图 pauseIntended（而非可能滞后的 globalPaused 镜像）。
        if paused {
            if !PlayerEngine.shared.pauseIntended {
                // 刚恢复：短窗口内忽略在途的 paused 状态，防暂停/启播乒乓（播两秒停两秒）
                if now < resumeDebounceUntil {
                    SyncplayClient.sdiag("ignore paused flip (resume debounce) from=\(setBy ?? "owner")")
                    return
                }
                // 暂停前若本机与房主位置差异过大（暂停命令被缓冲/延迟），先对齐再停，
                // 否则会停在和房主差几秒的位置，恢复后整段错位
                if target > 1.0, abs(localPos - target) > 2.5 {
                    PlayerEngine.shared.seekWhenReady(target)
                    state.posSec = target
                    stableUntil = now.addingTimeInterval(0.8)
                }
                PlayerEngine.shared.setPaused(true)
                state.paused = true
                pauseDebounceUntil = now.addingTimeInterval(1.2)
            }
            globalPaused = true
            if target > 0.5, abs(target - localPos) > 3.0 { state.posSec = target }
            return
        }
        // 本机刚暂停（防抖窗口内）：在途的 playing 状态整段忽略——既不恢复播放，也不做位置纠偏。
        // 旧实现靠 localPauseAck 布尔门控，但跟随暂停时也把它置真 → 下一条在途 playing 直接把本机翻回播放，
        // 形成「iOS paused ↔ 房主 playing」乒乓。改为时间防抖：窗口内忽略，窗口后若房间确实还在播则恢复。
        if PlayerEngine.shared.pauseIntended && now < pauseDebounceUntil {
            SyncplayClient.sdiag("ignore playing flip (pause debounce) from=\(setBy ?? "owner")")
            return
        }
        if PlayerEngine.shared.pauseIntended {
            PlayerEngine.shared.setPaused(false)
            state.paused = false
            resumeDebounceUntil = now.addingTimeInterval(1.0)
            // 恢复瞬间对齐：暂停期间双方进度可能错开，差 >2s 直接整跳；
            // 不能只靠后面的 0.95x 慢追（5s 差距要追 ~100s，安卓日志实锤恢复后一直领先 5s）
            if target > 1.0, abs(localPos - target) > 2.0 {
                PlayerEngine.shared.seekWhenReady(target)
                state.posSec = target
                stableUntil = now.addingTimeInterval(0.8)
            }
        }
        globalPaused = false
        // 本机缓冲/起播中：不做位置纠偏与倍速追赶（seek 会打断缓冲造成恶性循环）；
        // 暂停/复播命令已在上方穿透
        let bufferingNow = PlayerEngine.shared.isBuffering
        if wasBuffering && !bufferingNow {
            stableUntil = now.addingTimeInterval(1.2)   // 缓冲结束 → 1.2s 稳定期
        }
        wasBuffering = bufferingNow
        if bufferingNow { return }
        // 用户刚按过播放键：0.6s 内不纠偏，避免点播放瞬间被拉扯
        if now.timeIntervalSince(lastLocalActionAt) < 0.6 { return }
        // 追赶熔断中：暂停/复播已跟随，忽略进度纠偏
        if now < chaseMutedUntil {
            if abs(target - localPos) > 0.5 { state.posSec = target }
            return
        }
        // 缓冲结束/seek 后的稳定期：忽略进度纠偏
        if now < stableUntil {
            if abs(target - localPos) > 0.5 { state.posSec = target }
            return
        }

        // 位置纠偏（SyncWe 式两级）：小偏差用倍速微调（不打断播放），大偏差才整跳。
        // 向后整跳带 +4s 落点补偿：iDroid 上 seek+缓冲要 10s+，期间房主继续前进，
        // 照「房主当前位置」跳是移动靶永远追不平——这是「安卓播放快、iOS 一直落后」的根源。
        let diff = localPos - target
        let tol: Double = state.result?.isQuark == true ? 0.7 : 1.2
        if diff >= 5.0 {
            restoreChaseSpeed()
            PlayerEngine.shared.seekWhenReady(target)
            state.posSec = target
            lastCorrectAt = now
            noteCatchUpJump(now: now)
            SyncplayClient.sdiag("follow owner jump-back pos=\(String(format: "%.1f", target)) local=\(String(format: "%.1f", localPos))")
        } else if diff <= -8.0 {
            restoreChaseSpeed()
            // 落后追赶落点 +4s；clamp 到当前片源时长-1s（③），避免 +4s 越界直接 seek 到 EOF
            let dur = PlayerEngine.shared.duration
            var landAt = target + 4.0
            if dur.isFinite, dur > 1.0 { landAt = min(landAt, max(0, dur - 1.0)) }
            PlayerEngine.shared.seekWhenReady(landAt)
            state.posSec = landAt
            lastCorrectAt = now
            noteCatchUpJump(now: now)
            SyncplayClient.sdiag("follow owner jump-ahead pos=\(String(format: "%.1f", landAt)) local=\(String(format: "%.1f", localPos))")
        } else if diff <= -tol {
            setChaseRate(1.06)
        } else if diff >= tol {
            setChaseRate(0.95)
        } else {
            restoreChaseSpeed()
            if abs(diff) < 0.5 { chaseFailCount = 0 }
            if abs(target - localPos) <= 0.3 {
                state.posSec = target
            }
        }
    }

    /// 每次整跳后给 3s 稳定期；连续 3 次仍未稳定 → 熔断 45 秒（暂停/复播不受影响）。
    private func noteCatchUpJump(now: Date) {
        // 只统计「连续」追赶：两次整跳间隔超过 10s 说明已稳定过，重新计数
        if now.timeIntervalSince(lastCatchUpJumpAt) > 10 { chaseFailCount = 0 }
        lastCatchUpJumpAt = now
        stableUntil = now.addingTimeInterval(3.0)
        chaseFailCount += 1
        if chaseFailCount >= 3 {
            chaseFailCount = 0
            chaseMutedUntil = now.addingTimeInterval(45)
            restoreChaseSpeed()
            SyncplayClient.sdiag("catch-up muted 45s after 3 unstable jumps")
            state.toast("连续 3 次追赶不稳定，暂停自动追赶 45 秒")
        }
    }

    /// 纠偏倍速微调：只在倍率变化时写播放器；恢复时回到用户设定的倍速。
    /// appliedChaseRate == 0 表示当前处于用户倍速（未在追赶）。
    private func setChaseRate(_ factor: Double) {
        let r = state.userSpeed * Float(factor)
        if abs(appliedChaseRate - r) > 0.001 {
            appliedChaseRate = r
            PlayerEngine.shared.setSpeed(r)
        }
    }

    private func restoreChaseSpeed() {
        if appliedChaseRate != 0 {
            appliedChaseRate = 0
            PlayerEngine.shared.setSpeed(Float(state.userSpeed))
        }
    }


    /// 本机上报进度：以 VLC 的真实播放位置为准，不再取界面镜像 state.posSec。
    /// 界面镜像天生会滞后/冻结（控件 4.5s 自动隐藏会卸载 Slider 子树、拖动标志可能等不到
    /// 抬手回调、切主题时 .id(themeRevision) 整树重建把 @State 归零）。而 handleState 每收到
    /// 一条房间状态就用本函数回一条 playstate —— 假位置会被反复广播，污染全局进度，
    /// 表现为「iOS 上报的位置根本不是它在放的位置」，安卓/苹果互相往回撤。
    private func reportPosition() -> Double {
        let p = PlayerEngine.shared.position
        return p.isFinite && p >= 0 ? p : state.posSec
    }

    /// 房间位置经 messageAge 补偿后可能越过片尾（现场实锤 202.989+补偿→203.403 直接 seek 到 EOF），
    /// 使成员先于房主进入片尾处理流程。上限压到 duration-1.0（③），避免补偿/追赶落点顶到 EOF。
    /// 注意：远超时长的旧集状态（> duration+0.8）已在 onGlobalState 里整条丢弃，不会走到这里被夹到片尾。
    private func cappedRoomTarget(_ raw: Double) -> Double {
        let dur = PlayerEngine.shared.duration
        if dur.isFinite, dur > 1.0 {
            return min(max(0, raw), max(0, dur - 1.0))
        }
        return max(0, raw)
    }

    func getLocalState() -> (position: Double, paused: Bool, doSeek: Bool)? {
        guard state.result != nil || state.waitingForSource else { return nil }
        // 等待房主片源/直链期间本机没有可上报的真实播放位置：不上报 playstate，只发 ping 保活
        if state.waitingForSource { return nil }
        // 预览暂停等待用户点播放：不上报任何 playstate，避免把房间其他人的播放暂停或进度拉回
        // （带兜底到期，见 previewLockActive / F1）
        if previewLockActive() { return nil }
        // 进房对齐房间状态前不上报本机旧进度（最多等 2.5s），避免把房间正在播放的进度覆盖成上次退出的位置
        if !hasSyncedRoomState && Date().timeIntervalSince(connectAt) < 2.5 {
            return nil
        }
        // 上报的 paused 一律取播放器真实暂停意图 pauseIntended，而不是 UI 镜像 state.paused：
        // 拖动 seek 进 buffering 时 onStateChange 不回调，state.paused 会滞留拖动前的旧值；
        // 一旦被房间 paused@0 占位态掐停一次又恢复播放，state.paused 与真实播放态可能脱节，
        // 缓冲期持续上报过期的 paused=true 会把安卓掐停并陷入「暂停回声」永不复播（对齐安卓
        // localStateForSync 用 mpv pause 标志而非 UI 状态）。
        let paused = PlayerEngine.shared.pauseIntended
        // 本地拖动 seek 进行中：上报目标位置，但 doSeek 必须恒为 false！
        // doSeek 只在用户操作瞬间由 reportState(true) 显式发一次；若这里返回 true，
        // 每收到一条房间 State 回显、以及每秒心跳都会带 doSeek=true 再次广播，
        // 安卓端会把它当成持续拖动指令疯狂 seek（进度条乱跳、无法播放）。
        if let t = PlayerEngine.shared.seekingTarget {
            return (t, paused, false)
        }
        // 暂停是明确指令，必须穿透缓冲保护：夸克走本机中继 HLS，player.state 会长时间
        // 在 buffering/playing 之间抖动。原实现在这里直接 return nil → 本机点暂停既广播不出去、
        // 每秒心跳也不带 playstate，安卓端看不到 iOS 的暂停，表现就是「暂停无法互相同步」。
        if paused {
            // 只报播放器真实位置：不能用 max(真实位置, state.posSec) —— 镜像会被房主状态推到前面，
            // 造成「本机画面还停在 A，却上报 paused@B」，房主 CORR 判位置在走→丢弃暂停，或复位后跳变。
            let p = reportPosition()
            // P0 上报卫生：本机还没有有效位置（0/近 0）时，退回已见过的最长房间进度（房主基准）；
            // 连基准都没有就只发 ping（return nil），绝不报 0 把全房进度拖到 0。
            if p > 0.5 { return (p, true, false) }
            if state.pendingRoomPos > 0.5 { return (state.pendingRoomPos, true, false) }
            return nil
        }
        // 本机缓冲/起播中：保留「不回拉房间进度」保护，但恢复（明确播放 intent）必须穿透缓冲，
        // 与上面暂停分支（1812 行）对称。夸克 v2/play 转码单文件 MP4 seek 后会长时间 buffering、
        // 反复重建 mpv 实例，若这里对恢复也 return nil，本机点恢复的 paused=false 发不出去，
        // 房间残留的 paused=true 在防抖窗口过后又被 onGlobalState 顶回暂停 →「点恢复复播不了 / 播一下又停」。
        // 用 max(真实位置, 房间基准) 上报，既不把其他成员往回拉，也绝不报 0 拖垮全房进度。
        if PlayerEngine.shared.isBuffering {
            if !paused, state.result != nil {
                let p = max(reportPosition(), state.posSec)
                if p > 0.5 { return (p, false, false) }
                if state.pendingRoomPos > 0.5 { return (state.pendingRoomPos, false, false) }
            }
            return nil
        }
        if PlayerEngine.shared.hasStarted || PlayerEngine.shared.isPlaying {
            let p = reportPosition()
            if p > 0.5 { return (p, paused, false) }
            if state.pendingRoomPos > 0.5 { return (state.pendingRoomPos, paused, false) }
            return nil
        }
        // 起播缓冲期：本机明确处于播放 intent 时上报期望状态，避免房间一直停留在 paused@0、
        // 反复下发暂停把刚点播放的 VLC 掐死（对齐安卓 applyResult 后 reportLocal(false)）。
        // P0 上报卫生：绝不上报 0/近 0（会被服务端 min() 当成全房基准），没有有效位置就只发 ping。
        if !paused && state.result != nil {
            let p = max(reportPosition(), state.posSec)
            if p > 0.5 { return (p, false, false) }
            if state.pendingRoomPos > 0.5 { return (state.pendingRoomPos, false, false) }
            return nil
        }
        return nil
    }

    // MARK: 跟随片源

    func followRemoteFile(_ fileId: String, fromList: Bool = false, joinPreview: Bool = false) {
        // 片源切换保护窗口：List 残留旧片源忽略；主动 Set.file / 进房恢复等入口允许
        if fromList, let cur = state.result?.roomFileId, cur != fileId,
           Date().timeIntervalSince(lastSourceSwitchAt) < 4.0, lastSourceSwitchFile == cur {
            SyncplayClient.sdiag("ignore stale follow(list) during switch window file=\(fileId) cur=\(cur)")
            return
        }
        // onConnection 与 onRemoteFile 常对同一 fileId 连续触发；2s 内重复跟随同一片源
        // 会各自发起一次 BiliParser.parse → apply → play，制造起播风暴。
        // 旧实现在这里带 `state.result?.roomFileId == fileId` 条件：首次 parse 尚未返回时 result 还是 nil，
        // 去重直接失效 → 进房 4 路并发（List/Set/onConnection/直链）各自 apply，预览暂停与自动启播互相打架。
        // 现改为：同 fileId 2s 内只允许一次跟随 + 解析在途期间（8s）再来直接合并。
        let now = Date()
        if fileId == lastFollowedFileId, now.timeIntervalSince(lastFollowedAt) < 2.0 {
            SyncplayClient.sdiag("ignore duplicate follow file=\(fileId)")
            return
        }
        if fileId == followInFlightFileId, now.timeIntervalSince(followInFlightAt) < 8.0 {
            SyncplayClient.sdiag("ignore duplicate follow (in-flight) file=\(fileId)")
            return
        }
        lastFollowedFileId = fileId
        lastFollowedAt = now
        state.pendingRoomFileId = fileId
        state.roomListWithoutFile = false
        isPublisher = false
        firstGlobalApplied = false

        if fileId.hasPrefix("quark|") {
            let fid = String(fileId.dropFirst("quark|".count))
            let cookie = state.quarkCookie
            // 成员先用缓存的房主直链
            if let dl = state.directLink, dl.fileId == fileId, dl.fresh() {
                let pv = joinPreview && consumeJoinPreview()
                applyDirectLink(dl, previewPause: pv)
                return
            }
            // 房主本机有登录 Cookie：短暂等房主直链，等不到自取链发布
            if QuarkParser.hasLoginFields(cookie) && !fid.isEmpty {
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, self.state.pendingRoomFileId == fileId,
                          self.state.directLink?.fileId != fileId else { return }
                    self.restoreQuarkAsPublisher(fileId: fileId, resumeMs: 0)
                }
                followWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
            } else {
                state.waitingForSource = true
                state.showingPlayer = true
                state.toast("等待房主下发夸克播放链接…")
            }
            return
        }

        // B 站片源：优先用缓存直链，否则本机解析（fileId = bili|bvid|cid，需拆出 bvid/cid）
        if let dl = state.directLink, dl.fileId == fileId, dl.fresh() {
            let pv = joinPreview && consumeJoinPreview()
            applyDirectLink(dl, previewPause: pv)
            // 只有房主补发缓存直链（成员不广播直链）
            if isOwner { sendDirectLink(dl) }
            return
        }
        let parsed = RoomFileId.parse(fileId)
        guard !parsed.bvid.isEmpty else { return }
        // 先决定是否走预览暂停（在后台线程前消费，避免并发重复消费）。
        // pending 必须无条件消费：只在 joinPreview=true 时消费会让它在别的路径上永久残留（F1）
        let pendingAtEntry = consumeJoinPreview()
        let usePreview = joinPreview ? (pendingAtEntry || previewPaused) : previewPaused
        followInFlightFileId = fileId
        followInFlightAt = now
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let maxQn = BiliQuality.maxQn(loggedIn: self.state.isLoggedIn, isVip: self.state.isVip)
                var res: BiliResult
                // 本机已有同视频的完整 pages 时直接用 cid 定位分P并只请求 playurl（不重复请求 view 接口，切P更稳更快）
                if let old = self.state.result, old.bvid == parsed.bvid, !old.pages.isEmpty,
                   let hit = old.pages.first(where: { $0.cid == parsed.cid }), parsed.cid > 0 {
                    res = try BiliParser.parsePage(bvid: parsed.bvid, page: hit, pages: old.pages,
                                                   title: old.title, cover: old.cover, owner: old.owner,
                                                   qn: self.state.currentQn, cookie: self.state.biliCookie,
                                                   maxAllowedQn: maxQn)
                } else {
                    res = try BiliParser.parse(parsed.bvid, pageIndex: 1, qn: self.state.currentQn,
                                               cookie: self.state.biliCookie, maxAllowedQn: maxQn)
                    // 对齐安卓 loadRemoteSource：若房主给的是具体 cid 且不是第 1 P，定位到对应分 P
                    if parsed.cid > 0, parsed.cid != res.cid,
                       let hit = res.pages.first(where: { $0.cid == parsed.cid }), hit.page != 1 {
                        res = try BiliParser.parsePage(bvid: parsed.bvid, page: hit, pages: res.pages,
                                                       title: res.title, cover: res.cover, owner: res.owner,
                                                       qn: self.state.currentQn, cookie: self.state.biliCookie,
                                                       maxAllowedQn: maxQn)
                    }
                }
                DispatchQueue.main.async {
                    if self.followInFlightFileId == fileId { self.followInFlightFileId = "" }
                    // 直链路径可能已抢先应用同一片源（进房多路并发）：不再重复 apply，只消费预览标记
                    if self.state.result?.roomFileId == res.roomFileId,
                       self.appliedRemoteLinkFor == res.roomFileId {
                        _ = self.consumeJoinPreview()
                        SyncplayClient.sdiag("follow parse done but direct link already applied file=\(res.roomFileId)")
                        return
                    }
                    // 房主制：只有房主（或建房者）才回广播 Set.file / 直链；成员跟随房主片源只本地
                    // adoptFile，绝不把跟随到的片源再广播回房间（否则成员越权改房间片源、顶掉房主直链）。
                    // 新成员直链由房主 onUsers 补发，无需成员自行广播。
                    if self.isOwner {
                        self.client?.ensureFile(res.roomFileId, durationSec: Double(res.durationSec))
                    } else {
                        self.client?.adoptFile(res.roomFileId, durationSec: Double(res.durationSec))
                    }
                    self.markSourceSwitched(res.roomFileId)
                    let pv = usePreview
                    // 切 P / 换源跟随（本机已有片源在播、非预览态）：起播只认房主进度；
                    // 进房首次跟随（state.result 为 nil 或预览态）走原路径，不影响进房对齐。
                    let isPartSwitch = self.state.result != nil && !pv
                    self.apply(res, autoPlay: !pv, startPos: self.preferredStartPos(fileId: res.roomFileId, isPartSwitch: isPartSwitch),
                               previewPause: pv)
                    if self.isOwner { self.shareResolvedLink(res) }
                }
            } catch {
                DispatchQueue.main.async {
                    if self.followInFlightFileId == fileId { self.followInFlightFileId = "" }
                    self.state.toast("跟随片源失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// 房主重进夸克房间：本机有登录 Cookie 时自取会员 HLS 并以发布者身份重新发布
    func restoreQuarkAsPublisher(fileId: String, resumeMs: Int64) {
        // 只有房主才能自取链并以发布者身份重新发布；成员带夸克 Cookie 也不得抢发布权
        guard isOwner else {
            state.waitingForSource = true
            state.showingPlayer = true
            state.toast("等待房主下发夸克播放链接…")
            return
        }
        let fid = String(fileId.dropFirst("quark|".count))
        let cookie = state.quarkCookie
        guard QuarkParser.hasLoginFields(cookie), !fid.isEmpty else {
            state.waitingForSource = true
            state.showingPlayer = true
            state.toast("等待房主下发夸克播放链接…")
            return
        }
        state.toast("正在用本机夸克账号重新取链…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let link = try QuarkParser.getDownloadUrl(cookie, fid: fid)
                // 整季分 P 恢复：重进房间/空房回退时按本机保存的分 P 映射还原完整 pages 与 currentP，
                // 否则恢复后 pages 只剩单集 → 换 P 面板只展示第一 P。
                let series = LocalStore.shared.quarkSeries(videoFid: fid)
                var pages: [BiliPage] = [BiliPage(cid: 0, page: 1, part: "夸克视频", duration: link.durationSec)]
                var curP = 1
                var title = "夸克视频"
                var subFid = ""
                var subName = ""
                if let s = series, s.parts.count >= 2 {
                    pages = s.parts.enumerated().map {
                        BiliPage(cid: Int64($0.offset + 1), page: $0.offset + 1, part: $0.element.name, duration: 0)
                    }
                    if let idx = s.parts.firstIndex(where: { $0.fid == fid }) {
                        curP = idx + 1
                        subFid = s.parts[idx].subFid
                        subName = s.parts[idx].subName
                    }
                    if !s.dirName.isEmpty { title = s.dirName }
                }
                var res = BiliResult(
                    bvid: fileId, cid: 0, title: title, pages: pages,
                    playUrl: link.url, videoUrl: nil, audioUrl: nil, isDash: false, quality: 0, acceptQuality: [0],
                    durationSec: link.durationSec, sourceKind: "quark", sourceFid: fid,
                    httpCookie: link.cookie.isEmpty ? cookie : link.cookie,
                    httpReferrer: QuarkParser.referer, httpUserAgent: QuarkParser.ua,
                    subFid: subFid, subName: subName,
                    quarkResolution: link.resolution
                )
                res.currentP = curP
                DispatchQueue.main.async {
                    self.state.toast("已用本机夸克账号恢复播放，并重新下发链接给房间成员")
                    self.apply(res, autoPlay: true, startPos: Double(resumeMs) / 1000.0)
                    self.publish(res)
                }
            } catch {
                DispatchQueue.main.async {
                    self.state.toast("本机夸克取链失败，等待房主下发链接…")
                    self.state.waitingForSource = true
                    self.state.showingPlayer = true
                }
            }
        }
    }

    private func applyDirectLink(_ dl: DirectLink, previewPause: Bool = false) {
        if state.result?.roomFileId == dl.fileId && isPublisher { return }
        // 跟随房主/成员直链后回广播 Set.file，服务端用户表收敛到新片源（换源不被旧片源否决）；
        // 并记住当前片源直链，后续新成员加入补发时用当前片源直链而不是上一个片源的旧直链。
        // 房主制：只有房主才回广播 Set.file 并记录「本机发布的直链」；
        // 成员只缓存直链（state.directLink）并本地 adoptFile，绝不广播 Set.file / 直链。
        state.directLink = dl
        if isOwner { state.lastPublishedLink = dl }
        markSourceSwitched(dl.fileId)
        if isOwner {
            client?.ensureFile(dl.fileId, durationSec: Double(dl.durationSec))
        } else {
            client?.adoptFile(dl.fileId, durationSec: Double(dl.durationSec))
        }
        let parsed = RoomFileId.parse(dl.fileId)
        // BiliResult.bvid 保持纯 BV 号（弹幕/切P/画质重载依赖它），夸克则维持 quark|fid
        let resBvid = parsed.isQuark ? dl.fileId : parsed.bvid
        // 分P元数据：优先用房主直链里带的完整 pages；没有则沿用本机同视频已解析的 pages；
        // 夸克再退回本机保存的整季分 P 映射（restore/直链缺 pages 时不至于退化成单 P）。
        let sameVideoOld: BiliResult? = {
            guard let cur = state.result else { return nil }
            if parsed.isQuark { return (cur.isQuark && cur.sourceFid == parsed.fid) ? cur : nil }
            return cur.bvid == parsed.bvid ? cur : nil
        }()
        // 成员端画质：直链 quality 可能是旧版房主写死的 64（PC 端曾固定 720P），
        // 优先从直链 resolution 名称解析真实档位（如 "1080P 高清"/"4K 超清"），再退回 quality / 旧片源同视频档位。
        // 修的是「画质按钮显示不准确、无法反映真实画质」。
        let linkQn: Int = {
            if parsed.isQuark { return 0 }
            if let p = BiliQuality.parse(dl.resolution) { return p }
            if dl.quality > 0 { return dl.quality }
            return sameVideoOld?.quality ?? 0
        }()
        if linkQn > 0 { state.currentQn = linkQn }
        let pages: [BiliPage] = {
            if let p = dl.pages, !p.isEmpty { return p }
            if let old = sameVideoOld, !old.pages.isEmpty { return old.pages }
            if parsed.isQuark, let s = LocalStore.shared.quarkSeries(videoFid: parsed.fid), s.parts.count >= 2 {
                return s.parts.enumerated().map {
                    BiliPage(cid: Int64($0.offset + 1), page: $0.offset + 1, part: $0.element.name, duration: 0)
                }
            }
            return [BiliPage(cid: parsed.cid, page: 1, part: dl.title, duration: dl.durationSec)]
        }()
        // 当前 P：夸克按直链 page（fileId 无集号，这是唯一来源）；B 站按 fileId 里的 cid 定位
        let hitPage: Int = {
            if parsed.isQuark {
                let want = max(1, dl.page)
                if pages.contains(where: { $0.page == want }) { return want }
                if let p = pages.first(where: { $0.cid == Int64(want) }) { return p.page }
                return 1
            }
            if let p = pages.first(where: { $0.cid == parsed.cid }) { return p.page }
            return min(max(1, dl.page), max(1, pages.count))
        }()
        var res = BiliResult(
            bvid: resBvid, cid: parsed.cid, title: dl.title.isEmpty ? "房间片源" : dl.title,
            pages: pages,
            playUrl: dl.playUrl, videoUrl: dl.videoUrl.isEmpty ? nil : dl.videoUrl,
            audioUrl: dl.audioUrl.isEmpty ? nil : dl.audioUrl, isDash: dl.isDash,
            quality: linkQn > 0 ? linkQn : dl.quality,
            acceptQuality: [linkQn > 0 ? linkQn : dl.quality],
            cover: dl.cover.isEmpty ? (sameVideoOld?.cover ?? "")
                                   : (dl.cover.hasPrefix("//") ? "https:" + dl.cover : dl.cover),
            owner: sameVideoOld?.owner ?? "",
            durationSec: dl.durationSec,
            sourceKind: dl.sourceKind, sourceFid: parsed.fid,
            httpCookie: dl.cookie, httpReferrer: dl.referrer, httpUserAgent: dl.userAgent,
            subFid: dl.subFid, subName: dl.subName,
            // 合集选集随直链还原：成员端选集面板才能展示 ugc_season 选集（无合集时为空）
            seasonTitle: dl.seasonTitle,
            seasonEpisodes: dl.seasonEpisodes ?? [],
            seasonIndex: dl.seasonIndex
        )
        res.currentP = hitPage
        // 成员端夸克画质：直链 resolution 是房主命中的转码档，回填到 BiliResult 供画质面板/顶栏高亮
        if parsed.isQuark && !dl.resolution.isEmpty { res.quarkResolution = dl.resolution }
        appliedRemoteLinkFor = dl.fileId
        // 已处于新用户预览暂停态时，后续重复跟随同一片源不得把预览状态清掉变成自动播放
        let pv = previewPause || previewPaused
        // 切 P / 换源跟随（本机已有片源在播、非预览态）：起播只认房主进度；
        // 进房首次跟随（state.result 为 nil 或预览态）走原 preferredStartPos，不影响进房对齐。
        let isPartSwitch = state.result != nil && !pv
        apply(res, autoPlay: !pv, startPos: preferredStartPos(fileId: dl.fileId, isPartSwitch: isPartSwitch),
              previewPause: pv)
        // 若房主直链同时带了在线字幕（如成员晚进房），等 apply 的子幕初始化跑完后再激活，避免被 clear 覆盖
        if let pending = pendingRemoteOnlineSub, pending.fileId == dl.fileId, !pending.onlineSubFileId.isEmpty {
            pendingRemoteOnlineSub = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                SubtitleStore.shared.loadRemoteOnline(fileId: pending.onlineSubFileId, key: pending.onlineSubKey,
                    lang: pending.onlineSubLang, name: pending.onlineSubName)
            }
        }
    }

    /// 应用到播放器（VLC）
    func apply(_ res: BiliResult, autoPlay: Bool, startPos: Double = 0, previewPause: Bool = false) {
        cancelAutoNext()
        // AVPlayer 内核：B 站 DASH 是视频/音频分离双流，AVPlayer 无法合流（mpv 用 audio-file、VLC 用 input-slave）。
        // 改请求 mp4 合流（durl）直链（画质上限约 1080P）；解析失败维持原样交给内核兜底。
        var res = res
        if PlayerEngine.shared.engineKind == .avplayer, res.isDash, res.audioUrl != nil,
           let muxed = try? BiliParser.parseMuxed(res.bvid, res.cid, res.title, res.pages,
                                                  res.quality, res.httpCookie, res.cover,
                                                  res.owner, res.durationSec) {
            SyncplayClient.sdiag("AV engine: DASH -> muxed durl mp4 q=\(muxed.quality)")
            var fixed = muxed
            // 回填分 P 元数据：parseMuxed 新建的结果 currentP 回默认 1，不补会让分P/弹幕档案错位
            fixed.currentP = res.currentP
            fixed.pages = res.pages
            res = fixed
        }
        let url = res.isDash ? (res.videoUrl ?? res.playUrl) : res.playUrl
        // 幂等保护：多路径短时间内对同一片源的重复 apply 不再重建 VLC、不重置进度。
        // 仅当播放器被暂停/停住而期望自动播放时才触发恢复（含看门狗重建），避免「暂停后再点播放罢工」。
        let mkey = PlayerEngine.shared.mediaKey(url)
        let now = Date()
        let pe = PlayerEngine.shared
        let sameSource = res.roomFileId == lastAppliedFileId && mkey == lastAppliedMediaKey
        SyncplayClient.sdiag("apply file=\(res.roomFileId) start=\(startPos) auto=\(autoPlay) same=\(sameSource) active=\(pe.isActive) susp=\(pe.isSuspended) pos=\(state.posSec)")
        if sameSource, now.timeIntervalSince(lastAppliedAt) < 5.0, !pe.isSuspended {
            state.result = res
            state.waitingForSource = false
            state.showingPlayer = true
            if !res.isQuark { loadDanmaku(res) }
            if pe.isActive {
                if previewPause {
                    if state.paused || pe.pauseIntended {
                        previewPaused = true; joinPreviewPending = false
                        state.paused = true; pe.setPaused(true)
                    } else {
                        // 已开播后迟到的预览标记不得把正在播放的画面掐停（进房多路并发时的「播两秒停两秒」）
                        joinPreviewPending = false; joinHostTarget = -1
                        SyncplayClient.sdiag("ignore late previewPause on playing source file=\(res.roomFileId)")
                    }
                } else if !state.paused {
                    // 已在播且本次是正常起播（非预览）：确保退出进房预览态
                    joinPreviewPending = false; joinHostTarget = -1
                }
                return
            }
            if autoPlay {
                let target = max(0, startPos)
                state.posSec = target
                state.paused = false
                joinPreviewPending = false
                joinHostTarget = -1
                globalPaused = false
                lastLocalActionAt = Date()
                pe.setPaused(false)
                if target > 1.0 { pe.seekWhenReady(target) }
            }
            return
        }
        lastAppliedFileId = res.roomFileId
        lastAppliedMediaKey = mkey
        lastAppliedAt = now
        state.result = res
        state.waitingForSource = false
        state.showingPlayer = true
        // 同一片源正在播放中重复 apply 时，保留当前播放位置，避免播放中途被拉回；
        // 进房/恢复场景（播放器未在播）则严格使用房间进度（无房间进度时从 0 开始，等第一条 State 对齐）
        var safeStart = max(0, startPos)
        if sameSource, safeStart <= 1.0, state.posSec > 1.0, pe.isActive { safeStart = state.posSec }
        // 越界位置无效（换源瞬间拿到旧片源进度）→ B 站直接归零，等房间新 State 对齐。
        // 但夸克不能这么做：QuarkParser 拿不到 duration 时给的是 0，拿到的是元数据时长
        // （与 m3u8 实际分片总时长常有出入），用它判断越界会把房间进度硬刷成 0
        // —— 这就是「夸克片源同步只能同步到开头」的直接成因。
        // 同一片源时优先采信播放器已报出的真实时长；仍越界也只收到片尾前 5s，不丢进度。
        let effDur = (res.isQuark && sameSource) ? max(res.durationSec, Int(state.durationSec)) : res.durationSec
        if effDur > 0, safeStart >= Double(effDur) - 1.0 {
            safeStart = res.isQuark ? max(0, Double(effDur) - 5.0) : 0
        }
        state.posSec = safeStart
        lastApplyStart = safeStart
        previewPaused = previewPause
        if previewPause {
            joinPreviewPending = false
            if safeStart > 0.5 { joinPreviewTarget = max(joinPreviewTarget, safeStart) }
        } else {
            // 正常起播（房主自己解析/切 P、成员点播放等）退出「进房预览」状态，
            // 否则 joinPreviewPending 残留会让 getLocalState 永远返回 nil → 本机不再上报进度。
            joinPreviewPending = false
            joinHostTarget = -1
        }
        // 持久化房间最新片源：即使 App 被杀/没走 onDisappear，下次进房回退用的也是最新片源而不是创房旧片源；
        // 同时更新「我的房间」标题并通知首页刷新（不进房间/不重进播放页也立刻显示新片源）
        if !state.currentRoom.isEmpty {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            LocalStore.shared.setRoomSource(state.currentRoom, bvid: res.roomFileId,
                                            page: res.currentP, title: res.title,
                                            posMs: Int64(safeStart * 1000),
                                            durMs: Int64(res.durationSec * 1000))
            LocalStore.shared.upsertRoom(LocalStore.RoomEntry(
                code: state.currentRoom, title: res.title, bvid: res.roomFileId,
                page: res.currentP, ts: nowMs,
                posMs: Int64(safeStart * 1000), durMs: Int64(res.durationSec * 1000)))
            LocalStore.shared.addJoinedRoom(state.currentRoom, title: res.title)
            NotificationCenter.default.post(name: .bilisyncRoomChanged, object: nil)
        }
        // 写入播放历史（最新在前）：播放器下方历史条与首页历史都从这里刷新
        if !res.isQuark, !res.bvid.isEmpty {
            LocalStore.shared.addHistory(LocalStore.HistoryEntry(
                bvid: res.bvid, title: res.title, cover: res.normalizedCover,
                owner: res.owner, durationSec: res.durationSec,
                ts: Int64(Date().timeIntervalSince1970 * 1000),
                room: state.currentRoom))
        }
        // 夸克直链常不带 duration（QuarkParser 返回 0）。此时绝不能用 0 覆盖播放器已经报出的时长：
        // durationSec=0 会让进度条量程退化成 0...1、seekTo 把任何目标夹到 1 秒，直接表现为「只能从头同步」
        if res.durationSec > 0 || !res.isQuark { state.durationSec = Double(res.durationSec) }
        state.paused = !autoPlay || previewPause
        globalPaused = !autoPlay || previewPause
        firstGlobalApplied = false
        lastLocalActionAt = Date()  // 起播保护窗口：避免开局瞬间房间 paused@0 把起播掐停
        guard !url.isEmpty else { return }
        PlayerEngine.shared.play(url: url, audioUrl: res.isDash ? res.audioUrl : nil,
                                  startSec: safeStart, paused: (!autoPlay || previewPause), speed: state.userSpeed,
                                  cookie: res.httpCookie, referrer: res.httpReferrer,
                                  userAgent: res.httpUserAgent, softOnly: state.hwdecSoftOnly,
                                  isQuark: res.isQuark)
        // SyncHold：换源/重建播放器后等首帧稳定再参与纠偏与上报（未就绪期间 getLocalState 的
        // 上报卫生会拦掉 0 位置，这里再拦掉纠偏窗口，双保险）
        // 登记切源窗口起点：房主本机换 P / 换源也要登记，applyGlobalState 的 8s 旧集状态保护才生效
        markOwnerSourceSwitch()
        // 切视频（含夸克/无弹幕片源）一律先清空上一部视频的弹幕，避免旧弹幕残留无法关闭
        DanmakuStore.shared.clear()
        if res.isQuark {
            // 夸克片源：按文件名自动匹配弹幕（两级择优：B站+自建 → 爱奇艺/腾讯/人人兜底）
            autoMatchDanmaku(res)
        } else {
            loadDanmaku(res)
        }
        // 起播即主动上报一次播放态，让房间全局状态从 paused@0 切到「播放中」，避免成员被拉停
        if autoPlay { reportLocalState(true) }
    }

    /// B站片源：按 cid 拉弹幕，再做屏蔽词 + 繁简转换后处理
    func loadDanmaku(_ res: BiliResult) {
        // cid 缺失（成员跟随 DirectLink 构造的片源常见）→ 回退按片名自动匹配，不再静默无弹幕
        guard res.cid > 0 else {
            autoMatchDanmaku(res)
            return
        }
        let identity = res.fileIdentity
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let raw = BiliDanmaku.fetch(res.cid, cookie: self?.state.biliCookie ?? "")
            let items = BiliDanmaku.postProcess(raw,
                                                blockWords: LocalStore.shared.danmakuBlockWords,
                                                convertMode: LocalStore.shared.danmakuConvertMode)
            let mapped = items.map { DanmakuCanvas.DItem(timeMs: $0.timeMs, mode: $0.mode, color: $0.color, fontSize: $0.fontSize, text: $0.text) }
            DispatchQueue.main.async {
                if self?.state.result?.fileIdentity == identity {
                    if mapped.isEmpty {
                        // B 站弹幕拉空（风控/未登录/无弹幕）→ 回退按片名自动匹配，别静默没弹幕
                        SyncplayClient.sdiag("bili danmaku empty cid=\(res.cid) -> autoMatch fallback")
                        self?.autoMatchDanmaku(res)
                    } else {
                        DanmakuStore.shared.items = mapped
                        DanmakuStore.shared.matchLabel = "B站弹幕"
                        DanmakuStore.shared.matchWarn = ""
                    }
                }
            }
        }
    }

    /// 夸克片源：自动匹配弹幕并写入缓存；匹配结果同样过屏蔽词 + 繁简转换
    func autoMatchDanmaku(_ res: BiliResult) {
        let identity = res.fileIdentity
        let title = res.title
        let pagePart = res.currentP <= res.pages.count ? res.pages[res.currentP - 1].part : ""
        let pageIndex = res.currentP
        let durationSec = res.durationSec
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // 夸克片源：与手动搜索页一致，沿父目录链找真片名当搜索词，避免 res.title 是
            // 「夸克视频」/季目录/带噪声文件名时搜不出作品（缓存 key 仍用原 title）
            var keywordOverride: String? = nil
            if res.isQuark && !res.sourceFid.isEmpty {
                let ck = res.httpCookie.isEmpty ? LocalStore.shared.quarkCookie : res.httpCookie
                let ctx = DanmakuMatch.cleanKeyword(QuarkParser.showContext(ck, startFid: res.sourceFid))
                if ctx.count >= 2 { keywordOverride = ctx }
            }
            guard let r = DanmakuMatch.autoMatch(title: title, pagePart: pagePart,
                                                 pageIndex: pageIndex, durationSec: durationSec,
                                                 keywordOverride: keywordOverride) else {
                DispatchQueue.main.async {
                    if self?.state.result?.fileIdentity == identity {
                        DanmakuStore.shared.matchLabel = "未匹配到弹幕"
                        DanmakuStore.shared.matchWarn = ""
                    }
                }
                return
            }
            LocalStore.shared.setDanmakuMatchState(title: title, page: pageIndex, pagePart: pagePart, st: r.state)
            let items = BiliDanmaku.postProcess(r.items,
                                                blockWords: LocalStore.shared.danmakuBlockWords,
                                                convertMode: LocalStore.shared.danmakuConvertMode)
            let mapped = items.map { DanmakuCanvas.DItem(timeMs: $0.timeMs, mode: $0.mode, color: $0.color, fontSize: $0.fontSize, text: $0.text) }
            // 自动匹配集数提示（用户上次手动选定的缓存不提醒；只在能可靠解析出集号且明确不相等时提示）
            let warn: String? = r.fromCache ? nil : DanmakuMatch.episodeMismatch(
                pageIndex: pageIndex, pagePart: pagePart, title: title, episodeTitle: r.state.episodeTitle)
            DispatchQueue.main.async {
                if self?.state.result?.fileIdentity == identity {
                    DanmakuStore.shared.items = mapped
                    DanmakuStore.shared.matchLabel = r.sourceName
                    DanmakuStore.shared.matchWarn = warn ?? ""
                    if let w = warn { self?.state.toast(w) }
                }
            }
        }
    }

    /// 用户手动选定作品/分集后：记住匹配状态并立即装载该集弹幕
    func applyManualDanmaku(source: DanmakuMatch.Source, hit: DanmakuMatch.SearchHit, ep: DanmakuMatch.EpisodeHit) {
        guard let res = state.result else { return }
        let identity = res.fileIdentity
        let title = res.title
        let pagePart = res.currentP <= res.pages.count ? res.pages[res.currentP - 1].part : ""
        let pageIndex = res.currentP
        let st = LocalStore.DanmakuMatchState(sourceId: source.id, animeId: hit.animeId,
                                              animeTitle: hit.title, episodeId: ep.episodeId,
                                              episodeTitle: ep.title, offsetSec: 0)
        LocalStore.shared.setDanmakuMatchState(title: title, page: pageIndex, pagePart: pagePart, st: st)
        DispatchQueue.global(qos: .utility).async {
            let raw = DanmakuMatch.comments(source, hit: hit, ep: ep)
            let items = BiliDanmaku.postProcess(raw,
                                                blockWords: LocalStore.shared.danmakuBlockWords,
                                                convertMode: LocalStore.shared.danmakuConvertMode)
            let mapped = items.map { DanmakuCanvas.DItem(timeMs: $0.timeMs, mode: $0.mode, color: $0.color, fontSize: $0.fontSize, text: $0.text) }
            DispatchQueue.main.async { [self] in
                if state.result?.fileIdentity == identity {
                    DanmakuStore.shared.items = mapped
                    DanmakuStore.shared.matchLabel = "\(source.name) · \(ep.title)"
                    DanmakuStore.shared.matchWarn = ""
                    state.toast("已匹配 \(items.count) 条弹幕 · \(source.name) · \(ep.title)")
                }
            }
        }
    }

    /// 手动进度同步（播放页「同步」按钮）：
    /// 房主 = 把自己的进度广播给房间（doSeek=true）；成员 = 拉取房主进度对齐自己（不广播）。
    /// 之前成员也走 reportState(true)，归零后按同步会把 0 推给房间、把房主拽下来。
    func syncProgressToRoom() {
        previewPaused = false
        joinPreviewPending = false
        if isOwner {
            reportLocalState(true)
            state.toast("已将当前进度同步给房间")
            return
        }
        // 只用 expectedOwnerPos（房主实时位置）：pendingRoomPos 是“最高水位”，
        // 房主回拖后它会停在高处，用它会把成员拽到房主已经离开的位置
        let target = expectedOwnerPos()
        if target > 0.5 {
            state.posSec = target
            PlayerEngine.shared.seekWhenReady(target)
            lastCorrectAt = Date()
            // 手动同步立即解除追赶熔断/稳定期，强制对齐房主
            chaseFailCount = 0
            chaseMutedUntil = Date.distantPast
            lastCatchUpJumpAt = Date.distantPast
            stableUntil = Date().addingTimeInterval(0.8)
            state.toast("已同步到房主进度（\(Int(target))s）")
            SyncplayClient.sdiag("member manual-align to owner pos=\(String(format: "%.1f", target))")
        } else {
            state.toast("房主暂无进度可同步，请稍后再试")
        }
    }
}

final class DanmakuStore: ObservableObject {
    static let shared = DanmakuStore()
    @Published var items: [DanmakuCanvas.DItem] = []
    /// 当前弹幕来源标签（自动匹配 / 手动选集结果，供弹幕设置页展示）
    @Published var matchLabel: String = ""
    /// 自动匹配到的弹幕集数可能对不上当前集时的提示（空 = 无提示）
    @Published var matchWarn: String = ""
    func clear() {
        items = []
        matchLabel = ""
        matchWarn = ""
    }
}
