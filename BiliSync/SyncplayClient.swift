import Foundation
import Darwin

/**
 * Syncplay 协议客户端（逐段对照 Android SyncplayClient / Syncplay 官方 protocols.py）
 * - Hello(version=1.2.255, realversion=1.7.6, features) 握手
 * - PingService：rtt 移动平均权重 0.85；forwardDelay = avrRtt/2 + (rtt - senderRtt)
 * - 收到 State 立即回显一次 State（带 latencyCalculation）
 * - ignoringOnTheFly 状态机、{"List":null} 原样发送、12.5s 保活
 * - Chat 私有前缀：SYNCSPEED|（倍速）、SYNCLINK|（直链分片 ≤148 字符）、
 *   SYNCOWNER|（房主昵称）、SYNCDESTROY|（房主解散房间）、SYNCMKVREQ|（MKV 缺口补发请求）
 */
final class SyncplayClient {
    static let speedPrefix = "\u{0001}SYNCSPEED|"
    static let linkPrefix = "\u{0001}SYNCLINK|"
    static let ownerPrefix = "\u{0001}SYNCOWNER|"
    static let destroyPrefix = "\u{0001}SYNCDESTROY|"
    static let requestPlayPrefix = "\u{0001}SYNCREQPLAY|"
    static let mkvReqPrefix = "\u{0001}SYNCMKVREQ|"

    protocol Callbacks: AnyObject {
        func onStatus(_ text: String)
        func onConnection(_ connected: Bool)
        func onUsers(_ users: [String])
        func onChat(_ username: String, _ message: String)
        func onRemoteSpeed(_ speed: Float)
        func onRemoteDirectLink(_ json: String)
        func onRemoteFile(_ fileId: String, fromList: Bool)
        func onRoomListWithoutFile()
        func onRoomListState(_ position: Double, _ paused: Bool, _ fromOwner: Bool)
        func onGlobalState(_ position: Double, _ paused: Bool, _ doSeek: Bool, _ setBy: String?, _ messageAge: Double)
        func onRoomOwner(_ nickname: String)
        func onRoomDestroy()
        /// 新成员已对齐房主进度，请求房主自动启播（SYNCREQPLAY|）：仅房主响应，统一发播放态
        func onRequestOwnerPlay()
        /// 成员检测到 MKV 元数据缺口/过期，请求房主补发直链（SYNCMKVREQ|）：仅房主响应
        func onMkvRepublishRequest(_ fileId: String)
        func getLocalState() -> (position: Double, paused: Bool, doSeek: Bool)?
    }

    private let host: String
    private let port: Int
    private let username: String
    private let room: String
    private weak var callbacks: Callbacks?
    /// 房主昵称（由上层同步）：非空时只接受房主发来的片源/换源指令，成员无法改片源
    var roomOwner: String = ""

    private var fd: Int32 = -1
    private let running = AtomicBool(false)
    private let stopped = AtomicBool(false)
    private var connGen = 0
    private let connGenLock = NSLock()
    @Volatile private var logged = false
    private var fileIdentity: String = ""
    private var fileDuration: Double = 0
    private var lastReportedRemoteFile = ""
    private var userList: [String: String] = [:]  // username -> file
    private var rxCount = 0, txStateCount = 0

    var stateEnabled = true
    var diag = true

    // 主线程（回调队列）访问的状态
    private var clientIgnoringOnTheFly = 0
    private var serverIgnoringOnTheFly = 0
    private var pendingLatencyCalculation: Double? = nil
    @Volatile private var rtt = 0.0
    @Volatile private var avrRtt = 0.0
    @Volatile private var forwardDelay = 0.0
    @Volatile private var pendingDirectLinkJson: String? = nil
    private var linkAssembly: [String: (chunks: [Int: String], total: Int)] = [:]

