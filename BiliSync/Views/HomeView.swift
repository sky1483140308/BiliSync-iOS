import SwiftUI

struct HomeView: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @State private var tab = 0
    @State private var roomCode = ""
    @State private var urlText = ""
    @State private var showCreate = false
    @State private var showQuark = false
    @State private var showChat = false
    @State private var showLogin = false
    @State private var showServer = false
    @State private var showNickname = false
    @State private var showInviteLink = false
    @State private var showSettings = false
    @State private var rooms: [LocalStore.RoomEntry] = LocalStore.shared.rooms()
    @State private var joined: [LocalStore.JoinedRoom] = LocalStore.shared.joinedRooms()
    @State private var history: [LocalStore.HistoryEntry] = LocalStore.shared.history()
    @State private var parsing = false
    @FocusState private var focusedField: Field?
    enum Field: Hashable { case roomCode, urlText }
    @Environment(\.openURL) var openURL

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                if tab == 0 { roomsPage } else { sourcesPage }
                bottomNav
            }
        }
        .sheet(isPresented: $showCreate) { CreateRoomSheet(onCreate: { room, url, quark in
            showCreate = false
            handleCreate(room: room, url: url, quark: quark)
        }) }
        .sheet(isPresented: $showQuark) { QuarkBrowserSheet() }
        .sheet(isPresented: $showChat) { ChatSheet() }
        .sheet(isPresented: $showLogin) { LoginSheet() }
        .sheet(isPresented: $showServer) { ServerSheet() }
        .sheet(isPresented: $showNickname) { NicknameSheet() }
        .sheet(isPresented: $showInviteLink) { InviteLinkSheet() }
        .sheet(isPresented: $showSettings) { MoreSettingsSheet() }
        .onAppear {
            state.reloadLocalSettings()
            state.reloadAccount()
            rooms = LocalStore.shared.rooms()
            joined = LocalStore.shared.joinedRooms()
            history = LocalStore.shared.history()
        }
        .onChange(of: state.showingPlayer) { showing in
            if showing { focusedField = nil; BiliSyncApp.dismissKeyboard() }
        }
        .onChange(of: state.currentRoom) { _ in
            rooms = LocalStore.shared.rooms()
            joined = LocalStore.shared.joinedRooms()
        }
        .onReceive(NotificationCenter.default.publisher(for: .bilisyncOpenJoin)) { note in
            if let q = note.object as? [String: String], let room = q["room"], !room.isEmpty {
                roomCode = room
                handleInvite(room: room, bvid: q["bvid"], page: Int(q["page"] ?? "1") ?? 1)
            }
        }
    }

    // MARK: 房间页
    var roomsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("BiliSync").font(.system(size: 26, weight: .black, design: .rounded)).italic().foregroundColor(Theme.text1)
                    Spacer()
                    navIcon("calendar") { tab = 1 }
                    navIcon("link") { showInviteLink = true }
                    navIcon("bubble.left.and.bubble.right") { showChat = true }
                }
                // Hero 卡
                VStack(alignment: .leading, spacing: 8) {
                    Text("开启一场放映").font(.system(size: 22, weight: .bold)).foregroundColor(Theme.text1)
                    Text("分享房间码，和好友一起看").font(.system(size: 13)).foregroundColor(Theme.text2)
                    Button { showCreate = true } label: {
                        Text("＋ 开房间").font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.onPrimary)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                            .background(Theme.primary).cornerRadius(20)
                    }.padding(.top, 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(LinearGradient(colors: [Theme.primary.opacity(0.55), Theme.surface], startPoint: .topLeading, endPoint: .bottomTrailing))
                .cornerRadius(22)

                // 房间码输入
                HStack(spacing: 8) {
                    Text(Theme.sym("number")).foregroundColor(Theme.text3)
                    TextField("粘贴链接 / 输入房间码", text: $roomCode)
                        .foregroundColor(Theme.text1)
                        .focused($focusedField, equals: .roomCode)
                        .autocorrectionDisabled()
                        .onSubmit { focusedField = nil; applyInviteText(roomCode) }
                    Button("加入") { focusedField = nil; applyInviteText(roomCode) }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(roomCode.isEmpty ? Theme.text3 : Theme.text1)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Theme.surface2).cornerRadius(20)
                        .disabled(roomCode.isEmpty)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Theme.surface).cornerRadius(22)

                // 设置入口行
                VStack(spacing: 2) {
                    SettingRow(title: "昵称", subtitle: state.nickname.isEmpty ? "点击设置房间内显示的名字" : "当前：\(state.nickname)") { showNickname = true }
                    SettingRow(title: "同步服务器", subtitle: "\(state.syncHost):\(LocalStore.syncPort)（\(state.syncHost == LocalStore.defaultSyncHost ? "公共" : "自建")）· 点击修改") { showServer = true }
                    SettingRow(title: "房主代取链下发", subtitle: state.shareDirectLink ? "开（成员免各自解析 · 点击切换）" : "关（成员各自解析 · 点击切换）", chevron: false) {
                        state.shareDirectLink.toggle()
                        LocalStore.shared.setShareDirectLink(state.shareDirectLink)
                        state.toast(state.shareDirectLink ? "已开启房主代取链下发" : "已关闭，成员各自解析")
                    }
                    SettingRow(title: "夸克网盘", subtitle: state.quarkCookie.isEmpty ? "填 Cookie 浏览我的网盘 · 会员满速" : "已填 Cookie · 点击浏览我的网盘 · 会员满速") { showQuark = true }
                    SettingRow(title: "更多设置", subtitle: "画质 / 解码 / 弹幕 / 账号") { showSettings = true }
                }
                .padding(.horizontal, 4)

                // 同步状态
                if !state.currentRoom.isEmpty {
                    HStack {
                        Circle().fill(state.connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                        Text("房间 \(state.currentRoom) · \(state.syncStatus)").font(.system(size: 11)).foregroundColor(Theme.text2)
                        Spacer()
                        Button("退出") {
                            sync.disconnect()
                            state.currentRoom = ""
                            state.result = nil
                            state.roomListWithoutFile = false
                        }
                            .font(.system(size: 12)).foregroundColor(.red)
                    }
                    .padding(10).background(Theme.surface).cornerRadius(12)
                }
                // P1：加入空房间后的持久等待状态（不依赖会消失的 toast）
                if state.connected && state.roomListWithoutFile && !state.showingPlayer {
                    HStack(spacing: 10) {
                        ProgressView().tint(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已加入房间 \(state.currentRoom)，等待房主发布片源…")
                                .font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text1)
                            Text("房主在「＋开房间」或播放页「换源」选片后，本机会自动打开播放器")
                                .font(.system(size: 11)).foregroundColor(Theme.text3)
                        }
                        Spacer()
                    }
                    .padding(12).background(Theme.surface2).cornerRadius(14)
                }

                Text("我的房间").font(.system(size: 16, weight: .bold)).foregroundColor(Theme.text1)
                if rooms.isEmpty {
                    Text("还没有房间，点上方「＋ 开房间」开始").font(.system(size: 13)).foregroundColor(Theme.text3)
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                } else {
                    ForEach(rooms, id: \.code) { r in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(r.title.isEmpty ? "房间 \(r.code)" : r.title)
                                    .font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1).lineLimit(1)
                                Text("房间码 \(r.code)").font(.system(size: 11)).foregroundColor(Theme.text3)
                            }
                            Spacer()
                            Button("进入") { enterRoom(r) }
                                .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.onPrimary)
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .background(Theme.primary).cornerRadius(14)
                            Button { LocalStore.shared.removeRoom(r.code); rooms = LocalStore.shared.rooms() } label: {
                                Text(Theme.sym("trash")).foregroundColor(Theme.text3)
                            }
                        }
                        .padding(12).background(Theme.surface).cornerRadius(14)
                    }
                }

                // 历史加入过的房间（别人开的房 / 自己加入过的房）
                Text("历史加入房间").font(.system(size: 16, weight: .bold)).foregroundColor(Theme.text1)
                if joined.isEmpty {
                    Text("还没有加入过房间，输入房间码加入后会记录在这里").font(.system(size: 13)).foregroundColor(Theme.text3)
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                } else {
                    ForEach(joined, id: \.code) { j in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(j.title.isEmpty ? "房间 \(j.code)" : j.title)
                                    .font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1).lineLimit(1)
                                Text("房间码 \(j.code)").font(.system(size: 11)).foregroundColor(Theme.text3)
                            }
                            Spacer()
                            Button("重进") { focusedField = nil; joinByCode(code: j.code) }
                                .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.onPrimary)
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .background(Theme.primary).cornerRadius(14)
                            Button { LocalStore.shared.removeJoinedRoom(j.code); joined = LocalStore.shared.joinedRooms() } label: {
                                Text(Theme.sym("trash")).foregroundColor(Theme.text3)
                            }
                        }
                        .padding(12).background(Theme.surface).cornerRadius(14)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 90)
        }
    }

    // MARK: 片源页
    var sourcesPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("片源").font(.system(size: 26, weight: .black, design: .rounded)).foregroundColor(Theme.text1)
                    Spacer()
                    navIcon("link") { showInviteLink = true }
                    navIcon("person.crop.circle") { showLogin = true }
                }
                // B 站链接解析
                VStack(alignment: .leading, spacing: 8) {
                    Text("B 站视频").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text1)
                    HStack {
                        TextField("粘贴 B 站链接 / BV 号 / 分享文案", text: $urlText)
                            .foregroundColor(Theme.text1).autocorrectionDisabled()
                            .focused($focusedField, equals: .urlText)
                        Button(parsing ? "解析中…" : "解析播放") { parseAndPlay() }
                            .disabled(parsing || urlText.isEmpty)
                            .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.onPrimary)
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(Theme.primary).cornerRadius(14)
                    }
                    Text("登录后可解锁 1080P / 大会员 4K").font(.system(size: 11)).foregroundColor(Theme.text3)
                }
                .padding(14).background(Theme.surface).cornerRadius(16)

                // 账号卡
                SettingRow(title: state.isLoggedIn ? state.uname : "未登录",
                           subtitle: state.isLoggedIn ? (state.vipLabel.isEmpty ? "已登录" : "\(state.vipLabel) · 已解锁 1080P+/4K") : "扫码登录可解锁 1080P") { showLogin = true }
                    .padding(12).background(Theme.surface).cornerRadius(14)

                // 夸克入口
                SettingRow(title: "夸克网盘 · 我的网盘", subtitle: state.quarkCookie.isEmpty ? "填 Cookie 浏览我的网盘 · 会员满速" : "已填 Cookie · 会员满速取直链") { showQuark = true }
                    .padding(12).background(Theme.surface).cornerRadius(14)

                Text("播放历史").font(.system(size: 16, weight: .bold)).foregroundColor(Theme.text1)
                if history.isEmpty {
                    Text("暂无历史").font(.system(size: 13)).foregroundColor(Theme.text3)
                } else {
                    ForEach(history, id: \.bvid) { h in
                        Button { urlText = h.bvid; parseAndPlay() } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(h.title).font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1).lineLimit(1)
                                    Text("\(h.owner) · \(h.bvid)").font(.system(size: 11)).foregroundColor(Theme.text3)
                                }
                                Spacer()
                                Text(Theme.sym("play.circle")).foregroundColor(Theme.accent)
                            }
                            .padding(12).background(Theme.surface).cornerRadius(14)
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 90)
        }
    }

    var bottomNav: some View {
        HStack {
            tabButton(0, icon: "house", title: "房间")
            tabButton(1, icon: "clock.arrow.circlepath", title: "片源")
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
        .background(Theme.bg)
    }

    func tabButton(_ idx: Int, icon: String, title: String) -> some View {
        Button { tab = idx } label: {
            VStack(spacing: 3) {
                Text(Theme.sym(icon)).font(.system(size: 20))
                Text(title).font(.system(size: 11))
            }
            .foregroundColor(tab == idx ? Theme.accent : Theme.text3)
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            .background(tab == idx ? Theme.surface : Color.clear).cornerRadius(14)
        }
    }

    func navIcon(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(Theme.sym(name)).font(.system(size: 19)).foregroundColor(Theme.text1)
                .frame(width: 34, height: 34).background(Theme.surface).cornerRadius(10)
        }
    }

    // MARK: 动作

    func joinByCode(code override: String? = nil) {
        focusedField = nil
        BiliSyncApp.dismissKeyboard()
        let code = (override ?? roomCode).trimmingCharacters(in: .whitespaces).uppercased()
        guard !code.isEmpty else { return }
        roomCode = code
        LocalStore.shared.addJoinedRoom(code)
        joined = LocalStore.shared.joinedRooms()
        let saved = LocalStore.shared.roomSource(code)
        sync.connect(room: code)
        if let src = saved, !src.bvid.hasPrefix("quark|"), !src.bvid.isEmpty {
            // 旧记录可能是裸 BV 号：不要直接 Set.file（会把房间片源改成非标准格式），
            // 交给 followRemoteFile 解析后用标准 bili|bvid|cid 重新上报
            if src.bvid.contains("|") {
                sync.setFile(src.bvid, durationSec: Double(src.durMs) / 1000.0)
            }
            sync.followRemoteFile(src.bvid)
        } else if let src = saved, src.bvid.hasPrefix("quark|") {
            sync.restoreQuarkAsPublisher(fileId: src.bvid, resumeMs: src.posMs)
        }
    }

    func enterRoom(_ r: LocalStore.RoomEntry) {
        focusedField = nil
        BiliSyncApp.dismissKeyboard()
        roomCode = r.code
        LocalStore.shared.addJoinedRoom(r.code, title: r.title)
        joined = LocalStore.shared.joinedRooms()
        sync.connect(room: r.code)
        if r.bvid.hasPrefix("quark|") {
            sync.restoreQuarkAsPublisher(fileId: r.bvid, resumeMs: r.posMs)
        } else if !r.bvid.isEmpty {
            if r.bvid.contains("|") {
                sync.setFile(r.bvid, durationSec: Double(r.durMs) / 1000.0)
            }
            sync.followRemoteFile(r.bvid)
        }
    }

    /// 对齐安卓 applyInviteText：粘贴文本智能识别 bilisync:// 邀请链接 / B站链接 / 纯房间码
    func applyInviteText(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // 1) bilisync://join?room=...&bvid=...&page=...（可能夹在分享文案中）
        if let range = text.range(of: "bilisync://join?"),
           let comps = URLComponents(string: String(text[range.lowerBound...].prefix { !$0.isWhitespace })),
           let items = comps.queryItems {
            var q: [String: String] = [:]
            for it in items { q[it.name] = it.value ?? "" }
            let room = q["room"] ?? ""
            let bvid = q["bvid"] ?? ""
            let page = Int(q["page"] ?? "1") ?? 1
            handleInvite(room: room, bvid: bvid.isEmpty ? nil : bvid, page: page)
            return
        }
        // 2) B 站链接 / BV 号 / 分享文案：解析即自动建房进房播放（对齐安卓 createRoomFromRawInput）
        if !BiliParser.extractBvidOrEmpty(text).isEmpty {
            urlText = text
            parseAndPlay()
            return
        }
        // 3) 纯房间码
        joinByCode(code: text)
    }

    func handleInvite(room: String, bvid: String?, page: Int) {
        focusedField = nil
        BiliSyncApp.dismissKeyboard()
        roomCode = room
        tab = 0
        LocalStore.shared.addJoinedRoom(room)
        joined = LocalStore.shared.joinedRooms()
        if let b = bvid, !b.isEmpty, !b.hasPrefix("quark|") {
            // 邀请链接带 BV：直接解析并作为该房间房主播放、下发直链（对齐安卓 startJoin）
            parsing = true
            DispatchQueue.global(qos: .utility).async {
                do {
                    let res = try BiliParser.parse(b, pageIndex: page, qn: self.state.currentQn,
                                                   cookie: self.state.biliCookie,
                                                   maxAllowedQn: BiliQuality.maxQn(loggedIn: self.state.isLoggedIn, isVip: self.state.isVip))
                    DispatchQueue.main.async {
                        self.parsing = false
                        self.sync.connect(room: room, fileId: res.roomFileId, durationSec: Double(res.durationSec))
                        self.sync.publish(res)
                        self.saveRoom(room, res)
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.parsing = false
                        self.sync.connect(room: room)
                        self.state.toast("邀请片源解析失败：\(error.localizedDescription)")
                    }
                }
            }
        } else {
            // 仅房间号或夸克私有片源：进房等待/跟随房主下发直链
            sync.connect(room: room)
        }
    }

    func handleCreate(room: String, url: String, quark: Bool) {
        roomCode = room
        if quark {
            showQuark = true
            sync.connect(room: room)
            return
        }
        parsing = true
        DispatchQueue.global(qos: .utility).async {
            do {
                let res = try BiliParser.parse(url, pageIndex: 1, qn: state.currentQn,
                                               cookie: state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip))
                DispatchQueue.main.async {
                    parsing = false
                    sync.connect(room: room, fileId: res.roomFileId, durationSec: Double(res.durationSec))
                    sync.publish(res)
                    self.saveRoom(room, res)
                }
            } catch {
                DispatchQueue.main.async { parsing = false; state.toast("解析失败：\(error.localizedDescription)") }
            }
        }
    }

    func parseAndPlay() {
        focusedField = nil
        BiliSyncApp.dismissKeyboard()
        let input = urlText.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return }
        parsing = true
        DispatchQueue.global(qos: .utility).async {
            do {
                let res = try BiliParser.parse(input, pageIndex: BiliParser.extractPage(input), qn: state.currentQn,
                                               cookie: state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip))
                DispatchQueue.main.async {
                    parsing = false
                    if state.currentRoom.isEmpty {
                        let room = String(format: "%06d", Int.random(in: 100000...999999))
                        state.currentRoom = room
                        roomCode = room
                        sync.connect(room: room, fileId: res.roomFileId, durationSec: Double(res.durationSec))
                    }
                    sync.publish(res)
                    saveRoom(state.currentRoom, res)
                    LocalStore.shared.addHistory(LocalStore.HistoryEntry(bvid: res.bvid, title: res.title, cover: res.cover,
                                                                        owner: res.owner, durationSec: res.durationSec,
                                                                        ts: Int64(Date().timeIntervalSince1970 * 1000)))
                    history = LocalStore.shared.history()
                }
            } catch {
                DispatchQueue.main.async { parsing = false; state.toast("解析失败：\(error.localizedDescription)") }
            }
        }
    }

    func saveRoom(_ room: String, _ res: BiliResult) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        LocalStore.shared.upsertRoom(LocalStore.RoomEntry(code: room, title: res.title, bvid: res.roomFileId,
                                                        page: res.currentP, ts: now))
        LocalStore.shared.setRoomSource(room, bvid: res.roomFileId, page: res.currentP, title: res.title)
        rooms = LocalStore.shared.rooms()
    }
}

extension Notification.Name {
    static let bilisyncOpenJoin = Notification.Name("bilisyncOpenJoin")
}
