import SwiftUI
import UIKit

/**
 * iPad 首页（定稿 §3）
 * - 顶部文字导航：放映 / 片源库 / 我的（替代 iPhone 底部双 Tab）
 * - 放映 Tab：Hero 双卡（开一场放映 + 粘贴码 | 吉祥物插画）+ 历史房间货架 + 继续观看(历史片源)海报墙
 * - 不强调房间：房码只出现在货架元信息行；无房间动态流
 * - 竖屏 iPad / 分屏窄窗口由 BiliSyncApp 分流回 HomeView（compact 版式）
 * - 业务动作与 HomeView 保持同一实现路径（sync.connect / publish / LocalStore），仅容器不同
 */
struct HomePadView: View {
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
    @State private var showDanmakuSources = false
    @State private var showBlockWords = false
    @State private var showConvertPicker = false
    @State private var showOwnerExitConfirm = false
    @State private var showFeedback = false
    @State private var showUpdate = false
    @State private var updateBadge = FeedbackHelper.badgeText()
    @State private var requirePin = LocalStore.shared.requirePin
    @State private var parsing = false
    @State private var rooms: [LocalStore.RoomEntry] = LocalStore.shared.rooms()
    @State private var joined: [LocalStore.JoinedRoom] = LocalStore.shared.joinedRooms()
    @State private var history: [LocalStore.HistoryEntry] = LocalStore.shared.history()
    @FocusState private var focusedField: Field?
    enum Field: Hashable { case roomCode, urlText }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                topNav
                Divider().overlay(Theme.surface3)
                Group {
                    if tab == 0 { fangYingPage }
                    else if tab == 1 { sourcesPage }
                    else { minePage }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showCreate) { CreateRoomSheet(
            onPickLink: { tab = 1 },
            onQuark: { showQuark = true },
            onInviteLink: { applyInviteText($0) },
            onDemo: { createRoomWithDemo($0) },
            onHelp: { state.toast("粘贴 B 站链接 / BV 号，或登录夸克网盘选片；体验片会自动搜索 B 站免费视频") }
        ) }
        .sheet(isPresented: $showQuark) { QuarkBrowserSheet() }
        .sheet(isPresented: $showChat) { ChatSheet() }
        .sheet(isPresented: $showLogin) { LoginSheet() }
        .sheet(isPresented: $showServer) { ServerSheet() }
        .sheet(isPresented: $showNickname) { NicknameSheet() }
        .sheet(isPresented: $showInviteLink) { InviteLinkSheet() }
        .sheet(isPresented: $showSettings) { MoreSettingsSheet() }
        .sheet(isPresented: $showDanmakuSources) { DanmakuSourcesSheet() }
        .sheet(isPresented: $showBlockWords) { DanmakuBlockWordsSheet() }
        .sheet(isPresented: $showConvertPicker) { DanmakuConvertPicker() }
        .sheet(isPresented: $showFeedback) { FeedbackSheet() }
        .sheet(isPresented: $showUpdate) { UpdateSheet() }
        .alert("解散房间？", isPresented: $showOwnerExitConfirm) {
            Button("取消", role: .cancel) {}
            Button("解散房间", role: .destructive) { doLeaveRoom() }
        } message: {
            Text("你是房主，退出会立即销毁房间并让所有成员退出，之后无法再用该房间码重建。")
        }
        .onAppear {
            state.reloadLocalSettings()
            state.reloadAccount()
            sync.resumePendingDestroyTimers()
            reloadLocal()
            // 自动检测更新（FeedbackHelper 内部 6 小时节流），发现新版本轻提示，与 iPhone 端一致
            FeedbackHelper.checkForUpdates(manual: false) { _, hasNew in
                updateBadge = FeedbackHelper.badgeText()
                if hasNew { state.toast("发现新版本 \(FeedbackHelper.latestTag)，到「我的 → 检查更新」查看") }
            }
        }
        .onChange(of: state.showingPlayer) { showing in
            if showing { focusedField = nil; BiliSyncApp.dismissKeyboard() }
            if !showing { reloadLocal() }
        }
        .onChange(of: state.currentRoom) { _ in reloadLocal() }
        .onReceive(NotificationCenter.default.publisher(for: .bilisyncRoomChanged)) { _ in reloadLocal() }
        .onReceive(NotificationCenter.default.publisher(for: .bilisyncOpenJoin)) { note in
            if let q = note.object as? [String: String], let room = q["room"], !room.isEmpty {
                roomCode = room
                handleInvite(room: room, bvid: q["bvid"], page: Int(q["page"] ?? "1") ?? 1, pin: q["pin"] ?? "")
            }
        }
    }

    private func reloadLocal() {
        rooms = LocalStore.shared.rooms()
        joined = LocalStore.shared.joinedRooms()
        history = LocalStore.shared.history()
    }

    // MARK: - 顶部导航

    private var topNav: some View {
        GeometryReader { geo in
            // 窗口越窄，右侧状态区越紧凑：否则居中的三栏标题会和「房间胶囊 + 成员头像」重叠
            let w = geo.size.width
            let tight = w < 940
            let avatars = w < 860 ? 2 : 3
            return ZStack {
                // 三栏标题按整行宽度严格居中（原来 tabs 和状态控件同处一个 HStack、
                // 中间只有一个 Spacer，标题组整组被顶到最左，看着就是没居中）
                HStack(spacing: tight ? 26 : 38) {
                    navTab(0, title: "放映")
                    navTab(1, title: "片源库")
                    navTab(2, title: "我的")
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .overlay(alignment: .trailing) {
                HStack(spacing: tight ? 8 : 12) {
                    if !state.currentRoom.isEmpty {
                        Button { showChat = true } label: {
                            HStack(spacing: 6) {
                                Circle().fill(state.connected ? Theme.success : Theme.warning).frame(width: 7, height: 7)
                                if !tight {
                                    Text("房间 \(state.currentRoom)").font(.system(size: 11)).foregroundColor(Theme.text2)
                                }
                            }
                            .padding(.horizontal, tight ? 8 : 12).padding(.vertical, 6)
                            .background(Theme.surface2).cornerRadius(16)
                        }
                        .buttonStyle(.plain)
                    }
                    if !state.users.isEmpty {
                        Button { showChat = true } label: {
                            HStack(spacing: 4) {
                                ForEach(state.users.prefix(avatars), id: \.self) { u in
                                    Text(String(u.prefix(1))).font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(u == state.roomOwner ? Theme.onPrimary : Theme.text1)
                                        .frame(width: 26, height: 26)
                                        .background(u == state.roomOwner ? Theme.success.opacity(0.85) : Theme.surface2)
                                        .clipShape(Circle())
                                }
                                if state.users.count > avatars {
                                    Text("+\(state.users.count - avatars)").font(.system(size: 11)).foregroundColor(Theme.text3)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 52)
        .padding(.horizontal, padX)
    }

    private func navTab(_ idx: Int, title: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { tab = idx }
        } label: {
            Text(title)
                .font(.system(size: tab == idx ? 20 : 17, weight: tab == idx ? .bold : .medium))
                .foregroundColor(tab == idx ? Theme.text1 : Theme.text3)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 放映 Tab（Hero + 货架）

    // MARK: - iPad 版式基线
    // 整页只允许一套数值：左右边距对称、列缝/块内缝/区块缝分级、字号只用 5 级。
    // 之前 padX=24 而卡内 22/18/14 混用 → 文字右滑出现三条左线；右卡用
    // frame(maxWidth:.infinity, alignment:.trailing) 吞掉 HStack 剩余空隙 → 实测
    // 「两卡之间 152px、右卡到屏幕右边 280px」，且两卡不等高（190 vs 278）底部参差，
    // 这就是"卡片贴边、缝隙不对"的全部来源。
    private let padX: CGFloat = 28
    private let colGap: CGFloat = 16
    private let sectionGap: CGFloat = 26
    private let blockGap: CGFloat = 12
    private let cardInset: CGFloat = 18
    private let cardRadius: CGFloat = 16
    private let shelfCardW: CGFloat = 224
    private var shelfCardH: CGFloat { shelfCardW * 9 / 16 }
    private let heroColW: CGFloat = 300
    private let heroRowH: CGFloat = 236

    /// 跨房间历史可能同 bvid 多条：LocalStore 的去重键是 (bvid, room)，而这里取全量，
    /// ForEach(id: \.bvid) 出现重复 id 会让网格错位/丢条目（"乱飞"的另一半成因）
    private func distinctHistory(_ limit: Int) -> [LocalStore.HistoryEntry] {
        var seen = Set<String>()
        var out: [LocalStore.HistoryEntry] = []
        for h in history where !seen.contains(h.bvid) {
            seen.insert(h.bvid); out.append(h)
            if out.count >= limit { break }
        }
        return out
    }

    private var fangYingPage: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: sectionGap) {
                // 标题块自己管间距（原来的 .padding(.top, -14) 是把副标硬拽上去的）
                VStack(alignment: .leading, spacing: 4) {
                    Text("一起看电影")
                        .font(.system(size: 26, weight: .bold)).foregroundColor(Theme.text1)
                    Text("选一部片，把房间码发给朋友")
                        .font(.system(size: 13)).foregroundColor(Theme.text2)
                }

                heroRow

                VStack(alignment: .leading, spacing: blockGap) {
                    shelfHeader("历史房间")
                    roomShelf
                }

                VStack(alignment: .leading, spacing: blockGap) {
                    shelfHeader("继续观看 · 历史片源")
                    historyShelf
                }

                if state.connected && state.roomListWithoutFile && !state.showingPlayer {
                    waitingBanner
                }
            }
            .padding(.horizontal, padX)
            .padding(.vertical, 20)
            .frame(maxWidth: 1180)                       // 去掉 alignment: .leading → 左右留白对称
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .dismissKeyboardOnScroll()
    }

    private var heroRow: some View {
        HStack(alignment: .top, spacing: colGap) {
            VStack(alignment: .leading, spacing: blockGap) {
                Button { showCreate = true } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Spacer(minLength: 8)
                        Text("开一场放映")
                            .font(.system(size: 22, weight: .bold)).foregroundColor(Theme.text1)
                        Text("粘贴 B站链接或从夸克选片 → 自动建房")
                            .font(.system(size: 12)).foregroundColor(Theme.text2)
                        Text("＋ 开一场放映")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.onPrimary)
                            .padding(.horizontal, 22).padding(.vertical, 11)
                            .background(Theme.primary).cornerRadius(999)
                            .padding(.top, 8)
                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.horizontal, cardInset)
                    .background(
                        LinearGradient(colors: [Theme.surface2, Theme.surface],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .cornerRadius(16)
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.surface3, lineWidth: 1))
                }
                .buttonStyle(.plain)

                // 全宽粘贴框：房间码 / 邀请链接 / B站链接 三合一识别（applyInviteText）
                HStack(spacing: 8) {
                    TextField("🔗 粘贴房间码 / 邀请链接 / B站链接", text: $roomCode)
                        .foregroundColor(Theme.text1).font(.system(size: 14))
                        .focused($focusedField, equals: .roomCode)
                        .disableAutocorrection(true)
                        .onSubmit { focusedField = nil; applyInviteText(roomCode) }
                    Button("加入") { focusedField = nil; applyInviteText(roomCode) }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(roomCode.isEmpty ? Theme.text3 : Theme.text1)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .background(Theme.surface2).cornerRadius(999)
                        .disabled(roomCode.isEmpty)
                }
                .padding(.horizontal, cardInset).padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(Theme.surface).cornerRadius(cardRadius)
                .overlay(RoundedRectangle(cornerRadius: cardRadius).stroke(Theme.surface3, lineWidth: 1))
            }
            .frame(maxWidth: .infinity, alignment: .top)

            // 右卡：浅色用「抠掉粉底」的双猫、深色用「抠掉白底」的双猫。
            // 贴图已透明 → 不再有粉/白方块；宽度固定且高度与左列严格相等，
            // 富余宽度全部归左列 → 缝隙=colGap、右留白=padX，两侧对称。
            heroCatCard
                .frame(width: heroColW, height: heroRowH)
        }
        .frame(height: heroRowH, alignment: .top)
    }

    private var heroCatCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cardRadius)
                .fill(Theme.surface)
                .overlay(RoundedRectangle(cornerRadius: cardRadius).stroke(Theme.surface3, lineWidth: 1))
            Image(Theme.isDark ? "HeroCats" : "HeroCatsLight")
                .resizable().interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .padding(cardInset)
        }
    }

    private func shelfHeader(_ title: String) -> some View {
        Text(title).font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text1)
    }

    /// 历史房间货架：「我的房间 + 历史加入」合并去重，销毁房间不展示，房码退居元信息行。
    /// 卡片宽度固定 shelfCardW、间距固定 colGap —— 之前标题不限宽会把卡片撑长，缝隙随标题长短忽大忽小
    private var roomShelf: some View {
        let merged = mergeRoomShelves()
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: colGap) {
                ForEach(merged, id: \.code) { entry in
                    roomCard(entry)
                }
                newRoomCard
            }
        }
    }

    private struct RoomShelfEntry {
        let code: String
        let title: String
        let bvid: String
        let cover: String
    }

    /// 房间封面：真实封面优先 ——
    /// 1) 夸克片源先查本地刮削封面缓存（quark_covers，路径以 / 开头）→ 2) B 站历史封面（// 补 https:）
    /// → 3) 房间最近历史片源封面；都没有返回空串走生成式封面兜底。
    private func roomCoverURL(bvid: String, code: String) -> String {
        func norm(_ s: String) -> String { s.hasPrefix("//") ? "https:" + s : s }
        if !bvid.isEmpty {
            if let local = LocalStore.shared.quarkCoverPath(bvid: bvid) { return local }
            if let h = history.first(where: { $0.bvid == bvid && !$0.cover.isEmpty }) { return norm(h.cover) }
        }
        if let h = history.first(where: { ($0.room ?? "") == code && !$0.cover.isEmpty }) { return norm(h.cover) }
        // 房间历史是夸克片源（cover 字段为空）时，仍可命中本地夸克封面缓存
        if let h = history.first(where: { ($0.room ?? "") == code && $0.bvid.hasPrefix("quark|") }),
           let local = LocalStore.shared.quarkCoverPath(bvid: h.bvid) { return local }
        return ""
    }

    /// 历史片源条目封面：夸克优先本地缓存图，其余 B 站封面
    private func historyCover(_ h: LocalStore.HistoryEntry) -> String {
        if let local = LocalStore.shared.quarkCoverPath(bvid: h.bvid) { return local }
        return h.cover.hasPrefix("//") ? "https:" + h.cover : h.cover
    }

    private func mergeRoomShelves() -> [RoomShelfEntry] {
        var out: [RoomShelfEntry] = []
        var seen = Set<String>()
        for r in rooms {
            let code = LocalStore.normRoom(r.code)
            guard !seen.contains(code), !LocalStore.shared.isRoomDestroyed(code) else { continue }
            seen.insert(code)
            out.append(RoomShelfEntry(code: code, title: r.title.isEmpty ? "房间 \(code)" : r.title, bvid: r.bvid,
                                      cover: roomCoverURL(bvid: r.bvid, code: code)))
        }
        for j in joined {
            let code = LocalStore.normRoom(j.code)
            guard !seen.contains(code), !LocalStore.shared.isRoomDestroyed(code) else { continue }
            seen.insert(code)
            out.append(RoomShelfEntry(code: code, title: j.title.isEmpty ? "房间 \(code)" : j.title, bvid: "",
                                      cover: roomCoverURL(bvid: "", code: code)))
        }
        return out
    }

    // MARK: - 历史房间生成式封面（成熟方案：真实封面优先 + 确定性渐变 + 首字标识兜底）
    // 参考 Notion/Linear 的 generative cover：用稳定哈希（不能 String.hashValue，跨启动随机）
    // 从调色板取一组双色渐变 + 柔和光斑 + 首字大字标，保证没有封面的房间也有辨识度、不撞脸。

    private static let roomCoverPalettes: [[Color]] = [
        [Color(red: 0.20, green: 0.36, blue: 0.86), Color(red: 0.46, green: 0.24, blue: 0.78)],
        [Color(red: 0.09, green: 0.55, blue: 0.62), Color(red: 0.15, green: 0.28, blue: 0.72)],
        [Color(red: 0.84, green: 0.32, blue: 0.48), Color(red: 0.92, green: 0.56, blue: 0.24)],
        [Color(red: 0.88, green: 0.44, blue: 0.20), Color(red: 0.62, green: 0.22, blue: 0.46)],
        [Color(red: 0.36, green: 0.30, blue: 0.86), Color(red: 0.13, green: 0.56, blue: 0.74)],
        [Color(red: 0.12, green: 0.60, blue: 0.44), Color(red: 0.09, green: 0.37, blue: 0.52)]
    ]

    private func roomCoverPalette(_ seed: String) -> [Color] {
        var h: UInt64 = 5381
        for u in seed.unicodeScalars { h = ((h << 5) &+ h) &+ UInt64(u.value) }
        return Self.roomCoverPalettes[Int(h % UInt64(Self.roomCoverPalettes.count))]
    }

    private func roomCoverArt(_ e: RoomShelfEntry) -> some View {
        let cols = roomCoverPalette(e.code)
        let trimmed = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = trimmed.isEmpty ? String(e.code.prefix(1)) : String(trimmed.prefix(1))
        return ZStack {
            LinearGradient(colors: cols, startPoint: .topLeading, endPoint: .bottomTrailing)
            // 柔和光斑：让纯渐变有层次，不像占位色块
            Circle().fill(Color.white.opacity(0.16))
                .frame(width: 120, height: 120).blur(radius: 30)
                .offset(x: 62, y: -38)
            Circle().fill(Color.black.opacity(0.22))
                .frame(width: 150, height: 150).blur(radius: 40)
                .offset(x: -74, y: 48)
            Text(initial)
                .font(.system(size: 62, weight: .heavy))
                .foregroundColor(.white.opacity(0.92))
                .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
            if !e.cover.isEmpty {
                if e.cover.hasPrefix("/") {
                    // 夸克本地缓存封面（Documents/quark_covers/<fid>.jpg）
                    if let ui = UIImage(contentsOfFile: e.cover) {
                        Image(uiImage: ui).resizable().aspectRatio(contentMode: .fill)
                            .accessibilityHidden(true)
                    }
                } else if let url = URL(string: e.cover) {
                    AsyncImage(url: url) { phase in
                        if let img = phase.image {
                            img.resizable().aspectRatio(contentMode: .fill).accessibilityHidden(true)
                        } else {
                            Color.clear   // 加载中/失败保留生成式封面
                        }
                    }
                }
            }
            // 底部轻压暗，保证左上角状态胶囊与底部边缘都干净
            LinearGradient(colors: [.clear, .black.opacity(0.28)], startPoint: .center, endPoint: .bottom)
        }
        .frame(width: shelfCardW, height: shelfCardH)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func roomCard(_ e: RoomShelfEntry) -> some View {
        Button {
            focusedField = nil
            BiliSyncApp.dismissKeyboard()
            enterRoomByCode(code: e.code, savedBvid: e.bvid)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                roomCoverArt(e)
                    .overlay(alignment: .topLeading) {
                        if state.currentRoom == e.code {
                            Text(state.connected ? "放映中" : "已加入")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(Theme.onPrimary)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Theme.success).cornerRadius(10)
                                .padding(8)
                        }
                    }
                Text(e.title).font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1).lineLimit(1)
                Text("房码 \(e.code)")
                    .font(.system(size: 12)).foregroundColor(Theme.text3).lineLimit(1)
            }
            .frame(width: shelfCardW, alignment: .leading)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("历史房间，\(e.title)，房码 \(e.code)" +
            (state.currentRoom == e.code ? (state.connected ? "，放映中" : "，已加入") : ""))
    }

    private var newRoomCard: some View {
        Button { showCreate = true } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Theme.surface3, style: StrokeStyle(lineWidth: 1.2, dash: [5]))
                        .background(Theme.surface2.clipShape(RoundedRectangle(cornerRadius: 12)))
                    Text("＋ 新建").font(.system(size: 13)).foregroundColor(Theme.text3)
                }
                .frame(width: shelfCardW, height: shelfCardH)
                Text("新房间").font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1).lineLimit(1)
                Text("创建并发布片源").font(.system(size: 12)).foregroundColor(Theme.text3).lineLimit(1)
            }
            .frame(width: shelfCardW, alignment: .leading)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("新建房间")
    }

    /// 继续观看：历史片源 16:9 横版封面墙（数据源 LocalStore.history()，点封面重播，行为同 iPhone 版）
    private var historyShelf: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: colGap) {
                ForEach(distinctHistory(12), id: \.bvid) { h in
                    posterCard(h)
                }
                parseCard
            }
        }
    }

    private func posterCard(_ h: LocalStore.HistoryEntry) -> some View {
        let coverStr = historyCover(h)
        return Button {
            focusedField = nil
            BiliSyncApp.dismissKeyboard()
            urlText = h.bvid
            parseAndPlay()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottom) {
                    if coverStr.hasPrefix("/"), let ui = UIImage(contentsOfFile: coverStr) {
                        Image(uiImage: ui).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: shelfCardW, height: shelfCardH)
                            .clipped()
                    } else {
                        AsyncImage(url: URL(string: coverStr)) { phase in
                            switch phase {
                            case .success(let img):
                                img.resizable().aspectRatio(contentMode: .fill)
                            default:
                                LinearGradient(colors: [Theme.surface2, Theme.surface],
                                               startPoint: .topLeading, endPoint: .bottomTrailing)
                            }
                        }
                        .frame(width: shelfCardW, height: shelfCardH)
                        .clipped()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(h.title)
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                        Text(h.owner)
                            .font(.system(size: 10)).foregroundColor(.white.opacity(0.75)).lineLimit(1)
                    }
                    .padding(.horizontal, 10).padding(.bottom, 8)
                    .frame(width: shelfCardW, alignment: .bottomLeading)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .center, endPoint: .bottom))
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                Text(h.durationSec > 0 ? fmtTime(Double(h.durationSec)) : "B站")
                    .font(.system(size: 10.5)).foregroundColor(Theme.text3)
            }
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("历史片源，\(h.title)" + (h.owner.isEmpty ? "" : "，\(h.owner)"))
    }

    private var parseCard: some View {
        Button { withAnimation(Theme.Motion.ui) { tab = 1 } } label: {
            VStack(alignment: .leading, spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Theme.surface3, style: StrokeStyle(lineWidth: 1.2, dash: [5]))
                        .background(Theme.surface2.clipShape(RoundedRectangle(cornerRadius: 12)))
                    Text("＋ 粘贴 B站\n链接解析").font(.system(size: 12)).foregroundColor(Theme.text3)
                        .multilineTextAlignment(.center)
                }
                .frame(width: shelfCardW, height: shelfCardH)
                Text("解析新片源").font(.system(size: 12, weight: .semibold)).foregroundColor(Theme.text1).lineLimit(1)
                Text("B站 / 夸克网盘").font(.system(size: 10.5)).foregroundColor(Theme.text3).lineLimit(1)
            }
            .frame(width: shelfCardW, alignment: .leading)
        }
        .buttonStyle(.pressable)
        .accessibilityLabel("解析新片源")
    }

    private var waitingBanner: some View {
        HStack(spacing: 10) {
            ProgressView().tint(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("已加入房间 \(state.currentRoom)，等待房主发布片源…")
                    .font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text1)
                Text("房主在「＋开一场放映」或播放页「换源」选片后，本机会自动打开播放器")
                    .font(.system(size: 11)).foregroundColor(Theme.text3)
            }
            Spacer()
        }
        .padding(14).background(Theme.surface2).cornerRadius(14)
    }

    // MARK: - 片源库 Tab

    private var sourcesPage: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: sectionGap) {
                Text("片源库").font(.system(size: 26, weight: .bold)).foregroundColor(Theme.text1)

                HStack(alignment: .top, spacing: colGap) {
                    // B站解析 + 账号 + 夸克（左列）
                    VStack(alignment: .leading, spacing: blockGap) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("解析播放").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text1)
                            TextField("粘贴 B站链接 / BV 号 / 分享文案", text: $urlText)
                                .foregroundColor(Theme.text1).font(.system(size: 14))
                                .focused($focusedField, equals: .urlText)
                                .disableAutocorrection(true)
                                .onSubmit { focusedField = nil; parseAndPlay() }
                                .padding(12).background(Theme.surface2).cornerRadius(12)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.surface3, lineWidth: 1))
                            Button {
                                focusedField = nil
                                parseAndPlay()
                            } label: {
                                Text(parsing ? "解析中…" : "解析播放")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(parsing || urlText.isEmpty ? Theme.text3 : Theme.onPrimary)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(parsing || urlText.isEmpty ? Theme.surface2 : Theme.primary)
                                    .cornerRadius(12)
                            }
                            .disabled(parsing || urlText.isEmpty)
                            Text("登录后可解锁 1080P / 大会员 4K")
                                .font(.system(size: 12)).foregroundColor(Theme.text3)
                        }
                        .padding(cardInset).background(Theme.surface).cornerRadius(cardRadius)
                        .overlay(RoundedRectangle(cornerRadius: cardRadius).stroke(Theme.surface3, lineWidth: 1))

                        Button { showLogin = true } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(state.isLoggedIn ? state.uname : "未登录")
                                        .font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1)
                                    Text(state.isLoggedIn ? (state.vipLabel.isEmpty ? "已登录" : "\(state.vipLabel) · 已解锁 1080P+/4K") : "扫码登录可解锁 1080P")
                                        .font(.system(size: 12)).foregroundColor(Theme.text3)
                                }
                                Spacer()
                                Text("›").foregroundColor(Theme.text3)
                            }
                            .padding(cardInset).background(Theme.surface).cornerRadius(cardRadius)
                        }
                        .buttonStyle(.plain)

                        Button { showQuark = true } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("夸克网盘 · 我的网盘").font(.system(size: 14, weight: .medium)).foregroundColor(Theme.text1)
                                    Text(state.quarkCookie.isEmpty ? "填 Cookie 浏览我的网盘 · 会员满速" : "已填 Cookie · 会员满速取直链")
                                        .font(.system(size: 12)).foregroundColor(Theme.text3)
                                }
                                Spacer()
                                Text("›").foregroundColor(Theme.text3)
                            }
                            .padding(cardInset).background(Theme.surface).cornerRadius(cardRadius)
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(width: 380)

                    // 全部历史海报墙（右列）
                    VStack(alignment: .leading, spacing: blockGap) {
                        Text("全部播放历史").font(.system(size: 15, weight: .semibold)).foregroundColor(Theme.text1)
                        if history.isEmpty {
                            Text("暂无历史 · 解析一部片开始").font(.system(size: 12)).foregroundColor(Theme.text3)
                                .padding(.vertical, 30)
                        } else {
                            // 列宽固定成封面宽。原来 .adaptive(minimum: 216) 会把每格拉伸到 ≥216
                            // （右列 786pt 时每格约 252），而 posterCard 内部写死 216 宽
                            // → 每格右侧留空洞，卡片阶梯散布，这就是「历史播放记录乱飞」的主因。
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: shelfCardW, maximum: shelfCardW),
                                                         spacing: colGap)],
                                      alignment: .leading, spacing: colGap) {
                                ForEach(distinctHistory(24), id: \.bvid) { h in
                                    posterCard(h)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, padX).padding(.vertical, 20)
            .frame(maxWidth: 1180)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .dismissKeyboardOnScroll()
    }

    // MARK: - 我的 Tab

    // 统一分组卡片 / 分组标题 / 开关行：字号与左对齐线与 iPhone「我的」页完全一致（Clean 规范）
    private func padMeTitle(_ title: String) -> some View {
        Text(title).font(.system(size: 12)).foregroundColor(Theme.text3).padding(.leading, 14)
    }

    private func padMeCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(Theme.surface).cornerRadius(16)
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.surface3, lineWidth: 1))
    }

    private func padMeDivider() -> some View {
        Divider().background(Theme.surface3).padding(.leading, 14)
    }

    private func padMeToggleRow(title: String, sub: String, on: Bool, action: @escaping () -> Void) -> some View {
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

    private var minePage: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("我的").font(.system(size: 26, weight: .heavy)).foregroundColor(Theme.text1)

                // 当前房间状态（iPad 上房间信息收敛在此处，不在首页强调）
                if !state.currentRoom.isEmpty {
                    VStack(spacing: 10) {
                        HStack {
                            Circle().fill(state.connected ? Theme.success : Theme.warning).frame(width: 8, height: 8)
                            Text("房间 \(state.currentRoom) · \(state.syncStatus)")
                                .font(.system(size: 13)).foregroundColor(Theme.text2)
                            Spacer()
                            Button(sync.isOwner ? "解散房间" : "退出") {
                                if sync.isOwner && state.ownerExitConfirm {
                                    showOwnerExitConfirm = true
                                } else {
                                    doLeaveRoom()
                                }
                            }
                            .font(.system(size: 13, weight: .semibold)).foregroundColor(.red)
                        }
                        if !state.users.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(state.users, id: \.self) { u in
                                    Text(u).font(.system(size: 12)).foregroundColor(Theme.text1)
                                        .padding(.horizontal, 10).padding(.vertical, 5)
                                        .background(Theme.surface2).cornerRadius(12)
                                }
                                Spacer()
                            }
                        }
                    }
                    .padding(16).background(Theme.surface).cornerRadius(16)
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.surface3, lineWidth: 1))
                }

                // 外观三档
                padMeTitle("外观")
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
                .padding(6).background(Theme.surface).cornerRadius(16)
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.surface3, lineWidth: 1))

                // 视频播放（软解/硬解，与 iPhone 一致）
                padMeTitle("视频播放")
                padMeCard {
                    padMeToggleRow(title: "视频解码（软解 / 硬解）", sub: "花屏 / 黑屏 / 卡顿可切软解，下次打开视频生效",
                                   on: state.hwdecSoftOnly) {
                        state.hwdecSoftOnly.toggle()
                        LocalStore.shared.setHwdecSoftOnly(state.hwdecSoftOnly)
                        state.toast(state.hwdecSoftOnly ? "已设为软解，下次打开视频生效" : "已设为硬解，下次打开视频生效")
                    }
                }

                // 个人
                padMeTitle("个人")
                padMeCard {
                    SettingRow(title: "昵称", subtitle: state.nickname.isEmpty ? "点击设置房间内显示的名字" : "当前：\(state.nickname)") { showNickname = true }
                }

                // 同步与房间
                padMeTitle("同步与房间")
                padMeCard {
                    SettingRow(title: "同步服务器", subtitle: "\(state.syncHost):\(LocalStore.syncPort)（\(state.syncHost == LocalStore.defaultSyncHost ? "公共" : "自建")）· 点击修改") { showServer = true }
                    padMeDivider()
                    padMeToggleRow(title: "房主代取链下发", sub: "成员免各自解析，可直接加入或复制探针地址",
                                   on: state.shareDirectLink) {
                        state.shareDirectLink.toggle()
                        LocalStore.shared.setShareDirectLink(state.shareDirectLink)
                        state.toast(state.shareDirectLink ? "已开启房主代取链下发" : "已关闭，成员各自解析")
                    }
                    padMeDivider()
                    padMeToggleRow(title: "房主退出二次确认", sub: "退出会解散房间并踢出成员，防误触",
                                   on: state.ownerExitConfirm) {
                        state.ownerExitConfirm.toggle()
                        LocalStore.shared.setOwnerExitConfirm(state.ownerExitConfirm)
                        state.toast(state.ownerExitConfirm ? "已开启房主退出二次确认" : "已关闭房主退出二次确认")
                    }
                    padMeDivider()
                    padMeToggleRow(title: "进房密码（二重验证）", sub: "新建房间自动生成 4 位进房码，邀请链接自动带上",
                                   on: requirePin) {
                        requirePin.toggle()
                        LocalStore.shared.requirePin = requirePin
                        state.toast(requirePin ? "已开启，新建房间自动生成 4 位进房码" : "已关闭，新建房间无需进房码（老房间仍保留原 PIN）")
                    }
                    padMeDivider()
                    padMeToggleRow(title: "同步观看", sub: "关闭后本机独立播放，不跟随房间",
                                   on: state.syncEnabled) {
                        sync.setSyncEnabled(!state.syncEnabled)
                    }
                    padMeDivider()
                    Text("房主离开时房间会解散并通知所有成员一起退出")
                        .font(.system(size: 11)).foregroundColor(Theme.text3)
                        .padding(.leading, 14).padding(.trailing, 12).padding(.bottom, 11)
                }

                // 弹幕（对齐 iPhone「我的」页与安卓）
                padMeTitle("弹幕")
                padMeCard {
                    let blockWords = BiliDanmaku.parseBlockWords(LocalStore.shared.danmakuBlockWords)
                    let convertLabel = ["不转换", "转简体", "转繁体"][min(2, max(0, LocalStore.shared.danmakuConvertMode))]
                    SettingRow(title: "弹幕源", subtitle: "\(LocalStore.shared.enabledDanmakuSourceCount) 个弹幕源 · 夸克影视匹配弹幕") { showDanmakuSources = true }
                    padMeDivider()
                    SettingRow(title: "屏蔽关键词", subtitle: blockWords.isEmpty ? "未设置" : "\(blockWords.count) 个关键词") { showBlockWords = true }
                    padMeDivider()
                    SettingRow(title: "中文简繁转换", subtitle: "当前：\(convertLabel)") { showConvertPicker = true }
                }

                // 账号与更多
                padMeTitle("账号与更多")
                padMeCard {
                    SettingRow(title: "夸克网盘", subtitle: state.quarkCookie.isEmpty ? "填 Cookie 浏览我的网盘 · 会员满速" : "已填 Cookie · 点击浏览我的网盘 · 会员满速") { showQuark = true }
                    padMeDivider()
                    SettingRow(title: "更多设置", subtitle: "画质 / 解码 / 弹幕 / 账号") { showSettings = true }
                    padMeDivider()
                    SettingRow(title: "邀请链接", subtitle: "生成 bilisync:// 邀请链接发给朋友") { showInviteLink = true }
                    padMeDivider()
                    SettingRow(title: "房间聊天", subtitle: state.currentRoom.isEmpty ? "进房后可在此聊天" : "房间 \(state.currentRoom)") { showChat = true }
                }

                // 反馈与更新（与 iPhone「我的」页同一组入口、同一个 FeedbackHelper）
                padMeTitle("反馈与更新")
                padMeCard {
                    SettingRow(title: "日志反馈码", subtitle: "报 Bug 时一键复制，自动隐藏 Cookie 等敏感信息") { showFeedback = true }
                    padMeDivider()
                    SettingRow(title: "检查更新",
                               subtitle: FeedbackHelper.hasNewVersion ? "\(updateBadge) · 前往发布页下载" : "前往 GitHub 发布页查看最新版本") {
                        showUpdate = true
                        FeedbackHelper.checkForUpdates(manual: true) { _, _ in
                            updateBadge = FeedbackHelper.badgeText()
                        }
                    }
                }

                Text("放映厅 Clean · v\(FeedbackHelper.appVersion)")
                    .font(.system(size: 11)).foregroundColor(Theme.text3)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .dismissKeyboardOnScroll()
    }

    // MARK: - 业务动作（与 HomeView 同路径：协议层 / 存储层零改动）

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
        reloadLocal()
    }

    private func enterRoomByCode(code raw: String, savedBvid: String) {
        BiliSyncApp.dismissKeyboard()
        let code = LocalStore.normRoom(raw)
        guard LocalStore.isValidRoomCode(code) else {
            state.toast("房间码应为 6 位字母或数字")
            return
        }
        if LocalStore.shared.isRoomDestroyed(code) {
            state.toast("房间 \(code) 已销毁，无法重建")
            return
        }
        roomCode = code
        LocalStore.shared.addJoinedRoom(code)
        reloadLocal()
        sync.connect(room: code)
        // 进房以房间当前在线片源为准，本机记录仅作空房间回退（与 HomeView 一致）
        let bvid = savedBvid.isEmpty ? (LocalStore.shared.roomSource(code)?.bvid ?? "") : savedBvid
        if !bvid.isEmpty, let src = LocalStore.shared.roomSource(code) {
            sync.setRoomFallback(fileId: src.bvid, posSec: src.posMs > 0 ? Double(src.posMs) / 1000.0 : -1)
        } else if !savedBvid.isEmpty {
            sync.setRoomFallback(fileId: savedBvid, posSec: -1)
        }
    }

    /// 与 HomeView.applyInviteText 一致：bilisync:// 邀请链接 / B站链接 / 纯房间码 三合一识别
    private func applyInviteText(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let range = text.range(of: "bilisync://join?") {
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
        if !BiliParser.extractBvidOrEmpty(text).isEmpty {
            urlText = text
            tab = 1
            parseAndPlay()
            return
        }
        focusedField = nil
        joinByCodeDirect(code: text)
    }

    private func joinByCodeDirect(code override: String? = nil) {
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
        reloadLocal()
        sync.connect(room: code)
        if let saved = LocalStore.shared.roomSource(code), !saved.bvid.isEmpty {
            sync.setRoomFallback(fileId: saved.bvid, posSec: saved.posMs > 0 ? Double(saved.posMs) / 1000.0 : -1)
        }
    }

    private func handleInvite(room rawRoom: String, bvid: String?, page: Int, pin: String = "") {
        BiliSyncApp.dismissKeyboard()
        let room = LocalStore.normRoom(rawRoom)
        guard !room.isEmpty else { return }
        guard LocalStore.isValidRoomCode(room) else {
            state.toast("邀请链接里的房间码无效（应为 6 位字母或数字）")
            return
        }
        if pin.count == 4 { LocalStore.shared.setRoomPin(room, pin) }
        if LocalStore.shared.isRoomDestroyed(room) {
            state.toast("房间 \(room) 已销毁，无法重建")
            return
        }
        roomCode = room
        tab = 0
        LocalStore.shared.addJoinedRoom(room)
        reloadLocal()
        sync.connect(room: room)
        // 邀请携带 bvid 仅作房间为空时的回退（与 HomeView 一致，避免覆盖房间新片源）
        if let saved = LocalStore.shared.roomSource(room), !saved.bvid.isEmpty {
            sync.setRoomFallback(fileId: saved.bvid, posSec: saved.posMs > 0 ? Double(saved.posMs) / 1000.0 : -1)
        } else if let b = bvid, !b.isEmpty {
            sync.setRoomFallback(fileId: b, posSec: -1)
        }
    }

    private func createRoomWithDemo(_ keyword: String) {
        state.toast("正在为「\(keyword)」找片源…")
        DispatchQueue.global(qos: .utility).async {
            let bvid = BiliParser.searchFirstVideo(keyword)
            DispatchQueue.main.async {
                guard let bv = bvid else {
                    state.toast("没搜到合适的体验片，请手动粘贴链接")
                    return
                }
                urlText = "https://www.bilibili.com/video/\(bv)"
                tab = 1
                parseAndPlay()
            }
        }
    }

    private func handleCreate(room: String, url: String, quark: Bool) {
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
                    // 房主本机必须自己 apply 起播（publish 只广播，不会进入播放页）
                    sync.apply(res, autoPlay: true, startPos: 0)
                    sync.publish(res)
                    saveRoom(room, res)
                }
            } catch {
                DispatchQueue.main.async { parsing = false; state.toast("解析失败：\(error.localizedDescription)") }
            }
        }
    }

    private func parseAndPlay() {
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
                    // 不在房间/只是成员：解析即建房成为房主，避免被 publish 的房主门禁挡掉
                    if state.currentRoom.isEmpty || !sync.isOwner {
                        let room = String(format: "%06d", Int.random(in: 100000...999999))
                        state.currentRoom = room
                        roomCode = room
                        sync.connect(room: room, fileId: res.roomFileId, durationSec: Double(res.durationSec), createAsOwner: true)
                    }
                    sync.apply(res, autoPlay: true, startPos: 0)
                    sync.publish(res)
                    saveRoom(state.currentRoom, res)
                    LocalStore.shared.addHistory(LocalStore.HistoryEntry(bvid: res.bvid, title: res.title, cover: res.cover,
                                                                         owner: res.owner, durationSec: res.durationSec,
                                                                         ts: Int64(Date().timeIntervalSince1970 * 1000),
                                                                         room: state.currentRoom))
                    reloadLocal()
                }
            } catch {
                DispatchQueue.main.async { parsing = false; state.toast("解析失败：\(error.localizedDescription)") }
            }
        }
    }

    private func saveRoom(_ room: String, _ res: BiliResult) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        LocalStore.shared.upsertRoom(LocalStore.RoomEntry(code: room, title: res.title, bvid: res.roomFileId,
                                                          page: res.currentP, ts: now))
        LocalStore.shared.setRoomSource(room, bvid: res.roomFileId, page: res.currentP, title: res.title)
        reloadLocal()
    }
}