    private let queue = DispatchQueue(label: "syncplay.io", qos: .utility)
    private let sendQueue = DispatchQueue(label: "syncplay.tx", qos: .utility)
    private static let diagLock = NSLock()
    private static let diagURL: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("sync_i.log")
    static func sdiag(_ msg: String) {
        guard let url = diagURL else { return }
        let line = "\(Date().timeIntervalSince1970) \(msg)\n"
        diagLock.lock(); defer { diagLock.unlock() }
        if FileManager.default.fileExists(atPath: url.path),
           let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8) ?? Data()); try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    init(host: String, port: Int, username: String, room: String, callbacks: Callbacks) {
        self.host = host
        self.port = port
        self.username = username
        self.room = room
        self.callbacks = callbacks
    }

    deinit { stop() }

    func start(fileId: String, durationSec: Double = 0) {
        fileIdentity = fileId
        fileDuration = durationSec
        if running.value { return }
        stopped.value = false
        running.value = true
        queue.async { [weak self] in self?.runLoop() }
    }

    func stop() {
        stopped.value = true
        running.value = false
        bumpConnGen()
        clearOutLines()
        pendingDirectLinkJson = nil
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        logged = false
        DispatchQueue.main.async { [weak self] in self?.callbacks?.onConnection(false) }
    }

    private func bumpConnGen() -> Int {
        connGenLock.lock(); connGen += 1; let v = connGen; connGenLock.unlock(); return v
    }
    private func currentConnGen() -> Int {
        connGenLock.lock(); let v = connGen; connGenLock.unlock(); return v
    }
    private func clearOutLines() {
        outLock.lock(); outLines.removeAll(); outLock.unlock()
    }

    func setFile(_ fileId: String, durationSec: Double = 0) {
        fileIdentity = fileId
        fileDuration = durationSec
        // 同步发送（不再 async 丢到主队列）：必须保证线上顺序是 Set.file 在前、直链分片在后。
        // 安卓 PlayerActivity.onRemoteDirectLink 要求 dl.fileId == followingFile（跟随 Set/List 后才赋值），
        // 先到直链会被丢弃 → 表现「安卓拿不到苹果下发的链接」。
        // 若尚未握手，fileIdentity 已记下，Hello 后会自动补发 Set。
        SyncplayClient.sdiag("setFile file=\(fileId) dur=\(durationSec) logged=\(logged)")
        guard logged else { return }
        sendFileMsg()
        // F15：List 请求延后再发。Set 之后立刻 requestList 的话，服务端往往还没把这次 Set 应用进
        // 房间列表，回的还是旧片源 / 旧 cid，房主端刚发起的起播随即被这次回灌打断（切 P 无反应、
        // 反复缓冲）。等 1.2s 让 Set 在服务端生效再请求；List 的周期刷新仍由原有链路负责。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self = self, self.logged, self.running.value else { return }
            self.requestList()
        }
    }

    /// 仅在本地记录的片源与服务端不一致时才发送 Set.file（避免重复广播触发 List 风暴）
    func ensureFile(_ fileId: String, durationSec: Double = 0) {
        guard !fileId.isEmpty else { return }
        if fileIdentity == fileId { return }
        setFile(fileId, durationSec: durationSec)
    }

    /// 跟随远端片源时只更新本机 fileIdentity（让 List 过滤/握手补发正确），不向服务端广播 Set.file。
    /// 只有「本机主动换源/建房 publish」才用 setFile 广播；跟随者不回广播，配合众数选源，
    /// 彻底消除多人进房时「A 跟 B、B 跟 A」互相 Set.file 的正反馈震荡。
    func adoptFile(_ fileId: String, durationSec: Double = 0) {
        guard !fileId.isEmpty else { return }
        fileIdentity = fileId
        if durationSec > 0 { fileDuration = durationSec }
    }

    func sendChat(_ message: String) {
        let trimmed = String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(150))
        if trimmed.isEmpty || !logged { return }
        DispatchQueue.main.async { [weak self] in self?.send(["Chat": trimmed]) }
    }

    func sendSpeed(_ speed: Float) {
        guard logged else { return }
        let s = String(format: "%.2f", speed)
        DispatchQueue.main.async { [weak self] in self?.send(["Chat": SyncplayClient.speedPrefix + s]) }
    }

    /// 房主广播自己的昵称，成员据此标记「房主」并只跟随房主片源/换源指令
    func sendOwner(_ nickname: String) {
        guard logged, !nickname.isEmpty else { return }
        let payload = SyncplayClient.ownerPrefix + nickname
        guard payload.count <= 148 else { return }
        send(["Chat": payload])
    }

    /// 房主退出时广播房间销毁指令，成员收到后立即退房并标记房间销毁。
    /// 用真实 Syncplay 房间名（可能带 -PIN）做载荷，与成员端 `room.trimmingCharacters` 校验一致。
    func sendRoomDestroy(_ code: String? = nil) {
        let target = (code ?? room).trimmingCharacters(in: .whitespacesAndNewlines)
        guard logged, !target.isEmpty else { return }
        let payload = SyncplayClient.destroyPrefix + target
        guard payload.count <= 148 else { return }
        send(["Chat": payload])
    }

    /// 新成员对齐房主进度后请求房主自动启播（带房间码防串房，仅房主端响应）
    func sendRequestOwnerPlay() {
        guard logged else { return }
        let payload = SyncplayClient.requestPlayPrefix + room.trimmingCharacters(in: .whitespaces)
        guard payload.count <= 148 else { return }
        DispatchQueue.main.async { [weak self] in self?.send(["Chat": payload]) }
    }

    /// 成员检测到 MKV 直链缺口/过期，请求房主补发（带 fileId，仅房主响应，800ms 节流）
    func sendMkvRepublishRequest(_ fileId: String) {
        guard logged else { return }
        let payload = SyncplayClient.mkvReqPrefix + fileId
        guard payload.count <= 148 else { return }
        DispatchQueue.main.async { [weak self] in self?.send(["Chat": payload]) }
    }

    func sendDirectLink(_ json: String) {
        if !logged {
            pendingDirectLinkJson = json
            SyncplayClient.sdiag("sendDirectLink queued until hello len=\(json.count)")
            return
        }
        // 已握手后直接发送；同时清掉握手前排队的旧直链，避免 onConnection 补发 + pending 再发一遍
        pendingDirectLinkJson = nil
        emitDirectLink(json)
    }

    private func emitDirectLink(_ json: String) {
        let token = String(Int(Date().timeIntervalSince1970 * 1000) % 1000000, radix: 36)
        let chunkMax = 120
        let total = (json.count + chunkMax - 1) / chunkMax
        SyncplayClient.sdiag("emitDirectLink jsonLen=\(json.count) total=\(total) token=\(token) logged=\(logged)")
        guard total > 0 && total <= 60 else { return }
        for i in 0..<total {
            let s = json.index(json.startIndex, offsetBy: i * chunkMax)
            let e = json.index(json.startIndex, offsetBy: min((i + 1) * chunkMax, json.count))
            let chunk = String(json[s..<e])
            let payload = "\(SyncplayClient.linkPrefix)\(token)|\(i)/\(total)|\(chunk)"
            if payload.count > 148 { SyncplayClient.sdiag("emitDirectLink ABORT chunk \(i) payload=\(payload.count)"); return }
            send(["Chat": payload])
        }
    }

    private func handleLinkChunk(_ rest: String) {
        let parts = rest.components(separatedBy: "|")
        guard parts.count >= 3 else { return }
        let token = parts[0]
        let range = parts[1].components(separatedBy: "/")
        guard range.count == 2, let idx = Int(range[0]), let total = Int(range[1]),
              total > 0 && total <= 60 && idx >= 0 && idx < total else { return }
        let chunk = parts[2...].joined(separator: "|")
        var chunks = linkAssembly[token]?.chunks ?? [Int: String]()
        let knownTotal = linkAssembly[token]?.total ?? total
        if knownTotal != total { return }
        chunks[idx] = chunk
        linkAssembly[token] = (chunks: chunks, total: total)
        if chunks.count == total {
            linkAssembly.removeValue(forKey: token)
            var full = ""
            for i in 0..<total { full += chunks[i] ?? "" }
            SyncplayClient.sdiag("recvDirectLink assembled token=\(token) total=\(total) jsonLen=\(full.count)")
            let out = full
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.running.value else { return }
                self.callbacks?.onRemoteDirectLink(out)
            }
        }
        if linkAssembly.count > 8 { linkAssembly.removeValue(forKey: linkAssembly.keys.first!) }
    }

    func reportState(_ doSeek: Bool) {
        guard logged && stateEnabled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let local = self.callbacks?.getLocalState() else { return }
            self.sendState(local.position, local.paused, doSeek, nil, stateChange: true)
        }
    }

    func sendStateNow() {
        guard logged && stateEnabled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let local = self.callbacks?.getLocalState()
            // 缓冲期无本地位置时只发 ping 保活，不报 playstate（避免把对端拉回 0）
            self.sendState(local?.position, local?.paused, local?.doSeek ?? false, nil, stateChange: false)
        }
    }

    // MARK: - 连接与读写循环

    private func runLoop() {
        var failStreak = 0
        while running.value && !stopped.value {
            let ok = connectOnce()
            logged = false
            if fd >= 0 { Darwin.close(fd); fd = -1 }
            bumpConnGen()
            clearOutLines()
            if stopped.value || !running.value { break }
            failStreak = ok ? 1 : failStreak + 1
            uiStatus("同步连接已断开，自动重连中…")
            DispatchQueue.main.async { [weak self] in self?.callbacks?.onConnection(false) }
            Thread.sleep(forTimeInterval: failStreak >= 3 ? 4.0 : 1.5)
        }
        logged = false
        running.value = false
        bumpConnGen()
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        DispatchQueue.main.async { [weak self] in self?.callbacks?.onConnection(false) }
    }

    /** 单次连接会话：返回本次是否收到过服务端数据（用于重连退避） */
    private func connectOnce() -> Bool {
        status("连接 \(host):\(port) ...")
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        let inet = host.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        if inet != 1 {
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var res: UnsafeMutablePointer<addrinfo>?
            let gai = getaddrinfo(host, String(port), &hints, &res)
            if gai != 0 || res == nil { status("连接失败：无法解析 \(host)"); return false }
            if let ai = res?.pointee.ai_addr {
                addr = ai.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            freeaddrinfo(res)
        }
        let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { status("连接失败：无法创建 socket"); return false }
        // P1：非阻塞 connect + 5 秒超时，避免服务器不可达时长期卡住且无提示
        let flags = Darwin.fcntl(s, F_GETFL)
        _ = Darwin.fcntl(s, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            if errno != EINPROGRESS && errno != EALREADY {
                Darwin.close(s)
                status("连接失败：\(host):\(port)（\(String(cString: strerror(errno)))）")
                return false
            }
            var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
            let ready = withUnsafeMutablePointer(to: &pfd) { Darwin.poll($0, 1, 5000) }
            if ready <= 0 {
                Darwin.close(s)
                status("连接超时（5 秒）：\(host):\(port)，请检查服务器地址与网络")
                return false
            }
            var soErr: Int32 = 0
            var soErrLen = socklen_t(MemoryLayout<Int32>.size)
            let getErr = withUnsafeMutablePointer(to: &soErr) { ep in
                getsockopt(s, SOL_SOCKET, SO_ERROR, ep, &soErrLen)
            }
            if getErr != 0 || soErr != 0 {
                Darwin.close(s)
                let why = soErr != 0 ? String(cString: strerror(soErr)) : "未知错误"
                status("连接失败：\(host):\(port)（\(why)）")
                return false
            }
        }
        _ = Darwin.fcntl(s, F_SETFL, flags)
        fd = s
        let gen = bumpConnGen()
        status("已连接，进入房间 \(room)")

        // TX 线程
        sendQueue.async { [weak self] in
            guard let self = self else { return }
            while self.running.value && !self.stopped.value && self.currentConnGen() == gen && self.fd >= 0 {
                let line = self.nextSendLine()
                if line.isEmpty { Thread.sleep(forTimeInterval: 0.05); continue }
                let data = Array((line + "\r\n").utf8)
                let sent = data.withUnsafeBufferPointer { buf in
                    Darwin.send(self.fd, buf.baseAddress!, buf.count, 0)
                }
                if sent < 0 { self.status("TX 写入失败（连接异常）"); break }
            }
        }

        sendHello()
        status("已连接，进入房间 \(room)")

        // RX 行读取
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var gotData = false
        while running.value && !stopped.value && currentConnGen() == gen && fd >= 0 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            gotData = true
            buffer.append(contentsOf: chunk[0..<n])
            while let nl = buffer.firstIndex(of: 10) {
                var lineData = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                if lineData.last == 13 { lineData.removeLast() }
                guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty else { continue }
                rxCount += 1
                // 原始协议 JSON 只写文件诊断日志，绝不刷到界面（避免「软件代码」外露）
                SyncplayClient.sdiag("RX " + String(line.prefix(220)))
                if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    handleMessages(obj)
                }
            }
        }
        status("连接已断开 rx=\(rxCount) txState=\(txStateCount)")
        return gotData
    }

    // 发送队列（串行锁保护）
    private var outLines: [String] = []
    private let outLock = NSLock()
    @inline(__always) private func enqueue(_ line: String) {
        outLock.lock(); outLines.append(line); outLock.unlock()
    }
    private func nextSendLine() -> String {
        outLock.lock()
        let line = outLines.isEmpty ? "" : outLines.removeFirst()
        outLock.unlock()
        return line
    }

    /// 技术诊断状态：只写文件日志，不刷到界面（避免 IP、端口、rx/tx、socket 等技术信息外露）
    private func status(_ text: String) {
        SyncplayClient.sdiag("STATUS " + text)
    }
    /// 仅友好中文状态才展示到界面
    private func uiStatus(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.callbacks?.onStatus(text) }
    }

    // MARK: - 发送

    private func sendHello() {
        send(["Hello": [
            "username": username,
            "room": ["name": room],
            "version": "1.2.255",
            "realversion": "1.7.6",
            "features": [
                "sharedPlaylists": false, "chat": true, "uiMode": "desktop",
                "featureList": true, "readiness": false, "managedRooms": false,
                "persistentRooms": false, "setOthersReadiness": false
            ]
        ]])
    }

    private func sendFileMsg() {
        if fileIdentity.isEmpty || !logged { return }
        send(["Set": ["file": ["name": fileIdentity, "duration": fileDuration]]])
    }

    private func sendState(_ position: Double?, _ paused: Bool?, _ doSeek: Bool,
                           _ latencyCalculation: Double?, stateChange: Bool) {
        guard logged else { return }
        var state: [String: Any] = [:]
        let clientIgnoreIsNotSet = clientIgnoringOnTheFly == 0 || serverIgnoringOnTheFly != 0
        if clientIgnoreIsNotSet, let pos = position, let paus = paused {
            var play: [String: Any] = ["position": pos, "paused": paus]
            if doSeek { play["doSeek"] = true }
            state["playstate"] = play
        }
        var ping: [String: Any] = ["clientLatencyCalculation": nowSeconds(), "clientRtt": rtt]
        if let lc = latencyCalculation, lc != 0 { ping["latencyCalculation"] = lc }
        state["ping"] = ping
        if stateChange { clientIgnoringOnTheFly += 1 }
        if serverIgnoringOnTheFly != 0 || clientIgnoringOnTheFly != 0 {
            var ignore: [String: Int] = [:]
            if serverIgnoringOnTheFly != 0 { ignore["server"] = serverIgnoringOnTheFly; serverIgnoringOnTheFly = 0 }
            if clientIgnoringOnTheFly != 0 { ignore["client"] = clientIgnoringOnTheFly }
            state["ignoringOnTheFly"] = ignore
        }
        send(["State": state])
    }

    private func send(_ map: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: map),
              let line = String(data: d, encoding: .utf8) else { return }
        sendRaw(line)
    }

    /** 原始 JSON 行：{"List":null} 必须原样发送，Gson/JSONSerialization 会忽略 null 值 */
    private func sendRaw(_ line: String) {
        if !logged && !line.hasPrefix("{\"Hello\"") { return }
        if line.hasPrefix("{\"State\"") { txStateCount += 1 }
        enqueue(line)
    }

    private func requestList() { sendRaw("{\"List\":null}") }

    // MARK: - 接收

    private func handleMessages(_ msg: [String: Any]) {
        for (key, value) in msg {
            switch key {
            case "Hello":
                if let hello = value as? [String: Any] {
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.running.value else { return }
                        self.logged = true
                        self.userList.removeAll()
                        self.lastReportedRemoteFile = ""
                        if let motd = hello["motd"] as? String, !motd.isEmpty {
                            self.status("服务器公告：\(motd)")
                        }
                        self.uiStatus("已加入房间 \(self.room)")
                        self.callbacks?.onConnection(true)
                        self.sendFileMsg()
                        self.requestList()
                        if let p = self.pendingDirectLinkJson {
                            self.pendingDirectLinkJson = nil
                            self.emitDirectLink(p)
                        }
                    }
                }
            case "State":
                if let st = value as? [String: Any] { handleState(st) }
            case "Set":
                if let set = value as? [String: Any] { handleSet(set) }
            case "List":
                handleList(value)
            case "Chat":
                if let obj = value as? [String: Any] {
                    let m = obj["message"] as? String ?? ""
                    let u = obj["username"] as? String ?? "未知"
                    if m.hasPrefix(SyncplayClient.speedPrefix) {
                        let sp = String(m.dropFirst(SyncplayClient.speedPrefix.count)).trimmingCharacters(in: .whitespaces)
                        if let f = Float(sp), f >= 0.25 && f <= 4.0 {
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self, self.running.value else { return }
                                self.callbacks?.onRemoteSpeed(f)
                            }
                        }
                    } else if m.hasPrefix(SyncplayClient.linkPrefix) {
                        // Syncplay 会把 Chat 广播回发送者自身：自己的直链无需再接收应用，
                        // 否则每发一次链接都会触发一轮 onRemoteDirectLink→apply（apply 风暴/回退进度）
                        if u == self.username { continue }
                        // 自愈认主：服务器不回放历史聊天，后加入的成员（如 iOS 成员加入 PC 房主房间）
                        // 收不到 SYNCOWNER 广播；协议上只有房主会发直链（SYNCLINK），
                        // roomOwner 为空时以直链发送者认主，与安卓端一致。
                        if self.roomOwner.isEmpty && !u.isEmpty {
                            self.roomOwner = u
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self, self.running.value else { return }
                                self.callbacks?.onRoomOwner(u)
                            }
                        }
                        handleLinkChunk(String(m.dropFirst(SyncplayClient.linkPrefix.count)))
                    } else if m.hasPrefix(SyncplayClient.ownerPrefix) {
                        // 房主声明：仅接受房间内其他成员的声明（自己的忽略），记录房主昵称；
                        // 发送者必须就是被声明的昵称本人（防冒名声明房主）
                        if u == self.username { continue }
                        let owner = String(m.dropFirst(SyncplayClient.ownerPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !owner.isEmpty && u == owner {
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self, self.running.value else { return }
                                self.callbacks?.onRoomOwner(owner)
                            }
                        }
                    } else if m.hasPrefix(SyncplayClient.destroyPrefix) {
                        // 房主解散房间：房间码必须匹配；已知房主时只接受房主本人发的销毁指令
                        if u == self.username { continue }
                        if !self.roomOwner.isEmpty && u != self.roomOwner { continue }
                        let code = String(m.dropFirst(SyncplayClient.destroyPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if code == self.room.trimmingCharacters(in: .whitespaces) {
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self, self.running.value else { return }
                                self.callbacks?.onRoomDestroy()
                            }
                        }
                    } else if m.hasPrefix(SyncplayClient.requestPlayPrefix) {
                        // 新成员对齐进度后请求房主启播：忽略自身回显、房间码匹配；上层仅房主响应
                        if u == self.username { continue }
                        let code = String(m.dropFirst(SyncplayClient.requestPlayPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if code == self.room.trimmingCharacters(in: .whitespaces) {
                            DispatchQueue.main.async { [weak self] in
                                guard let self = self, self.running.value else { return }
                                self.callbacks?.onRequestOwnerPlay()
                            }
                        }
                    } else if m.hasPrefix(SyncplayClient.mkvReqPrefix) {
                        // MKV 缺口补发请求：忽略自身回显；上层仅房主响应，800ms 节流
                        if u == self.username { continue }
                        let fid = String(m.dropFirst(SyncplayClient.mkvReqPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self, self.running.value else { return }
                            self.callbacks?.onMkvRepublishRequest(fid)
                        }
                    } else {
                        // Syncplay 会把普通 Chat 广播回发送者自身：自己的消息已在 sendChat 本地插入
                        // 一条 mine=true（蓝色），若再接收回显会多插一条 mine=false（灰色），表现为
                        // 「自己发 3 条却显示 6 条、且带灰色回文」，对方只看到 3 条。这里过滤自身回显。
                        if u == self.username { continue }
                        let user = u, text = m
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self, self.running.value else { return }
                            self.callbacks?.onChat(user, text)
                        }
                    }
                }
            case "Error":
                let m = (value as? [String: Any])?["message"] as? String ?? "未知错误"
                status("服务器错误：\(m)")
            default: break
            }
        }
    }

    private func handleState(_ raw: [String: Any]) {
        let ignore = raw["ignoringOnTheFly"] as? [String: Any]
        let play = raw["playstate"] as? [String: Any]
        let ping = raw["ping"] as? [String: Any]
        var messageAge = forwardDelay
        var latencyCalculation: Double? = nil
        if let ping = ping {
            if let lc = ping["latencyCalculation"] as? Double { latencyCalculation = lc }
            if let ts = ping["clientLatencyCalculation"] as? Double {
                let senderRtt = ping["serverRtt"] as? Double ?? 0
                receiveMessage(ts, senderRtt)
                messageAge = forwardDelay
            }
        }
        let position = play?["position"] as? Double
        let paused = play?["paused"] as? Bool
        let doSeek = (play?["doSeek"] as? Bool) ?? false
        let setBy = play?["setBy"] as? String

        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.running.value else { return }
            if let ignore = ignore {
                if let server = ignore["server"] as? Int {
                    self.serverIgnoringOnTheFly = server
                    self.clientIgnoringOnTheFly = 0
                } else if let client = ignore["client"] as? Int {
                    if client == self.clientIgnoringOnTheFly { self.clientIgnoringOnTheFly = 0 }
                }
            }
            if let pos = position, let paus = paused, self.clientIgnoringOnTheFly == 0 {
                self.callbacks?.onGlobalState(pos, paus, doSeek, setBy, messageAge)
            }
            let local = self.callbacks?.getLocalState()
            self.sendState(local?.position, local?.paused, local?.doSeek ?? false, latencyCalculation, stateChange: false)
        }
    }

    private func handleSet(_ set: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.running.value else { return }
            if let users = set["user"] as? [String: Any] {
                self.handleUsers(users)
                self.callbacks?.onUsers(Array(self.userList.keys))
            }
            if let name = ((set["room"] as? [String: Any])?["name"] as? String) {
                self.status("房间：\(name)")
            }
        }
    }

    private func fileNameOf(_ f: Any?) -> String {
        if let s = f as? String { return s }
        if let o = f as? [String: Any] { return o["name"] as? String ?? "" }
        return ""
    }

    /// 确定性众数选源：统计房间所有在线用户的有效片源，取出现次数最多的；
    /// 平局按字典序取最小，保证所有客户端对同一份用户表算出完全一致的权威片源，
    /// 避免「取第一个与自己不同」在多人进房时互相跟随、片源来回对调的震荡。
    private func majorityFile() -> String {
        var counts: [String: Int] = [:]
        for (_, file) in userList where !file.isEmpty {
            counts[file, default: 0] += 1
        }
        return counts.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return a.key < b.key
        }.first?.key ?? ""
    }

    private func handleUsers(_ users: [String: Any]) {
        // Set.user 只包含「发生变化的单个用户」：这是明确的主动换源/回广播指令，
        // 必须直接跟随该用户的 file，不参与众数投票。否则 A 主动换到 X 时，
        // 服务端其他人还停在旧片源 Y，众数仍是 Y，会把 A 又拉回 Y（换源变难）。
        var candidate = ""
        for (name, u) in users {
            guard let obj = u as? [String: Any] else { continue }
            let file = fileNameOf(obj["file"])
            let ev = obj["event"] as? [String: Any]
            let left = ev?["left"] as? Bool ?? false
            let joined = ev?["joined"] != nil
            if left { userList.removeValue(forKey: name); continue }
            let had = userList[name] != nil
            if joined && !had { userList[name] = file }
            else if !file.isEmpty || !had { userList[name] = file }
            // 房主已知时只接受房主的 Set.file 换源指令；成员发来的换源一律忽略
            if !roomOwner.isEmpty, name != roomOwner { continue }
            if candidate.isEmpty && !file.isEmpty && file != fileIdentity {
                candidate = file
            }
        }
        if !candidate.isEmpty {
            callbacks?.onRemoteFile(candidate, fromList: false)
        }
    }

    private func handleList(_ list: Any?) {
        guard let rooms = list as? [String: Any] else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.running.value else { return }
            self.userList.removeAll()
            var remotePos = -1.0
            var remotePaused = false
            var ownerPos = -1.0
            var ownerPaused = false
            let myRoom = self.room.trimmingCharacters(in: .whitespaces)
            for (roomName, rv) in rooms {
                // 协议 List 返回的是服务器上所有房间：必须只取本房间，否则会串入其他房间的
                // 用户与片源（表现：进 A 房却跟随了 B 房的视频 / 人数不对）
                let rn = roomName.trimmingCharacters(in: .whitespaces)
                guard rn == myRoom, let roomUsers = rv as? [String: Any] else { continue }
                for (uname, uv) in roomUsers {
                    if uname.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                    let info = uv as? [String: Any]
                    let file = info.flatMap { self.fileNameOf($0["file"]) } ?? ""
                    self.userList[uname] = file
                    if let info = info {
                        let p = info["position"] as? Double ?? -1
                        let paus = info["paused"] as? Bool ?? false
                        // 房主进度单独记录：新成员进房优先对齐房主进度条
                        if !self.roomOwner.isEmpty, uname == self.roomOwner {
                            ownerPos = p
                            ownerPaused = paus
                        }
                        // 多个成员进度不一致时取「最长进度」（房主未知时的回退）
                        if p > remotePos {
                            remotePos = p
                            if let x = info["paused"] as? Bool { remotePaused = x }
                        } else if remotePos < 0, let x = info["paused"] as? Bool {
                            remotePaused = x
                        }
                    }
                }
            }
            self.callbacks?.onUsers(Array(self.userList.keys))
            // 房主进度是权威基准：房主已知时对齐房主进度（fromOwner=true），否则才退回房间最长进度
            let alignPos = ownerPos >= 0 ? ownerPos : remotePos
            let alignPaused = ownerPos >= 0 ? ownerPaused : remotePaused
            if alignPos >= 0 { self.callbacks?.onRoomListState(alignPos, alignPaused, ownerPos >= 0) }
            // 权威片源 = 房主的 file（房主已知时），否则退回众数
            let candidate: String
            if !self.roomOwner.isEmpty, let ownerFile = self.userList[self.roomOwner], !ownerFile.isEmpty {
                candidate = ownerFile
            } else {
                candidate = self.majorityFile()
            }
            if !candidate.isEmpty && candidate != self.fileIdentity {
                self.callbacks?.onRemoteFile(candidate, fromList: true)
            } else if candidate.isEmpty && self.fileIdentity.isEmpty {
                // 房间当前没有任何在线片源（本机也不是发布者）才回退到本机保存片源
                self.callbacks?.onRoomListWithoutFile()
            }
        }
    }

    private func receiveMessage(_ timestamp: Double, _ senderRtt: Double) {
        if timestamp <= 0 { return }
        rtt = nowSeconds() - timestamp
        if rtt < 0 || senderRtt < 0 { return }
        if avrRtt == 0 { avrRtt = rtt }
        avrRtt = avrRtt * 0.85 + rtt * 0.15
        forwardDelay = senderRtt < rtt ? avrRtt / 2 + (rtt - senderRtt) : avrRtt / 2
    }

    private func nowSeconds() -> Double { Date().timeIntervalSince1970 }
}

// MARK: - 轻量原子布尔/易变包装

private final class AtomicBool {
    private let lock = NSLock()
    private var v: Bool
    init(_ v: Bool = false) { self.v = v }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

@propertyWrapper private struct Volatile<T> {
    private var value: T
    init(wrappedValue: T) { value = wrappedValue }
    var wrappedValue: T {
        get { value }
        set { value = newValue }
    }
}
