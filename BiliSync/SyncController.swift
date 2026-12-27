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
    private var firstGlobalApplied = false
    private var lastLocalReportAt: Date = Date()
    private var appliedRemoteLinkFor: String = ""
    private var followWork: DispatchWorkItem?
    private var lastWaitToastRoom: String = ""
    private var lastCorrectAt: Date = Date.distantPast

    // MARK: 连接

    func connect(room: String, fileId: String = "", durationSec: Double = 0) {
        disconnect()
        lastWaitToastRoom = ""
        firstGlobalApplied = false
        state.roomListWithoutFile = false
        state.currentRoom = room
        state.connected = false
        state.syncStatus = "连接 \(state.syncHost):\(LocalStore.syncPort) ..."
        let name = state.nickname.isEmpty ? (state.uname.isEmpty ? "观众" : state.uname) : state.nickname
        state.nickname = name
        let c = SyncplayClient(host: state.syncHost, port: LocalStore.syncPort,
                               username: name, room: room, callbacks: self)
        client = c
        c.start(fileId: fileId, durationSec: durationSec)
        stateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.syncTick()
        }
        // 进入房间后自动把邀请链接复制到剪贴板，方便直接转发给好友（对齐需求）
        let invite = "bilisync://join?room=\(room)"
        UIPasteboard.general.string = invite
        state.toast("已加入房间 \(room)，邀请链接已自动复制到剪贴板")
    }

    func disconnect() {
        stateTimer?.invalidate(); stateTimer = nil
        followWork?.cancel(); followWork = nil
        client?.stop(); client = nil
        state.connected = false
        state.syncStatus = "已退出房间"
    }

    func setSyncEnabled(_ on: Bool) {
        state.syncEnabled = on
        client?.stateEnabled = on
        if on { firstGlobalApplied = false; client?.reportState(true) }
    }

    func sendChat(_ text: String) {
        client?.sendChat(text)
        if !text.trimmingCharacters(in: .whitespaces).isEmpty {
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
        if state.syncEnabled && state.connected {
            client?.sendStateNow()
        }
    }

    // MARK: 房主发布片源与直链

    /// 本机解析出片源后：Set.file + 下发 DirectLink（若开关开或是夸克片源）
    func publish(_ res: BiliResult) {
        isPublisher = true
        state.result = res
        let dl = DirectLink(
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
            sourceKind: res.sourceKind
        )
        state.lastPublishedLink = dl
        state.directLink = dl
        client?.setFile(res.roomFileId, durationSec: Double(res.durationSec))
        if state.shareDirectLink || res.isQuark {
            if let d = try? JSONEncoder().encode(dl), let json = String(data: d, encoding: .utf8) {
                client?.sendDirectLink(json)
            }
        }
    }

    // MARK: SyncplayClient.Callbacks

    func onStatus(_ text: String) { state.syncStatus = text }

    func onConnection(_ connected: Bool) {
        state.connected = connected
        if connected {
            // 握手后补发本机片源与直链
            if let res = state.result, isPublisher {
                publish(res)
            }
            if let pending = state.pendingRoomFileId.isEmpty ? nil : state.pendingRoomFileId {
                followRemoteFile(pending)
            }
        }
    }

    func onUsers(_ users: [String]) { state.users = users }

    func onChat(_ username: String, _ message: String) {
        state.chat.append(ChatMessage(user: username, text: message, mine: false))
        if state.chat.count > 200 { state.chat.removeFirst(state.chat.count - 200) }
    }

    func onRemoteSpeed(_ speed: Float) {
        state.userSpeed = speed
        PlayerEngine.shared.setSpeed(speed)
    }

    func onRemoteDirectLink(_ json: String) {
        guard let d = json.data(using: .utf8),
              let dl = try? JSONDecoder().decode(DirectLink.self, from: d), dl.fresh() else { return }
        state.directLink = dl
        if dl.fileId == state.pendingRoomFileId || dl.fileId == state.result?.roomFileId || !isPublisher {
            applyDirectLink(dl)
        }
    }

    func onRemoteFile(_ fileId: String) {
        if isPublisher && state.result?.roomFileId == fileId { return }
        followRemoteFile(fileId)
    }

    func onRoomListWithoutFile() {
        state.roomListWithoutFile = true
        state.pendingRoomFileId = ""
        // 空房间等待提示：对同一房间去重，避免每轮 List 重复弹出；首页同步状态区也保留持久等待态
        if state.currentRoom.isEmpty || lastWaitToastRoom != state.currentRoom {
            lastWaitToastRoom = state.currentRoom
            state.toast("已加入房间，等待房主发布片源…")
        }
        state.syncStatus = "已加入，等待房主发布片源…"
    }

    func onRoomListState(_ position: Double, _ paused: Bool) {
        state.pendingRoomPos = position
        state.pendingRoomPaused = paused
    }

    func onGlobalState(_ position: Double, _ paused: Bool, _ doSeek: Bool, _ setBy: String?, _ messageAge: Double) {
        guard state.syncEnabled, !isPublisher else { return }
        let target = max(0, position + (paused ? 0 : messageAge))
        // 夸克 HLS 为异步 seek（可能落到分片边界），阈值收紧到 0.7 秒并加最小纠偏间隔 1.5 秒；B 站源保持 1.2 秒
        let isHls = state.result?.isQuark == true
        let threshold = isHls ? 0.7 : 1.2
        let now = Date()
        if doSeek || !firstGlobalApplied {
            PlayerEngine.shared.seek(target)
            firstGlobalApplied = true
            lastCorrectAt = now
        } else if abs(target - state.posSec) > threshold && now.timeIntervalSince(lastCorrectAt) >= 1.5 {
            PlayerEngine.shared.seek(target)
            lastCorrectAt = now
        }
        PlayerEngine.shared.setPaused(paused)
        state.paused = paused
        state.posSec = target
    }

    func getLocalState() -> (position: Double, paused: Bool, doSeek: Bool)? {
        guard state.result != nil || state.waitingForSource else { return nil }
        // 起播缓冲期间（尚未真正开始播放）不报告旧位置（如 0），避免把对端拉回起点；
        // 一旦起播过，暂停时仍照常上报 paused 状态
        guard PlayerEngine.shared.hasStarted || PlayerEngine.shared.isPlaying else { return nil }
        return (state.posSec, state.paused, state.seekingByUser)
    }

    // MARK: 跟随片源

    func followRemoteFile(_ fileId: String) {
        state.pendingRoomFileId = fileId
        state.roomListWithoutFile = false
        isPublisher = false
        firstGlobalApplied = false

        if fileId.hasPrefix("quark|") {
            let fid = String(fileId.dropFirst("quark|".count))
            let cookie = state.quarkCookie
            // 成员先用缓存的房主直链
            if let dl = state.directLink, dl.fileId == fileId, dl.fresh() {
                applyDirectLink(dl)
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

        // B 站片源：优先用缓存直链，否则本机解析
        if let dl = state.directLink, dl.fileId == fileId, dl.fresh() {
            applyDirectLink(dl)
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            do {
                let res = try BiliParser.parse(fileId, pageIndex: 1, qn: self.state.currentQn,
                                               cookie: self.state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: self.state.isLoggedIn, isVip: self.state.isVip))
                DispatchQueue.main.async { self.apply(res, autoPlay: true, startPos: max(0, self.state.pendingRoomPos)) }
            } catch {
                DispatchQueue.main.async { self.state.toast("跟随片源失败：\(error.localizedDescription)") }
            }
        }
    }

    /// 房主重进夸克房间：本机有登录 Cookie 时自取会员 HLS 并以发布者身份重新发布
    func restoreQuarkAsPublisher(fileId: String, resumeMs: Int64) {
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
                let res = BiliResult(
                    bvid: fileId, cid: 0, title: "夸克视频", pages: [BiliPage(cid: 0, page: 1, part: "夸克视频", duration: link.durationSec)],
                    playUrl: link.url, videoUrl: nil, audioUrl: nil, isDash: false, quality: 0, acceptQuality: [0],
                    durationSec: link.durationSec, sourceKind: "quark", sourceFid: fid,
                    httpCookie: cookie, httpReferrer: QuarkParser.referer, httpUserAgent: QuarkParser.ua
                )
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

    private func applyDirectLink(_ dl: DirectLink) {
        if state.result?.roomFileId == dl.fileId && isPublisher { return }
        let res = BiliResult(
            bvid: dl.fileId, cid: 0, title: dl.title.isEmpty ? "房间片源" : dl.title,
            pages: [BiliPage(cid: 0, page: 1, part: dl.title, duration: dl.durationSec)],
            playUrl: dl.playUrl, videoUrl: dl.videoUrl.isEmpty ? nil : dl.videoUrl,
            audioUrl: dl.audioUrl.isEmpty ? nil : dl.audioUrl, isDash: dl.isDash,
            quality: dl.quality, acceptQuality: [dl.quality], durationSec: dl.durationSec,
            sourceKind: dl.sourceKind, sourceFid: dl.fileId.hasPrefix("quark|") ? String(dl.fileId.dropFirst("quark|".count)) : "",
            httpCookie: dl.cookie, httpReferrer: dl.referrer, httpUserAgent: dl.userAgent
        )
        appliedRemoteLinkFor = dl.fileId
        apply(res, autoPlay: true, startPos: state.pendingRoomPos >= 0 ? state.pendingRoomPos : 0)
    }

    /// 应用到播放器（VLC）
    func apply(_ res: BiliResult, autoPlay: Bool, startPos: Double = 0) {
        state.result = res
        state.waitingForSource = false
        state.showingPlayer = true
        let safeStart = max(0, startPos)
        state.posSec = safeStart
        state.durationSec = Double(res.durationSec)
        state.paused = !autoPlay
        let url = res.isDash ? (res.videoUrl ?? res.playUrl) : res.playUrl
        guard !url.isEmpty else { return }
        PlayerEngine.shared.play(url: url, audioUrl: res.isDash ? res.audioUrl : nil,
                                  startSec: safeStart, paused: !autoPlay, speed: state.userSpeed,
                                  cookie: res.httpCookie, referrer: res.httpReferrer,
                                  userAgent: res.httpUserAgent, softOnly: state.hwdecSoftOnly,
                                  isQuark: res.isQuark)
        if !res.isQuark {
            loadDanmaku(res)
        }
    }

    func loadDanmaku(_ res: BiliResult) {
        guard res.cid > 0 else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let items = BiliDanmaku.fetch(res.cid, cookie: self?.state.biliCookie ?? "")
            let mapped = items.map { DanmakuCanvas.DItem(timeMs: $0.timeMs, mode: $0.mode, color: $0.color, fontSize: $0.fontSize, text: $0.text) }
            DispatchQueue.main.async {
                if self?.state.result?.cid == res.cid {
                    DanmakuStore.shared.items = mapped
                }
            }
        }
    }

    /// 手动进度同步（播放页「同步」按钮）
    func syncProgressToRoom() {
        client?.reportState(true)
        state.toast("已将当前进度同步给房间")
    }
}

final class DanmakuStore: ObservableObject {
    static let shared = DanmakuStore()
    @Published var items: [DanmakuCanvas.DItem] = []
}
