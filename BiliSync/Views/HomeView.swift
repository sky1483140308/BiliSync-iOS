import SwiftUI
import UIKit

struct HomeView: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @State private var tab = 0
    @State private var roomCode = ""
    @State private var urlText = ""
    @State private var showCreate = false
    @State private var showQuark = false
    @State private var showLogin = false
    @State private var showServer = false
    @State private var showNickname = false
    @State private var showInviteLink = false
    @State private var showOwnerExitConfirm = false
    @State private var showFeedback = false
    @State private var showUpdate = false
    @State private var showDanmakuSources = false
    @State private var showBlockWords = false
    @State private var showConvertPicker = false
    @State private var updateBadge = FeedbackHelper.badgeText()
    @State private var requirePin = LocalStore.shared.requirePin
    @State private var sourcesChip = 0  // 0=视频链接 1=播放历史
    @State private var rooms: [LocalStore.RoomEntry] = LocalStore.shared.rooms()
    @State private var joined: [LocalStore.JoinedRoom] = LocalStore.shared.joinedRooms()
    @State private var history: [LocalStore.HistoryEntry] = LocalStore.shared.history()
    @State private var parsing = false
    @FocusState private var focusedField: Field?
    enum Field: Hashable { case roomCode, urlText }
    @Environment(\.openURL) var openURL

    var body: some View {
        GeometryReader { g in
            let safeTop = max(g.safeAreaInsets.top, 12)
            // 关键修复（白屏真因）：iDroid 兼容层把「键盘高度」折进了 safeAreaInsets.bottom，
            // 键盘一弹这根透明垫条就被撑到 ~380px，把内容区压成标题栏下的一条缝，
            // 垫条区域露出背景色 = 用户看到的「输入时下半页白屏」。
            // 真机 iOS bottom inset 最大 ~34pt（Home 指示条），50pt 封顶对真机无感知。
            let safeBottom = min(g.safeAreaInsets.bottom, 50)
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    // 顶部不透明固定标题栏 + 三栏胶囊导航：浅色纯白 / 深色深墨，
                    // 内容上滑到栏下沿被实色直接裁切替代，不穿透、不与标题重叠（对齐 B 站 / 安卓 TopNav3）
                    topHeader(safeTop: safeTop)
                    // 当前页内容：夹在顶部标题栏与屏幕底部之间，滚动只在本区裁切
                    VStack(spacing: 0) {
                        if tab == 0 {
                            roomsPage
                        } else if tab == 1 {
                            sourcesPage
                        } else {
                            mePage
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // 键盘弹出时不压缩/顶起页面布局（修「输入房间码/解析链接时下半页变白屏」）：
                    // 本页所有输入框都在顶部标题栏正下方，键盘永远盖不到，布局保持原样即可。
                    // iDroid 上键盘高度上报偏大，默认避让会把内容挤进标题栏下的一条缝里，
                    // 其余区域只剩背景色（看起来像白屏）。
                    .ignoresSafeArea(.keyboard, edges: .bottom)
                    Color.clear.frame(height: safeBottom)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // 键盘不参与避让（对 GeometryReader 生效，使 g.safeAreaInsets 不含键盘高度）：
        // 本页所有输入框都在顶部标题栏正下方，键盘永远盖不到，无需避让。
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(isPresented: $showCreate) { CreateRoomSheet(
            onPickLink: { tab = 1 },
            onQuark: { showQuark = true },
            onInviteLink: { applyInviteText($0) },
            onDemo: { createRoomWithDemo($0) },
            onHelp: { state.toast("粘贴 B 站链接 / BV 号，或登录夸克网盘选片；体验片会自动搜索 B 站免费视频") }
        ) }
        .sheet(isPresented: $showQuark) { QuarkBrowserSheet() }
        .sheet(isPresented: $showLogin) { LoginSheet() }
        .sheet(isPresented: $showServer) { ServerSheet() }
        .sheet(isPresented: $showNickname) { NicknameSheet() }
        .sheet(isPresented: $showInviteLink) { InviteLinkSheet() }
        .sheet(isPresented: $showFeedback) { FeedbackSheet() }
        .sheet(isPresented: $showUpdate) { UpdateSheet() }
        .sheet(isPresented: $showDanmakuSources) { DanmakuSourcesSheet() }
        .sheet(isPresented: $showBlockWords) { DanmakuBlockWordsSheet() }
        .sheet(isPresented: $showConvertPicker) { DanmakuConvertPicker() }
        .alert("解散房间？", isPresented: $showOwnerExitConfirm) {
            Button("取消", role: .cancel) {}
            Button("解散房间", role: .destructive) { doLeaveRoom() }
        } message: {
            Text("你是房主，退出会立即销毁房间并让所有成员退出，之后无法再用该房间码重建。")
        }
        .onAppear {
            state.reloadLocalSettings()
            state.reloadAccount()
            // 恢复上次未到期的房间销毁定时器（5 分钟无人的空房间）
            sync.resumePendingDestroyTimers()
            rooms = LocalStore.shared.rooms()
            joined = LocalStore.shared.joinedRooms()
            history = LocalStore.shared.history()
            // 自动检测更新（6 小时节流，发现新版本时轻提示）
            FeedbackHelper.checkForUpdates(manual: false) { _, hasNew in
                updateBadge = FeedbackHelper.badgeText()
                if hasNew { state.toast("发现新版本 \(FeedbackHelper.latestTag)，到「我的 → 检查更新」查看") }
            }
        }
        .onChange(of: state.showingPlayer) { showing in
            if showing { focusedField = nil; BiliSyncApp.dismissKeyboard() }
            // 从播放页回到首页时也刷新房间列表（房间片源可能已在播放中切换过）
            if !showing {
                rooms = LocalStore.shared.rooms()
                joined = LocalStore.shared.joinedRooms()
                history = LocalStore.shared.history()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bilisyncRoomChanged)) { _ in
            // 同步层跟随房间切换到新片源后：即使人还在首页（未进房间/未重进播放页）也立即刷新列表与标题
            rooms = LocalStore.shared.rooms()
            joined = LocalStore.shared.joinedRooms()
        }
        .onChange(of: state.currentRoom) { _ in
            rooms = LocalStore.shared.rooms()
            joined = LocalStore.shared.joinedRooms()
        }
        .onReceive(NotificationCenter.default.publisher(for: .bilisyncOpenJoin)) { note in
            if let q = note.object as? [String: String], let room = q["room"], !room.isEmpty {
                roomCode = room
                handleInvite(room: room, bvid: q["bvid"], page: Int(q["page"] ?? "1") ?? 1, pin: q["pin"] ?? "")
            }
        }
    }

    private func doLeaveRoom() {
        if sync.isOwner {
            sync.leaveAsOwner()
        } else {
            sync.disconnect()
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
        }
    }

    // MARK: 房间页（对齐安卓 Clean 定稿截图5）
    var roomsPage: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
                // Hero 卡（双猫插画 + 粉色柔光晕，安卓端同款）
                ZStack(alignment: .trailing) {
                    LinearGradient(colors: [Theme.surface2, Theme.surface], startPoint: .topLeading, endPoint: .bottomTrailing)
                    GeometryReader { geo in
                        ZStack {
                            RadialGradient(colors: [Color(red: 0.98, green: 0.61, blue: 0.71).opacity(0.20), .clear],
                                           center: UnitPoint(x: 0.72, y: 0.52),
                                           startRadius: 0, endRadius: geo.size.width * 0.55)
                            Image(Theme.isDark ? "HeroCats" : "HeroCatsLight")
                                .resizable().scaledToFit()
                                .frame(width: geo.size.width * 0.42, alignment: .bottom)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("开房间").font(.system(size: 20, weight: .bold)).foregroundColor(Theme.text1)
                        Text("分享房间码，和好友一起看").font(.system(size: 12)).foregroundColor(Theme.text2)
                        Button { showCreate = true } label: {
                            Text("＋ 开房间").font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Theme.onPrimary)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                                .background(Theme.primary).cornerRadius(20)
                        }.padding(.top, 8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                .frame(height: 148)
                .cornerRadius(24)

                // 房间码输入（对齐截图5：# 房码 · 扫码图标 · 加入）
                HStack(spacing: 8) {
                    Text(Theme.sym("number")).font(.system(size: 16)).foregroundColor(Theme.text3)
                    TextField("输入房间码", text: $roomCode)
                        .foregroundColor(Theme.text1).font(.system(size: 14))
                        .focused($focusedField, equals: .roomCode)
                        .disableAutocorrection(true)
                        .autocapitalization(.allCharacters)
                        .onSubmit { focusedField = nil; applyInviteText(roomCode) }
                    Button { focusedField = nil; showInviteLink = true } label: {
                        Text("⌗").font(.system(size: 18)).foregroundColor(Theme.text3)
                            .frame(width: 30, height: 30)
                    }
                    Button("加入") { focusedField = nil; applyInviteText(roomCode) }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(roomCode.isEmpty ? Theme.text3 : Theme.text1)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Theme.surface3.opacity(0.65)).cornerRadius(20)
                        .disabled(roomCode.isEmpty)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(height: 56)
                .background(Theme.surface).cornerRadius(22)


                // 同步状态
                if !state.currentRoom.isEmpty {
                    HStack {
                        Circle().fill(state.connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                        Text("房间 \(state.currentRoom) · \(state.syncStatus)").font(.system(size: 11)).foregroundColor(Theme.text2)
                        Spacer()
                        Button(sync.isOwner ? "解散房间" : "退出") {
                            if sync.isOwner && state.ownerExitConfirm {
                                showOwnerExitConfirm = true
                            } else {
                                doLeaveRoom()
                            }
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

                // 我的房间（对齐截图5：房码 + 标题 + 邀请胶囊 + >，整行点击进入）
                Text("我的房间").font(.system(size: 14, weight: .bold)).foregroundColor(Theme.text1)
                if rooms.isEmpty {
                    Text("还没有房间，点上方「＋ 开房间」开始").font(.system(size: 13)).foregroundColor(Theme.text3)
                        .frame(maxWidth: .infinity).padding(.vertical, 18)
                } else {
                    ForEach(rooms, id: \.code) { r in
                        HStack(spacing: 10) {
                            Text(Theme.sym("number")).font(.system(size: 16)).foregroundColor(Theme.text3)
                                .frame(width: 28, height: 28).background(Theme.surface2).cornerRadius(8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.code).font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text1)
                                Text(r.title.isEmpty ? "房间 \(r.code)" : r.title)
                                    .font(.system(size: 11)).foregroundColor(Theme.text3).lineLimit(1)
                            }
                            Spacer()
                            Button("邀请") { showInviteLink = true }
                                .font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text2)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(Theme.surface3.opacity(0.65)).cornerRadius(16)
                            Text(">").font(.system(size: 14)).foregroundColor(Theme.text3)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .background(Theme.surface).cornerRadius(18)
                        .contentShape(Rectangle())
                        .onTapGesture { enterRoom(r) }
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
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 24)
        }
        // 占满剩余高度并允许纵向滚动：房间超过 4 个时列表可顺畅滑到底部选择后面的房间
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .dismissKeyboardOnScroll()
    }

    // MARK: 片源页（对齐安卓 Clean 定稿截图3）
    var sourcesPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 分段胶囊：视频链接 / 播放历史（标题已由顶部固定标题栏承载，不再重复）
                HStack(spacing: 8) {
                    Chip(text: "视频链接", selected: sourcesChip == 0) { sourcesChip = 0 }
                    Chip(text: "播放历史", selected: sourcesChip == 1) { sourcesChip = 1 }
                }

                if sourcesChip == 0 {
                    // 解析输入行
                    HStack(spacing: 8) {
                        Text(Theme.sym("link")).font(.system(size: 15)).foregroundColor(Theme.text3)
                        TextField("粘贴 B 站链接 / BV 号 / 分享文案", text: $urlText)
                            .foregroundColor(Theme.text1).font(.system(size: 14)).disableAutocorrection(true)
                            .focused($focusedField, equals: .urlText)
                        Button(parsing ? "解析中…" : "解析") { parseAndPlay() }
                            .disabled(parsing || urlText.isEmpty)
                            .font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.onPrimary)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(Theme.primary).cornerRadius(20)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .frame(height: 56)
                    .background(Theme.surface2).cornerRadius(22)

                    // 账号卡
                    HStack(spacing: 12) {
                        Text(Theme.sym("person.crop.circle")).font(.system(size: 18)).foregroundColor(Theme.primary)
                            .frame(width: 34, height: 34).background(Theme.surface2).cornerRadius(10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(state.isLoggedIn ? state.uname : "未登录")
                                .font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text1)
                            Text(state.isLoggedIn ? (state.vipLabel.isEmpty ? "已登录" : "\(state.vipLabel) · 已解锁 1080P+/4K") : "扫码登录可解锁 1080P")
                                .font(.system(size: 11)).foregroundColor(Theme.text3)
                        }
                        Spacer()
                        Button(state.isLoggedIn ? "退出登录" : "扫码登录") { showLogin = true }
                            .font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text1)
                    }
                    .padding(12).background(Theme.surface).cornerRadius(18)

                    // 夸克网盘入口
                    HStack(spacing: 12) {
                        Text(Theme.sym("link")).font(.system(size: 18)).foregroundColor(Theme.text2)
                            .frame(width: 34, height: 34).background(Theme.surface2).cornerRadius(10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("夸克网盘 · 我的网盘")
                                .font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.text1)
                            Text(state.quarkCookie.isEmpty ? "填 Cookie 浏览我的网盘 · 会员满速" : "已填 Cookie · 会员满速取直链")
                                .font(.system(size: 11)).foregroundColor(Theme.text3)
                        }
                        Spacer()
                        Button("打开") { showQuark = true }
                            .font(.system(size: 13, weight: .semibold)).foregroundColor(.blue)
                    }
                    .padding(12).background(Theme.surface).cornerRadius(18)

                    // 最近播放（横版卡片）
                    Text("最近播放").font(.system(size: 16, weight: .bold)).foregroundColor(Theme.text1)
                        .padding(.top, 6)
                    historyCards
                } else {
                    Text("播放历史").font(.system(size: 16, weight: .bold)).foregroundColor(Theme.text1)
                    historyCards
                }
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var historyCards: some View {
        Group {
            if history.isEmpty {
                Text("暂无历史").font(.system(size: 13)).foregroundColor(Theme.text3)
            } else {
                ForEach(history, id: \.bvid) { h in
                    Button { urlText = h.bvid; parseAndPlay() } label: {
                        HStack(spacing: 12) {
                            ZStack(alignment: .bottomTrailing) {
                                AsyncImage(url: URL(string: h.cover)) { ph in
                                    if ph.image != nil { ph.image?.resizable().scaledToFill() }
                                    else { Theme.surface2 }
                                }
                                .frame(width: 112, height: 63).cornerRadius(12).clipped()
                                if h.durationSec > 0 {
                                    Text(fmtTime(Double(h.durationSec)))
                                        .font(.system(size: 10, weight: .medium)).foregroundColor(.white)
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Color.black.opacity(0.7)).cornerRadius(5)
                                        .padding(4)
                                }
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(h.title).font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text1).lineLimit(2)
                                Text("时长 \(fmtTime(Double(h.durationSec)))").font(.system(size: 11)).foregroundColor(Theme.text3)
                            }
                            Spacer()
                        }
                        .padding(10).background(Theme.surface).cornerRadius(20)
                    }
                }
            }
        }
    }

    // MARK: 我的页（对齐安卓 Clean 定稿截图2：外观 / 个人 / 同步与房间 / 账号 分组卡）
    var mePage: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 14) {
                // 外观三档
                Text("外观").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                HStack(spacing: 0) {
                    ForEach(0..<3, id: \.self) { idx in
                        Button {
                            state.setTheme(mode: idx,
                                           systemDark: UITraitCollection.current.userInterfaceStyle == .dark)
                        } label: {
                            Text(["跟随系统", "深色", "浅色"][idx])
                                .font(.system(size: 13, weight: LocalStore.shared.themeMode == idx ? .semibold : .regular))
                                .foregroundColor(LocalStore.shared.themeMode == idx ? Theme.onPrimary : Theme.text2)
                                .frame(maxWidth: .infinity).padding(.vertical, 11)
                                .background(LocalStore.shared.themeMode == idx ? Theme.primary : Color.clear)
                                .cornerRadius(14)
                        }
                    }
                }
                .padding(6).background(Theme.surface).cornerRadius(18)

                // 视频播放（从播放器设置迁入，对齐安卓「我的」页）
                Text("视频播放").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                meCard {
                    meToggleRow(title: "视频解码（软解 / 硬解）", sub: "花屏 / 黑屏 / 卡顿可切软解，下次打开视频生效",
                                on: state.hwdecSoftOnly) {
                        state.hwdecSoftOnly.toggle()
                        LocalStore.shared.setHwdecSoftOnly(state.hwdecSoftOnly)
                        state.toast(state.hwdecSoftOnly ? "已设为软解，下次打开视频生效" : "已设为硬解，下次打开视频生效")
                    }
                }

                // 弹幕
                Text("弹幕").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                meCard {
                    let blockWords = LocalStore.shared.danmakuBlockWords.trimmingCharacters(in: .whitespacesAndNewlines)
                    let blockSummary = BiliDanmaku.parseBlockWords(blockWords).isEmpty ? "未设置" : "\(BiliDanmaku.parseBlockWords(blockWords).count) 个关键词"
                    let convertLabel = ["不转换", "转简体", "转繁体"][min(2, max(0, LocalStore.shared.danmakuConvertMode))]
                    SettingRow(title: "弹幕源", subtitle: "\(LocalStore.shared.enabledDanmakuSourceCount) 个弹幕源 · 夸克影视匹配弹幕") { showDanmakuSources = true }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    SettingRow(title: "屏蔽关键词", subtitle: blockSummary) { showBlockWords = true }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    SettingRow(title: "中文简繁转换", subtitle: "当前：\(convertLabel)") { showConvertPicker = true }
                }

                // 个人
                Text("个人").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                meCard {
                    SettingRow(title: "昵称", subtitle: nil) { showNickname = true }
                }

                // 同步与房间
                Text("同步与房间").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                meCard {
                    SettingRow(title: "同步服务器", subtitle: nil) { showServer = true }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    meToggleRow(title: "房主代取链接下发", sub: "成员可直接加入或复制探针地址",
                                on: state.shareDirectLink) {
                        state.shareDirectLink.toggle()
                        LocalStore.shared.setShareDirectLink(state.shareDirectLink)
                        state.toast(state.shareDirectLink ? "已开启，可复制房链接" : "已关闭，成员只能房码加入")
                    }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    meToggleRow(title: "房主退出二次确认", sub: "点后房间解散提示",
                                on: state.ownerExitConfirm) {
                        state.ownerExitConfirm.toggle()
                        LocalStore.shared.setOwnerExitConfirm(state.ownerExitConfirm)
                        state.toast(state.ownerExitConfirm ? "已开启，房主退出需确认" : "已关闭，房主退出不确认")
                    }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    meToggleRow(title: "进房密码（二重验证）", sub: "新建房间自动生成 4 位进房码，邀请链接自动带上",
                                on: requirePin) {
                        requirePin.toggle()
                        LocalStore.shared.requirePin = requirePin
                        state.toast(requirePin ? "已开启，新建房间自动生成 4 位进房码" : "已关闭，新建房间无需进房码（老房间仍保留原 PIN）")
                    }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    meToggleRow(title: "同步观看", sub: "关闭后本机独立播放，不跟随房间",
                                on: state.syncEnabled) {
                        sync.setSyncEnabled(!state.syncEnabled)
                    }
                    Text("房主离开时房间会解散并通知所有成员一起退出")
                        .font(.system(size: 11)).foregroundColor(Theme.text3)
                        .padding(.leading, 14).padding(.trailing, 12).padding(.bottom, 11)
                }

                // 账号
                Text("账号").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                meCard {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(state.isLoggedIn ? state.uname : "B 站账号")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(state.isLoggedIn ? .red : .blue)
                            Text(state.isLoggedIn ? (state.vipLabel.isEmpty ? "普通账号 · 最高 1080P" : "\(state.vipLabel) · 可观看 1080P+ / 4K") : "未登录 · 最高 720P")
                                .font(.system(size: 11)).foregroundColor(Theme.text3)
                        }
                        Spacer()
                        Button(state.isLoggedIn ? "退出登录" : "扫码登录") { showLogin = true }
                            .font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text2)
                    }
                    .padding(.vertical, 11).padding(.leading, 14).padding(.trailing, 12)
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("夸克网盘").font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1)
                            Text(state.quarkCookie.isEmpty ? "未配置 Cookie · 配置后可播网盘片源" : "Cookie 已配置 · 可播放网盘片源")
                                .font(.system(size: 11)).foregroundColor(Theme.text3)
                        }
                        Spacer()
                        Button("打开") { showQuark = true }
                            .font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text2)
                        Text(">").font(.system(size: 12, weight: .medium)).foregroundColor(Theme.text3)
                            .frame(width: 12, alignment: .trailing)
                    }
                    .padding(.vertical, 11).padding(.leading, 14).padding(.trailing, 12)
                    .contentShape(Rectangle())
                    .onTapGesture { showQuark = true }
                }

                // 反馈与更新
                Text("反馈与更新").font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
                meCard {
                    SettingRow(title: "日志反馈码", subtitle: "报 Bug 时一键复制，自动隐藏 Cookie 等敏感信息") {
                        showFeedback = true
                    }
                    Divider().background(Theme.surface3).padding(.leading, 14)
                    SettingRow(title: "检查更新",
                               subtitle: FeedbackHelper.hasNewVersion ? "\(updateBadge) · 前往发布页下载" : "前往 GitHub 发布页查看最新版本") {
                        showUpdate = true
                        FeedbackHelper.checkForUpdates(manual: true) { _, _ in
                            updateBadge = FeedbackHelper.badgeText()
                        }
                    }
                }

                Text("放映厅 Clean · v\(FeedbackHelper.appVersion)").font(.system(size: 11)).foregroundColor(Theme.text3)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 10)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 24)
        }
        .dismissKeyboardOnScroll()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func meCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(Theme.surface).cornerRadius(18)
    }

    private func meToggleRow(title: String, sub: String, on: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1)
                Text(sub).font(.system(size: 11)).foregroundColor(Theme.text3)
            }
            Spacer()
            Button(action: action) {
                RoundedRectangle(cornerRadius: 13)
                    .fill(on ? Theme.primary : Theme.surface3.opacity(0.85))
                    .frame(width: 46, height: 28)
                    .overlay(
                        Circle().fill(on ? Theme.onPrimary : .white)
                            .frame(width: 22, height: 22)
                            .offset(x: on ? 9 : -9)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 11).padding(.leading, 14).padding(.trailing, 12)
    }

    /// 顶部不透明固定标题栏 + 三栏胶囊导航（放映 / 片源库 / 我的，安卓 TopNav3 同款）。
    /// 浅色纯白/深色深墨，底部分隔线；内容滚动时在栏下沿被实色直接裁切替代，
    /// 不穿透、不与标题重叠（对齐 B 站 / 安卓行为）。
    private func topHeader(safeTop: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: safeTop)
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { idx in
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { tab = idx }
                    } label: {
                        Text(["放映", "片源库", "我的"][idx])
                            .font(.system(size: 14, weight: tab == idx ? .semibold : .regular))
                            .foregroundColor(tab == idx ? Theme.text1 : Theme.text3)
                            .frame(maxWidth: .infinity).padding(.vertical, 9)
                            .background(tab == idx ? Theme.accent.opacity(0.24) : Color.clear)
                            .cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        .background(Theme.surface)
        .overlay(Rectangle().fill(Theme.surface3).frame(height: 1), alignment: .bottom)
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
        let (code, pin) = LocalStore.parseRoomInput(override ?? roomCode)
        guard !code.isEmpty else { return }
        guard LocalStore.isValidRoomCode(code) else {
            state.toast("房间码应为 6 位字母或数字（或 房间码-进房码）")
            return
        }
        if !pin.isEmpty { LocalStore.shared.setRoomPin(code, pin) }
        if LocalStore.shared.isRoomDestroyed(code) {
            state.toast("房间 \(code) 已销毁，无法重建")
            return
        }
        roomCode = code
        LocalStore.shared.addJoinedRoom(code)
        joined = LocalStore.shared.joinedRooms()
        let saved = LocalStore.shared.roomSource(code)
        sync.connect(room: code)
        // 进房先以房间当前的 List/Set 片源为准（不再先把上次保存的旧片源 Set.file/播放出去，
        // 否则会把旧片源重新写进房间，且新源在服务端用户表里残留导致新用户拿到最老的片源）；
        // 仅当房间确实没有在线片源时由 onRoomListWithoutFile 回退到本房间上次保存的片源
        if let src = saved, !src.bvid.isEmpty {
            sync.setRoomFallback(fileId: src.bvid, posSec: src.posMs > 0 ? Double(src.posMs) / 1000.0 : -1)
        }
    }

    func enterRoom(_ r: LocalStore.RoomEntry) {
        focusedField = nil
        BiliSyncApp.dismissKeyboard()
        let code = LocalStore.normRoom(r.code)
        guard LocalStore.isValidRoomCode(code) else {
            state.toast("房间码应为 6 位字母或数字")
            return
        }
        if LocalStore.shared.isRoomDestroyed(code) {
            state.toast("房间 \(code) 已销毁，无法重建")
            return
        }
        roomCode = code
        LocalStore.shared.addJoinedRoom(roomCode, title: r.title)
        joined = LocalStore.shared.joinedRooms()
        sync.connect(room: r.code)
        // 同样以房间当前片源为准，本机记录仅作空房间回退
        if !r.bvid.isEmpty {
            sync.setRoomFallback(fileId: r.bvid, posSec: r.posMs > 0 ? Double(r.posMs) / 1000.0 : -1)
        }
    }

    /// 对齐安卓 applyInviteText：粘贴文本智能识别 bilisync:// 邀请链接 / B站链接 / 纯房间码
    func applyInviteText(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // 1) bilisync://join?room=...&bvid=...&page=...（可能夹在分享文案中）
        if let range = text.range(of: "bilisync://join?") {
            // 只截取合法 URL 字符：分享文案里链接后紧跟中文标点/汉字时不吞进 room 参数
            let tail = String(text[range.lowerBound...])
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?#[]@!$&'()*+,;=%")
            var scalars = String.UnicodeScalarView()
            for sc in tail.unicodeScalars {
                if allowed.contains(sc) { scalars.append(sc) } else { break }
            }
            if let comps = URLComponents(string: String(scalars)), let items = comps.queryItems {
                var q: [String: String] = [:]
                for it in items { q[it.name] = it.value ?? "" }
                let room = q["room"] ?? ""
                let bvid = q["bvid"] ?? ""
                let page = Int(q["page"] ?? "1") ?? 1
                let pin = q["pin"] ?? ""
                handleInvite(room: room, bvid: bvid.isEmpty ? nil : bvid, page: page, pin: pin)
                return
            }
        }
        // 2) B 站链接 / BV 号 / 分享文案：解析即自动建房进房播放（对齐安卓 createRoomFromRawInput）
        if !BiliParser.extractBvidOrEmpty(text).isEmpty {
            urlText = text
            parseAndPlay()
            return
        }
        // 3) 纯房间码或合并口令（RZRW4R-4827）
        joinByCode(code: text)
    }

    func handleInvite(room rawRoom: String, bvid: String?, page: Int, pin: String = "") {
        focusedField = nil
        BiliSyncApp.dismissKeyboard()
        // 统一规范化房间码：去空白+大写，避免带空格的房间码连到另一个空房间（双方互相看不到）
        let room = LocalStore.normRoom(rawRoom)
        guard !room.isEmpty else { return }
        guard LocalStore.isValidRoomCode(room) else {
            state.toast("邀请链接里的房间码无效（应为 6 位字母或数字）")
            return
        }
        // 邀请链接带的 4 位进房 PIN 记到本机，connect 据此拼出真实 Syncplay 房间名
        if pin.count == 4 { LocalStore.shared.setRoomPin(room, pin) }
        if LocalStore.shared.isRoomDestroyed(room) {
            state.toast("房间 \(room) 已销毁，无法重建")
            return
        }
        roomCode = room
        tab = 0
        LocalStore.shared.addJoinedRoom(room)
        joined = LocalStore.shared.joinedRooms()
        // 邀请链接带 bvid 也不再直接解析并发布：进房后以房间当前在线的片源(List/Set)为准，
        // 否则邀请里的旧片源会被重新 Set.file/播放，覆盖房间里已经切换的新片源，
        // 导致房间出现「旧链接/新链接并存」以及新用户仍停在最老片源。
        // 邀请携带的 bvid 仅作为「房间为空」时的回退片源。
        sync.connect(room: room)
        // 回退片源优先用本机记录的房间最新片源；邀请链接里的 bvid 可能还是创房时的旧链接，
        // 只有本机完全没有该房间记录时才拿来兜底，且仅限房间确实无在线片源时才会使用
        if let saved = LocalStore.shared.roomSource(room), !saved.bvid.isEmpty {
            sync.setRoomFallback(fileId: saved.bvid, posSec: saved.posMs > 0 ? Double(saved.posMs) / 1000.0 : -1)
        } else if let b = bvid, !b.isEmpty {
            sync.setRoomFallback(fileId: b, posSec: -1)
        }
    }

    /// 体验片：B 站搜索关键词取第一个视频 → 建房播放（对齐安卓 createRoomWithDemo）
    func createRoomWithDemo(_ keyword: String) {
        state.toast("正在为「\(keyword)」找片源…")
        DispatchQueue.global(qos: .utility).async {
            let bvid = BiliParser.searchFirstVideo(keyword)
            DispatchQueue.main.async {
                guard let bv = bvid else {
                    state.toast("没搜到合适的体验片，请手动粘贴链接")
                    return
                }
                let link = "https://www.bilibili.com/video/\(bv)"
                urlText = link
                tab = 1
                parseAndPlay()
            }
        }
    }

    func handleCreate(room: String, url: String, quark: Bool) {
        roomCode = room
        if quark {
            showQuark = true
            sync.connect(room: room, createAsOwner: true)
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
                    sync.connect(room: room, fileId: res.roomFileId, durationSec: Double(res.durationSec), createAsOwner: true)
                    // 关键：房主本机必须自己 apply 起播（同 QuarkBrowserSheet.playQuark / PlayerView.switchPage）。
                    // publish 只做 Set.file + 下发直链，不会置 showingPlayer、不会起播；
                    // 只 publish 不 apply 时表现就是「点解析后一直停在首页、进不了播放页」。
                    sync.apply(res, autoPlay: true, startPos: 0)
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
                    // 不在房间，或当前只是别人房间的成员：解析新链接即建房（成为房主）。
                    // 否则 publish 的房主门禁会把这次解析直接挡掉，表现为「点解析没反应、进不了房间」。
                    if state.currentRoom.isEmpty || !sync.isOwner {
                        let room = String(format: "%06d", Int.random(in: 100000...999999))
                        state.currentRoom = room
                        roomCode = room
                        sync.connect(room: room, fileId: res.roomFileId, durationSec: Double(res.durationSec), createAsOwner: true)
                    }
                    // 房主本机必须自己 apply：置 showingPlayer 进入播放页并起播（缺这步就是「解析不动」的根因）
                    sync.apply(res, autoPlay: true, startPos: 0)
                    sync.publish(res)
                    saveRoom(state.currentRoom, res)
                    LocalStore.shared.addHistory(LocalStore.HistoryEntry(bvid: res.bvid, title: res.title, cover: res.cover,
                                                                        owner: res.owner, durationSec: res.durationSec,
                                                                        ts: Int64(Date().timeIntervalSince1970 * 1000),
                                                                        room: state.currentRoom))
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
    static let bilisyncRoomChanged = Notification.Name("bilisyncRoomChanged")
}

extension View {
    @ViewBuilder
    func dismissKeyboardOnScroll() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.immediately)
        } else {
            self
        }
    }
}
