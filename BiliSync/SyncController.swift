import Foundation
import UIKit

/**
 * 同步与播放协调器（对应 Android MainActivity + PlayerActivity 的同步状态机）
 * - 管理 Syncplay 连接、房间片源跟随、直链下发/接收、倍速与进度同步
 * - 夸克私有文件：房主本机有登录 Cookie 时自取链并以发布者身份重新 Set.file + 下发
 */
final class SyncController: ObservableObject, SyncplayClient.Callbacks {
    static let shared = SyncController()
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
    private var followWork: DispatchWorkItem?
    private var lastWaitToastRoom: String = ""
    private var lastCorrectAt: Date = Date.distantPast
    // SyncHold 门控：换源 / seek / 重连后等播放器稳定再参与纠偏（SyncWe 式 warmup gate）。
    // 期间只放行带真实 setBy 的显式命令（remoteSeek/暂停/复播），拦掉常规纠偏与镜像写入。
    private var syncHoldUntil = Date.distantPast
    // 追不上就停：连续缓冲说明带宽跟不上房主，暂停自动同步一段时间而不是反复 seek 打摆子
    private var bufferingStreak = 0
    private var lastBufferingMarkAt = Date.distantPast
    private var autoSyncPausedUntil = Date.distantPast

    private func enterSyncHold(_ seconds: Double, _ reason: String) {
        let until = Date().addingTimeInterval(seconds)
        if until > syncHoldUntil {
            syncHoldUntil = until
            SyncplayClient.sdiag("sync-hold \(reason) \(seconds)s")
        }
    }
    /// 对「房间占位暂停」回播态的节流时刻（F2）
    private var lastPlaceholderReplyAt = Date.distantPast
    /// 新成员预览暂停中请求房主启播的节流时刻（SYNCREQPLAY|）
    private var lastReqOwnerPlayAt = Date.distantPast
    /// 房主响应成员启播请求的节流时刻
    private var lastOwnerAutoPlayAt = Date.distantPast
    // 对齐安卓 applyGlobalState：本地操作保护窗口 + 全局暂停态记忆，避免刚点播放就被房间 paused@0 拉停
    private var lastLocalActionAt: Date = Date.distantPast
    private var globalPaused: Bool = false  // 跟随片源默认 autoPlay 起播
    // 幂等保护：多路径（onConnection/onRemoteFile/onRemoteDirectLink）短时间内会对同一片源
    // 反复触发 followRemoteFile/apply，每次重新解析 CDN → play(start=0) 造成状态机风暴
    private var lastAppliedFileId: String = ""
    private var lastAppliedMediaKey: String = ""
    private var lastAppliedAt: Date = Date.distantPast
    private var lastFollowedFileId: String = ""
    private var lastFollowedAt: Date = Date.distantPast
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
        lastLocalActionAt = Date()
        // 预览暂停中用户主动点播放：解除预览暂停，先把位置对齐到房间最长进度，再恢复正常同步上报
        if previewPaused && !state.paused {
            previewPaused = false
            let t = max(0, joinPreviewTarget)
            if t > 0.5, abs(t - state.posSec) > 0.8 {
                state.posSec = t
                PlayerEngine.shared.seekWhenReady(t)
            }
        }
        reportLocalState(true)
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
        lastLocalActionAt = Date.distantPast
        lastUsers = []
        roomUsersKnown = false
        cancelOwnerGoneChecks()
        // 换房/重连前清掉上一个房间的等待态横幅
        ownerWaiting = false
        state.ownerOffline = false
        hasSyncedRoomState = false
        lastPlaceholderReplyAt = Date.distantPast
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
        state.toast("正在切换到 \(prefer == "raw" ? "原文件" : QuarkParser.resolutionLabel(prefer))…")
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
                    self.state.toast(link.resolution.lowercased() == "raw"
                        ? "已用原文件（源码流）播放"
                        : "已切到 \(QuarkParser.resolutionLabel(link.resolution))")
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
            seasonIndex: res.seasonIndex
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
                enterSyncHold(3.0, "reconnect")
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
        PlayerEngine.shared.setSpeed(speed)
    }

    func onRemoteDirectLink(_ json: String) {
        guard let d = json.data(using: .utf8) else { return }
        let decoded: DirectLink
        do {
            decoded = try JSONDecoder().decode(DirectLink.self, from: d)
        } catch {
            SyncplayClient.sdiag("onRemoteDirectLink decode failed: \(error) jsonHead=\(json.prefix(180))")
            return
        }
        let dl = decoded
        guard dl.fresh() else {
            SyncplayClient.sdiag("onRemoteDirectLink stale file=\(dl.fileId) sentAt=\(dl.sentAt)")
            return
        }
        SyncplayClient.sdiag("onRemoteDirectLink file=\(dl.fileId) pending=\(state.pendingRoomFileId) cur=\(state.result?.roomFileId ?? "") publisher=\(isPublisher)")
        // 先缓存（只保留 sentAt 更新的直链，避免晚到的旧片源直链覆盖新直链）。
        // 注意：安卓换源时「先发直链再发 Set.file」，直链到达瞬间 pending 还是旧片源，
        // 不能丢弃缓存，否则随后 Set.file 到达时找不到新片源直链只能重新解析。
        if state.directLink == nil || dl.sentAt >= (state.directLink?.sentAt ?? 0) {
            state.directLink = dl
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

    func onGlobalState(_ position: Double, _ paused: Bool, _ doSeek: Bool, _ setBy: String?, _ messageAge: Double) {
        // 对齐安卓 applyGlobalState：房主也要跟随其他成员拖动进度（安卓无 !isPublisher 限制）。
        // 旧版加的 !isPublisher 导致「苹果开房当房主时，安卓拖动进度条苹果完全收不到，只能苹果操控」。
        guard state.syncEnabled else { return }
        // 服务器会把本机发出的 State 原样广播回发送者（setBy=自己）。自己的状态无需再应用：
        // 起播瞬间服务端回显的 paused@0 会把刚起播 1~2 秒的 VLC 重新掐停（对齐安卓 onGlobalState 的
        // `if (setBy == myName) return`）。只依赖别人/带 setBy 的远端状态做纠偏。
        if let sb = setBy, sb == state.nickname { return }
        // 房主进度单独记录：切 P / 换源跟随新片源时起播位置只认房主进度，不用房间最长进度/旧集残留
        if !state.roomOwner.isEmpty, let sb = setBy, sb == state.roomOwner {
            recordOwnerState(position, paused: paused, messageAge: messageAge)
        }
        // 纠偏判断统一以播放器真实播放位置为准，不再用 UI 镜像 state.posSec（会滞后/冻结/归零）。
        // 下方所有「读取用于比较」处用 localPos；给 UI 镜像赋值 state.posSec = ... 处保持不变。
        let localPos = reportPosition()
        let target = max(0, position + (paused ? 0 : messageAge))
        let now = Date()
        let remoteSeek = doSeek && setBy != state.nickname

        // 追不上就停：连续缓冲（每 20s 最多记一次，3 次触发）说明带宽跟不上房主，
        // 停止自动纠偏 30s 而不是反复 seek 打摆子；恢复稳定 15s 后计数自动清零。
        if PlayerEngine.shared.isBuffering {
            if now.timeIntervalSince(lastBufferingMarkAt) > 20 {
                bufferingStreak += 1
                lastBufferingMarkAt = now
                if bufferingStreak >= 3 {
                    autoSyncPausedUntil = now.addingTimeInterval(30)
                    bufferingStreak = 0
                    state.toast("网络跟不上房主，自动同步已暂停 30 秒")
                    SyncplayClient.sdiag("auto-sync paused 30s: buffering storm")
                }
            }
        } else if now.timeIntervalSince(lastBufferingMarkAt) > 15 {
            bufferingStreak = 0
        }

        // 切 P / 换源窗口保护（与安卓同款）：切换后 8s 内，其他成员/服务端/房主旧集状态都可能
        // 还停在旧集位置（如上一 P 播到 5 分钟），跟随它们会把新 P 的进度条直接拽到那个位置。
        // 窗口内只放行：与自己接近（±3s）的状态、带 setBy 的真实暂停、房主显式拖动（doSeek，
        // 由后面的 remoteSeek 分支处理）；其余一律丢弃，等窗口结束后按房主新集进度对齐。
        // （本机回显已在函数入口过滤，不会走到这里。）
        // 切 P / 换源窗口保护。窗口内策略：
        //  · 房主状态一律放行 —— Syncplay 服务端按发送者 FIFO 中继，Set.file 之后到达的
        //    房主状态必然是新集状态（旧的迟到尾巴会在 Set 之前到达、已被 markOwnerSourceSwitch 清掉）
        //  · 其他成员的状态一律丢弃（他们还在旧集位置/落后位置，跟随=被拽走）
        //  · 起播保护/加载期 localPos 读 0：用 lastApplyStart 豁免“接近新片起播点”的状态
        if now.timeIntervalSince(sourceSwitchAt) < 8.0,
           !previewLockActive(now: now), hasSyncedRoomState,
           !(doSeek && setBy != nil && setBy != state.nickname) {
            let realPause = paused && setBy != nil
            let isOwnerState = setBy == state.roomOwner
            let near = abs(localPos - target) <= 3.0
            let nearStart = lastApplyStart > 0.5 && abs(target - lastApplyStart) <= 3.0
            if !isOwnerState && !near && !nearStart && !realPause {
                SyncplayClient.sdiag("drop stale-old-P state in switch window setBy=\(setBy ?? "nil") target=\(String(format: "%.1f", target)) my=\(String(format: "%.1f", localPos))")
                return
            }
        }

        // 新加入预览暂停态：先把进度条/画面位置对齐到房间「最长进度」（取见过的最大位置，
        // 避免被某个成员缓冲中的旧进度拉回）；对齐后房间在播即自动解除预览并起播上报。
        if previewLockActive(now: now) {
            // 房主主动拖动（doSeek 且 setBy==房主）：以房主新位置为基准，允许回退
            let hostSeek = doSeek && !state.roomOwner.isEmpty && (setBy ?? "") == state.roomOwner
            if hostSeek {
                joinHostTarget = target
                joinPreviewTarget = target
                state.pendingRoomPos = target
            } else {
                // 基准 = 房主进度（List 的 ownerPos/房主 seek）+ 已见过的最长进度，
                // 避免被某个成员缓冲中的旧进度/占位 0 拉回
                let best = max(max(joinHostTarget, joinPreviewTarget), max(target, state.pendingRoomPos))
                if best >= 0 {
                    joinPreviewTarget = best
                    state.pendingRoomPos = max(state.pendingRoomPos, best)
                }
            }
            hasSyncedRoomState = true
            firstGlobalApplied = true
            state.pendingRoomPaused = paused
            if previewPaused {
                let t = max(0, joinPreviewTarget)
                // 先把进度条/画面对齐到房间当前进度（房主进度或已见过的最长进度）
                if abs(t - localPos) > 0.5 {
                    state.posSec = t
                    PlayerEngine.shared.seekWhenReady(t)
                }
                lastCorrectAt = now
                // 对齐完成后若房间正在播放：自动解除预览并起播，不再等用户手动点播放键
                // （否则新成员不点播放就一直停在暂停画面，看起来像卡住；对齐安卓 applyGlobalState）。
                // 房间处于暂停态时仍保持预览暂停，等房主恢复播放时这条分支会以 !paused 自动起播。
                if !paused {
                    previewPaused = false
                    joinPreviewPending = false
                    joinPreviewTarget = -1
                    joinHostTarget = -1
                    state.paused = false
                    globalPaused = false
                    lastLocalActionAt = Date()  // 起播保护窗口：避免开局瞬间占位态掐停
                    PlayerEngine.shared.setPaused(false)
                    client?.reportState(false)
                    state.toast("已对齐房间进度，开始播放")
                    SyncplayClient.sdiag("preview autoplay after align pos=\(t) paused=\(paused)")
                } else {
                    state.paused = true
                    globalPaused = true
                    // 房间处于暂停态（房主未启播）：成员自己不起播、不上报播放态（避免与房主暂停打架），
                    // 而是 2.5s 节流请求房主自动启播；房主统一发播放态后，上面的 !paused 分支会跟随起播。
                    if !isOwner, now.timeIntervalSince(lastReqOwnerPlayAt) >= 2.5 {
                        lastReqOwnerPlayAt = now
                        client?.sendRequestOwnerPlay()
                        SyncplayClient.sdiag("preview request owner play pos=\(t)")
                    }
                }
            }
            return
        }
        // 新成员进房对齐窗口：刚加入的成员在完成对齐前会自动上报一次自己的初始位置/doSeek（约 0~1s）
        // 或「暂停 + 低进度」占位态。这些不是房间的真实意愿，绝不能反过来把正在播放的房主或其他成员
        // 拉回开头 —— 新成员以房主进度为基准，而不是相反。
        if let s = setBy, s != state.nickname, let jt = recentJoinAt[s] {
            let age = now.timeIntervalSince(jt)
            if age < 12.0 {
                let pullsBack = localPos > 2.0 && target + 2.0 < localPos
                if remoteSeek && (pullsBack || target <= 2.0) {
                    SyncplayClient.sdiag("ignore recent-joiner seek setBy=\(s) age=\(String(format: "%.1f", age)) target=\(target) my=\(localPos)")
                    return
                }
                if paused && !globalPaused && pullsBack {
                    SyncplayClient.sdiag("ignore recent-joiner pause placeholder setBy=\(s) target=\(target) my=\(localPos)")
                    return
                }
            }
        }
        // 新成员加入窗口内（setBy 缺失的）「暂停 + 明显落后进度」占位态同样不能把正在播放的房主掐停
        if paused && !globalPaused, localPos > 2.0, target + 2.0 < localPos,
           recentJoinAt.values.contains(where: { now.timeIntervalSince($0) < 8.0 }) {
            SyncplayClient.sdiag("ignore recent-join pause placeholder setBy=\(setBy ?? "nil") target=\(target) my=\(localPos)")
            return
        }
        // 0) 进房后的第一条房间状态：房间实时进度是最高优先级（优先于上次退出的记忆进度）。
        //    之前 apply 用记忆进度起播，且缓冲期每秒上报本机位置，会把房间进度覆盖成旧值，
        //    结果 iOS 停在「上次退出的位置」而不是房间正在播放的位置。
        if !hasSyncedRoomState {
            hasSyncedRoomState = true
            firstGlobalApplied = true
            state.pendingRoomPos = target
            state.pendingRoomPaused = paused
            let localStarted = PlayerEngine.shared.hasStarted || PlayerEngine.shared.isPlaying || PlayerEngine.shared.isBuffering
            // P0：首帧保护去掉 !remoteSeek 限制、并纳入一切 setBy==nil 的近零状态。服务端 join/重连
            // 初始态带 doSeek=true（Watcher.setRoom → _askForStateUpdate(True,True)），若房间恰是
            // 初态（paused@0、setBy=None），旧条件里的 !remoteSeek 会让保护失效 → 直接 seek(0) 归零。
            // 真实人为拖动必带 setBy（≠nil），不受影响。
            let protectPausedZero = target <= 0.5 && localStarted && (setBy == nil || (paused && !remoteSeek))
            if !protectPausedZero {
                if abs(target - localPos) > 0.5 || remoteSeek {
                    state.posSec = target
                    PlayerEngine.shared.seekWhenReady(target)
                    enterSyncHold(2.0, "first-align")
                    lastCorrectAt = now
                }
                if paused != globalPaused {
                    if !(paused && !PlayerEngine.shared.hasStarted && !PlayerEngine.shared.isPlaying) {
                        PlayerEngine.shared.setPaused(paused)
                        state.paused = paused
                        globalPaused = paused
                    }
                } else if !paused {
                    state.paused = false
                }
            } else {
                // 房间初始 paused@0 但本机已在自动起播：保留起播并上报，避免开局被掐停
                globalPaused = false
                if !state.paused { reportLocalState(true) }
            }
            return
        }

        // P0（F13 强化版）：无主近零状态一律丢弃，且必须在 remoteSeek 之前。Syncplay 服务端在
        // 客户端 Hello/重连时立刻下发一条 doSeek=true 的 join 状态（Watcher.setRoom →
        // _askForStateUpdate(True, True)，protocols.py 把 doSeek/setBy 原样序列化）；若那一刻
        // 房间是刚初始化的（_playState=PAUSED、_position=0、_setBy=None），旧代码会在 remoteSeek
        // 分支直接 seekWhenReady(0) ——「iOS 播放中突然归零」的最后一条路径。真实人为拖动/暂停
        // 一定带 setBy（服务器广播时 setBy=发送者昵称），setBy==nil 只会是服务端自产占位/join 回显。
        if target <= 0.5, localPos > 2.0, setBy == nil {
            SyncplayClient.sdiag("placeholder-nosetby dropped pos=\(String(format: "%.1f", target)) paused=\(paused) doSeek=\(doSeek) local=\(String(format: "%.1f", localPos)) age=\(String(format: "%.2f", messageAge))")
            // 2s 节流回播一次本机真实播放态，把房间基准顶回正确位置（复用 F2 节流，避免风暴）
            if now.timeIntervalSince(lastPlaceholderReplyAt) >= 2.0 {
                lastPlaceholderReplyAt = now
                client?.reportState(false)
            }
            return
        }
        // 别人主动拖动进度（doSeek）是明确的同步指令，优先执行：
        // 不受本地操作保护窗口、缓冲期、起播保护拦截，否则安卓拖动会被苹果的缓冲/保护吞掉。
        if remoteSeek {
            SyncplayClient.sdiag("remoteSeek target=\(target) setBy=\(setBy ?? "nil") my=\(state.nickname) state=\(PlayerEngine.shared.isBuffering ? "buf" : "ok")")
            PlayerEngine.shared.seekWhenReady(target)
            enterSyncHold(2.0, "remote-seek")
            state.posSec = target
            lastCorrectAt = now
            if paused != globalPaused {
                PlayerEngine.shared.setPaused(paused)
                state.paused = paused
                globalPaused = paused
            }
            return
        }
        // 本地正在拖动/等待 seek 生效：不做常规纠偏，避免把进度条拉回旧位置。
        // 用 userSeekActive（带到期时间）而不是裸标志位：裸标志一旦等不到抬手/seek 完成回调
        // 就永久为真，本机将永远拒绝房间纠偏 —— 跨端「彻底不再同步」就是这么来的。
        if state.userSeekActive || PlayerEngine.shared.isSeeking { return }
        if state.seekingByUser { state.endUserSeek() }
        // （原 F13 无主占位拦截已上移到 remoteSeek 之前并强化为「一切 setBy==nil 的近零状态」，见上。）
        // 安卓点暂停是明确的同步指令：iOS 端夸克片源缓冲状态抖动（state=buffering 频繁），
        // 若被下面的缓冲保护吞掉，就表现为「安卓暂停 iOS 不生效、进度条不动」。
        // 暂停态必须穿透缓冲保护，并把进度条对齐到房间暂停位置。
        // 反向保护（修「进房会暂停好几次」）：房间「暂停 + 位置≈0」多为其他成员尚未起播、
        // 或片源刚切换时的占位状态。起播保护窗口内若本机正在播放，不接受这种占位暂停，
        // 并主动上报本机播放态让房间收敛；否则每次占位态都会把刚起播的 VLC 掐停，
        // 形成 playing↔paused 反复拉锯（真机日志可见几秒内 pause/play 来回 3~5 次）。
        // 明确暂停（远端 doSeek、本机主动点暂停 state.paused=true）不受此保护拦截。
        let placeholderPause = paused && target <= 0.5
        let inStartGuard = Date().timeIntervalSince(lastLocalActionAt) < 1.5
        // 本机正在缓冲或拖动 seek 时，房间「暂停在 0 附近」几乎都是别的成员缓冲保活/未起播的占位态
        // （安卓 sendStateNow 在无本地状态时发 paused=true@0），不是真实暂停意愿。
        // 起播保护窗口只有 1.5s，而夸克 HLS 拖动后缓冲常持续几十秒：一旦被这种占位态掐停，
        // intendedPaused/state.paused 被钉死为 true，进而 getLocalState 持续上报 paused=true，
        // 把安卓一起暂停、双方陷入「暂停回声」永不复播。缓冲/拖动期同样要挡住占位暂停。
        let localBusy = PlayerEngine.shared.isBuffering || PlayerEngine.shared.isSeeking || state.userSeekActive
        if placeholderPause && (inStartGuard || localBusy) && !PlayerEngine.shared.pauseIntended {
            // F2：回复节流。多名成员同时缓冲时，彼此每秒的「占位暂停」会互相触发上报形成自激对话
            // （A 报 → B 报 → A 报……），弱网下把控制信道打满，反而越来越不同步、还费电。
            // 这里最多 2s 用自己的真实播放态回一次（doSeek 恒为 false，沿用既有约定）。
            if now.timeIntervalSince(lastPlaceholderReplyAt) >= 2.0 {
                lastPlaceholderReplyAt = now
                SyncplayClient.sdiag("placeholder-throttle 回播态 pos=\(String(format: "%.1f", localPos))")
                client?.reportState(false)
            }
            return
        }
        // 远端暂停：不再要求 target>0.5。夸克片源被上游时长/分片表限制时房间进度常落在 0 附近，
        // 一旦要求 target>0.5 就会跳过本分支、掉进下面的 buffering 保护里 return，暂停彻底丢失。
        if paused && (paused != globalPaused || target > 0.5) {
            if paused != globalPaused {
                PlayerEngine.shared.setPaused(true)
                state.paused = true
                globalPaused = true
            }
            if target > 0.5, abs(target - localPos) > 0.5 {
                state.posSec = target
            }
            return
        }
        // 房间明确要求复播（paused=false）而本机仍停在暂停态：必须穿透缓冲保护执行 setPaused(false)，
        // 否则拖动后缓冲期收到的「继续播放」会被下面的 isBuffering return 吞掉，
        // 表现为「安卓/房主点播放后 iOS 不复播、且继续上报 paused=true 让安卓也不复播」。
        if !paused && globalPaused {
            PlayerEngine.shared.setPaused(false)
            state.paused = false
            globalPaused = false
        }
        // SyncHold 门控 + 追不上就停：换源 / seek / 重连后等播放器稳定；连续缓冲时暂停自动纠偏。
        // 期间暂停/复播命令已在上方处理完毕，这里只拦常规纠偏与镜像写入，
        // 防止起播/缓冲未稳定时把本机拉来拉去（这是「归零」「切 P 后乱跳」的共同温床）。
        if now < syncHoldUntil || now < autoSyncPausedUntil { return }
        // 以下为常规状态纠偏，保留起播/缓冲防抖（修复进房反复暂停、拖动后播放→暂停→播放）
        // 1) 本地刚操作过（600ms）忽略远端覆盖，避免「一点播放就被房间 paused@0 拉停」
        if Date().timeIntervalSince(lastLocalActionAt) < 0.6 { return }
        // 2) 缓冲/起播中（含拖动进度条 seek 后的重新缓冲）完全不做纠偏或暂停，
        //    对齐安卓 applyGlobalState 的 `if (pausedForCache || loading) return`。
        if PlayerEngine.shared.isBuffering { return }
        if !PlayerEngine.shared.hasStarted && !PlayerEngine.shared.isPlaying {
            if paused && position <= 0.5 { return }
        }
        // 房主本机是片源发布者：服务器的全局 paused 多为成员落队/未起播造成，不因普通 paused 拉停本机，
        // 但仍响应上面的 doSeek 拖动与下面的进度纠偏（对齐安卓房主行为）
        let isHls = state.result?.isQuark == true
        let threshold = isHls ? 0.7 : 1.2
        // 常规纠偏只向前追（本机落后 → seek 追上去）；绝不因其他成员（尤其是缓冲卡住的成员）
        // 上报的较旧进度把本机往回拉。向后对齐只允许显式 doSeek（上面的 remoteSeek 分支）或房间暂停态。
        let needForwardSeek = target > localPos + threshold
        // F13：暂停态纠偏也只允许向前追。向后（回到更早位置）只能由显式 remoteSeek 触发 ——
        // 与安卓实测行为对齐（同一句无主 pos=0，安卓 diff=446 但 seeked=false）。
        let pausedAlign = paused && target > localPos + threshold
        if (needForwardSeek || pausedAlign) && now.timeIntervalSince(lastCorrectAt) >= 1.5 {
            PlayerEngine.shared.seekWhenReady(target)
            enterSyncHold(2.0, "correct-seek")
            state.posSec = target
            lastCorrectAt = now
        }
        // 暂停态变化时才真正调用 setPaused（避免每秒重复 pause 打断 VLC 起播）
        if paused != globalPaused {
            PlayerEngine.shared.setPaused(paused)
            state.paused = paused
            globalPaused = paused
        }
        // 房间「暂停在 0 附近」多为片源刚切换/对端未起播的占位状态，不能据此把本机进度抹回开头；
        // 另外本机领先时不得把界面镜像往回拽（其他成员缓冲中的旧进度/new joiner 占位态每秒上报低位置
        // 时，进度条会被持续往回拖，表现为「进度条同步有问题/被拉回开头」）。
        // F4：镜像写入闸门。原条件的容差直接等于纠偏阈值（B 站 1.2s / 夸克 0.7s），而房间状态是
        // 每秒一条 —— 于是别人的略低进度能把界面连续往回拖，用户看到的正是「进度条乱跳、被拖回开头」。
        // 现在：播放中只接受向前的、幅度 >0.3s 的纠正（向后一律交给显式 remoteSeek / 房间暂停分支）；
        // 房间暂停时允许双向对齐，但仍然挡掉「暂停在 0」这种占位态把界面抹回开头。
        let mirrorDev = target - localPos
        if paused {
            if !(target <= 0.5 && localPos > 1.0), abs(mirrorDev) > 0.3 {
                state.posSec = target
            }
        } else if mirrorDev > 0.3 {
            state.posSec = target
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
            let p = max(reportPosition(), state.posSec)
            // P0 上报卫生：Syncplay 服务端房间进度取所有成员 min(position)，报 0/近 0 会把全房
            // 进度拖到 0，其他端再按 0 纠偏＝归零。本机还没有有效位置时，退回已见过的最长房间
            // 进度（房主基准）；连基准都没有就只发 ping（return nil），绝不报 0。
            if p > 0.5 { return (p, true, false) }
            if state.pendingRoomPos > 0.5 { return (state.pendingRoomPos, true, false) }
            return nil
        }
        // 本机缓冲/起播中不上报旧位置：避免房间把缓冲前冻结的进度当成房间进度，
        // 导致其他成员（尤其播放顺畅的一端）被不断往回拉。
        if PlayerEngine.shared.isBuffering { return nil }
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
        // 会各自发起一次 BiliParser.parse → apply → play，制造起播风暴
        let now = Date()
        if fileId == lastFollowedFileId, now.timeIntervalSince(lastFollowedAt) < 2.0,
           state.result?.roomFileId == fileId {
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
                DispatchQueue.main.async { self.state.toast("跟随片源失败：\(error.localizedDescription)") }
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
            quality: dl.quality, acceptQuality: [dl.quality],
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
        appliedRemoteLinkFor = dl.fileId
        // 已处于新用户预览暂停态时，后续重复跟随同一片源不得把预览状态清掉变成自动播放
        let pv = previewPause || previewPaused
        // 切 P / 换源跟随（本机已有片源在播、非预览态）：起播只认房主进度；
        // 进房首次跟随（state.result 为 nil 或预览态）走原 preferredStartPos，不影响进房对齐。
        let isPartSwitch = state.result != nil && !pv
        apply(res, autoPlay: !pv, startPos: preferredStartPos(fileId: dl.fileId, isPartSwitch: isPartSwitch),
              previewPause: pv)
    }

    /// 应用到播放器（VLC）
    func apply(_ res: BiliResult, autoPlay: Bool, startPos: Double = 0, previewPause: Bool = false) {
        let url = res.isDash ? (res.videoUrl ?? res.playUrl) : res.playUrl
        // 幂等保护：多路径短时间内对同一片源的重复 apply 不再重建 VLC、不重置进度。
        // 仅当播放器被暂停/停住而期望自动播放时才触发恢复（含看门狗重建），避免「暂停后再点播放罢工」。
        let mkey = PlayerEngine.shared.mediaKey(url)
        let now = Date()
        let pe = PlayerEngine.shared
        let sameSource = res.roomFileId == lastAppliedFileId && mkey == lastAppliedMediaKey
        SyncplayClient.sdiag("apply file=\(res.roomFileId) start=\(startPos) auto=\(autoPlay) same=\(sameSource) active=\(pe.isActive) susp=\(pe.isSuspended) pos=\(state.posSec)")
        if sameSource, now.timeIntervalSince(lastAppliedAt) < 3.0, !pe.isSuspended {
            state.result = res
            state.waitingForSource = false
            state.showingPlayer = true
            if !res.isQuark { loadDanmaku(res) }
            if pe.isActive {
                if previewPause {
                    previewPaused = true; joinPreviewPending = false
                    state.paused = true; pe.setPaused(true)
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
        enterSyncHold(3.0, "apply new source")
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
        guard res.cid > 0 else { return }
        let identity = res.fileIdentity
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let raw = BiliDanmaku.fetch(res.cid, cookie: self?.state.biliCookie ?? "")
            let items = BiliDanmaku.postProcess(raw,
                                                blockWords: LocalStore.shared.danmakuBlockWords,
                                                convertMode: LocalStore.shared.danmakuConvertMode)
            let mapped = items.map { DanmakuCanvas.DItem(timeMs: $0.timeMs, mode: $0.mode, color: $0.color, fontSize: $0.fontSize, text: $0.text) }
            DispatchQueue.main.async {
                if self?.state.result?.fileIdentity == identity {
                    DanmakuStore.shared.items = mapped
                    DanmakuStore.shared.matchLabel = "B站弹幕"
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
            guard let r = DanmakuMatch.autoMatch(title: title, pagePart: pagePart,
                                                 pageIndex: pageIndex, durationSec: durationSec) else {
                DispatchQueue.main.async {
                    if self?.state.result?.fileIdentity == identity {
                        DanmakuStore.shared.matchLabel = "未匹配到弹幕"
                    }
                }
                return
            }
            LocalStore.shared.setDanmakuMatchState(title: title, page: pageIndex, pagePart: pagePart, st: r.state)
            let items = BiliDanmaku.postProcess(r.items,
                                                blockWords: LocalStore.shared.danmakuBlockWords,
                                                convertMode: LocalStore.shared.danmakuConvertMode)
            let mapped = items.map { DanmakuCanvas.DItem(timeMs: $0.timeMs, mode: $0.mode, color: $0.color, fontSize: $0.fontSize, text: $0.text) }
            DispatchQueue.main.async {
                if self?.state.result?.fileIdentity == identity {
                    DanmakuStore.shared.items = mapped
                    DanmakuStore.shared.matchLabel = r.sourceName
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
            enterSyncHold(2.0, "manual-align")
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
    func clear() {
        items = []
        matchLabel = ""
    }
}
