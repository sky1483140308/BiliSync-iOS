import SwiftUI
import UIKit
import CoreImage

extension Notification.Name {
    /// 底栏评论按钮：竖屏聚焦下方聊天输入框
    static let bilisyncFocusChatInput = Notification.Name("bilisyncFocusChatInput")
}

/// 播放器浮层/控制条专用固定深色板：直接覆盖在视频上，恒白字深底毛玻璃，
/// 不跟随系统浅色主题（否则浅色系统下 Theme.text1 变深墨字，叠深色毛玻璃看不清）。
private enum Film {
    static let text1 = Color.white
    static let text2 = Color(red: 0.76, green: 0.76, blue: 0.81)
    static let text3 = Color(red: 0.63, green: 0.63, blue: 0.69)
    static let accent = Color(red: 0.78, green: 0.80, blue: 0.88)
    static let line = Color.white.opacity(0.10)
    static let chip = Color.white.opacity(0.14)
    static let rowOn = Color.white.opacity(0.16)
}

/**
 * 视频播放页（对齐 Android clean43 布局 + Material Symbols Rounded 纯白线性图标）
 * - 竖屏：上方 16:9 视频区（VLC 画面 + 弹幕 + 控件）+ 下方房间/聊天面板停靠
 * - 横屏：视频整屏沉浸 + 控件全屏 + 右侧聊天浮层
 * - 顶栏：返回 · 标题 · 观众 · 同步 · 弹幕
 * - 底栏：进度条 + 9 格等宽纯白无圆底（画质·字幕·倍速·退10s·播放·进10s·评论·锁·全屏）
 * - 设置入口迁至「我的」页，换源在房间面板胶囊，播放器不再有设置/换源/上一P/下一P
 */
struct PlayerView: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @ObservedObject var danmaku = DanmakuStore.shared
    @ObservedObject var subtitles = SubtitleStore.shared
    @State private var controlsVisible = true
    /// 锁定屏幕（防误触）：隐藏全部控件并屏蔽画面点击，点一下屏幕才短暂显示中央悬浮解锁按钮
    @State private var locked = false
    /// 锁定态下解锁按钮是否可见（默认隐藏，不挡画面；点屏幕后短暂显示并自动隐藏）
    @State private var unlockVisible = false
    @State private var unlockHideWork: DispatchWorkItem?
    @State private var showOwnerLeaveConfirm = false
    @State private var isLandscape = false
    @State private var showChatOverlay = false
    @State private var showQuality = false
    @State private var showSwitch = false
    @State private var showSwitchInput = false
    @State private var showQuark = false
    // 「分享房间」右侧小窗（原系统 sheet 几乎整屏，改为与画质/选集一致的上浮小窗）
    @State private var showInvite = false
    @State private var showDanmaku = false
    // 顶部右侧「选集 P」右侧半透明悬浮框（可上下滑动选 P）
    @State private var showParts = false
    @State private var showSubtitles = false
    @State private var showAudio = false
    /// 当前音轨数（>1 时音轨按钮高亮并标数字，对齐安卓 btnAudio）
    @State private var audioTrackCount = 0
    @State private var seekValue: Double = 0
    @State private var dragging = false
    // 拖动保护保险丝：「抬手」回调如果因为控件被卸载/手势截断而没送到，超时强制解除
    @State private var dragWatchdog: DispatchWorkItem?
    // 拖动结束后的短暂保护窗口：期间不让 tick/房间同步把 seekValue 拉回旧位置（修复播放中拖动「没反应」）
    @State private var seekHoldUntil: Date = Date.distantPast
    @State private var hideWork: DispatchWorkItem?
    // 根视图 .ignoresSafeArea(.keyboard) 禁止了系统自动避让：手动跟键盘高度给聊天输入框让位
    @State private var keyboardHeight: CGFloat = 0
    // 播放器下方横向历史记录条（左→右：新→旧）
    // 播放器下方横向历史记录条：只显示当前房间播放过的内容（房间隔绝）
    @State private var historyItems: [LocalStore.HistoryEntry] = []
    // iPad regular（≥768pt）版式标记：随窗口宽度实时更新（分屏拖动自动切换，定稿 §2）
    @State private var padRegular = false
    // iPad 横屏社交栏折叠开关（折叠后纯视频影院模式，定稿 §4）
    @State private var padChatCollapsed = false

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let pad = LayoutMetrics.isRegular(geo.size.width)
            let safeTop = max(geo.safeAreaInsets.top, systemStatusBarHeight())
            // iPad 分栏态（未沉浸）：浮层/小窗统一锚定到左上视频区右缘，不覆盖右侧历史列；
            // 沉浸态 / 横屏整屏 / 竖屏：anchor=nil 走整屏右侧悬浮。
            let filmAnchor: CGRect? = {
                guard pad && !padChatCollapsed else { return nil }
                let availH = max(200, geo.size.height - safeTop)
                let vw = min(geo.size.width * 0.62, max(180.0, availH * 0.60) * 16 / 9)
                return CGRect(x: 0, y: safeTop, width: vw, height: vw * 9 / 16)
            }()
            ZStack {
                Theme.bg.ignoresSafeArea()
                if pad {
                    // iPad（regular）专属分栏：参考 B 站 iPad 版
                    //   左上 = 视频（约 54% 屏宽，16:9）｜右 = 历史片源竖列｜下 = 聊天 + 房码/邀请/换源胶囊
                    // 点全屏 → 右列与聊天整体收起，视频占满，聊天退化成右侧 52pt 窄条（覆盖层，不挤画幅）
                    padSplitLayout(geo.size, safeTop: safeTop)
                } else if !landscape {
                    // iPhone 竖屏：上视频 + 下停靠（聊天/历史/换P/换源）
                    portraitLayout(geo.size, safeTop: safeTop)
                } else {
                    // iPhone 横屏：视频整屏沉浸 + 底栏评论按钮呼出聊天浮层
                    landscapeLayout(geo.size)
                        .ignoresSafeArea()
                }
                // 分 P 选择：右侧小窗（深色毛玻璃、不挡画面）
                if showParts {
                    partsPanel(size: geo.size, safeTop: safeTop, anchor: filmAnchor)
                }
                // 4.1 房主离线等待横幅：成员端暂停播放后常驻顶部，房主回归自动消失并复播
                if state.ownerOffline {
                    VStack(spacing: 0) {
                        Text("房主离线，已暂停播放，等 TA 回来自动继续")
                            .font(Theme.Typo.caption(.medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Color.black.opacity(0.7))
                            .cornerRadius(12)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, safeTop + 8)
                    .transition(.opacity)
                }
                // 更换视频：右侧小窗（原底部大菜单太宽挡画面）
                if showSwitch {
                    bottomMenuOverlay(
                        title: "更换视频",
                        subtitle: "粘贴 B 站链接或从夸克网盘选片",
                        items: [
                            ("从夸克网盘选片 · 会员满速", { if guardOwnerSwitch() { showQuark = true } }),
                            ("粘贴 B 站链接换源", { if guardOwnerSwitch() { showSwitchInput = true } })
                        ],
                        cancel: { withAnimation(Theme.Motion.ui) { showSwitch = false } },
                        size: geo.size, safeTop: safeTop, anchor: filmAnchor
                    )
                }
                if showSubtitles {
                    subtitlePanel(size: geo.size, safeTop: safeTop, anchor: filmAnchor)
                }
                if showAudio {
                    audioPanel(size: geo.size, safeTop: safeTop, anchor: filmAnchor)
                }
                if showQuality {
                    qualityPanel(size: geo.size, safeTop: safeTop, anchor: filmAnchor)
                }
                // 分享房间：右侧小窗（口令 + 二维码 + 复制/分享，紧凑上浮）
                if showInvite {
                    invitePanel(size: geo.size, safeTop: safeTop, anchor: filmAnchor)
                }
                // 弹幕浮层：单浮层栈（入口/显示设置/搜索弹幕/选集），横屏+iPad 右侧悬浮、竖屏底部 sheet
                if showDanmaku {
                    DanmakuPanel(size: geo.size, safeTop: safeTop, anchor: filmAnchor) {
                        withAnimation(Theme.Motion.ui) { showDanmaku = false }
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { padRegular = pad }
            .onChange(of: geo.size.width) { w in
                padRegular = LayoutMetrics.isRegular(w)
                // 仅真 iPad 分屏收窄（regular→compact）时保持竖屏语义，避免残留横屏锁；
                // iPhone 横屏宽度也会 ≥768pt，不能据此把横屏全屏打回竖屏
                if LayoutMetrics.isPadDevice && !LayoutMetrics.isRegular(w) && isLandscape {
                    requestOrientation(landscape: false)
                }
            }
            // 状态栏：任何横屏沉浸播放都隐藏，竖屏显示（顶栏胶囊不与系统状态栏重叠）
            .statusBar(hidden: landscape)
        }
        .ignoresSafeArea(.keyboard)
        .sheet(isPresented: $showQuark) { QuarkBrowserSheet() }
        .sheet(isPresented: $showSwitchInput) { SwitchSourceSheet { input in
            handleSwitchSource(input)
        } }
        .alert("解散房间？", isPresented: $showOwnerLeaveConfirm) {
            Button("取消", role: .cancel) {}
            Button("解散房间", role: .destructive) { exitRoomAndClose() }
        } message: {
            Text("你是房主，退出会立即销毁房间并让所有成员退出，之后无法再用该房间码重建。")
        }
        .onAppear {
            // 兜底：进房后强制收起首页残留键盘，避免遮挡画面与底部控件
            BiliSyncApp.dismissKeyboard()
            // 进播放页保持竖屏（上播放器下聊天），点「全屏」按钮才切横屏
            // iPad（regular）：不做方向锁定——版式跟随窗口宽高比（定稿 §4.3）
            isLandscape = false
            if !padRegular {
                requestOrientation(landscape: false)
            }
            PlayerEngine.shared.onStateChange = { playing, pos, dur in
                state.paused = !playing
                if !dragging { state.posSec = pos }
                if dur > 0 { state.durationSec = dur }
            }
            // 播放结束 → 交由 SyncController 决定是否自动连播下一集（只房主生效，4s 倒计时可取消）
            PlayerEngine.shared.onEnd = { SyncController.shared.onPlaybackEnded() }
            // 换源/加载重试预算耗尽（夸克长加载 120s / 普通 22s，多次重建仍失败）→ 明确提示用户
            PlayerEngine.shared.onLoadTimeout = { msg in state.toast(msg) }
            controlsVisible = true
            locked = false
            unlockVisible = false
            unlockHideWork?.cancel()
            showOwnerLeaveConfirm = false
            reloadHistory()
            reloadSubtitles()
            scheduleAutoHide()
        }
        .onChange(of: state.result?.roomFileId) { _ in
            reloadHistory()
            reloadSubtitles()
        }
        .onChange(of: state.currentRoom) { _ in
            reloadHistory()
        }
        .onDisappear {
            hideWork?.cancel()
            if !padRegular {
                requestOrientation(landscape: false)
            }
            // 保存房间进度
            if !state.currentRoom.isEmpty, let res = state.result {
                LocalStore.shared.setRoomPos(state.currentRoom, posMs: Int64(state.posSec * 1000),
                                             durMs: Int64(state.durationSec * 1000))
                LocalStore.shared.setRoomSource(state.currentRoom, bvid: res.roomFileId,
                                                page: res.currentP, title: res.title,
                                                posMs: Int64(state.posSec * 1000), durMs: Int64(state.durationSec * 1000))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let f = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let h = max(0, UIScreen.main.bounds.height - f.minY)
            withAnimation(.easeOut(duration: 0.2)) { keyboardHeight = h }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.2)) { keyboardHeight = 0 }
        }
    }

    /// 从 UIKit 读取系统状态栏高度，作为 safeAreaInsets 的兜底（iDroid 上 SwiftUI 安全区可能返回 0）
    private func systemStatusBarHeight() -> CGFloat {
        var best: CGFloat = 0
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene, ws.activationState == .foregroundActive else { continue }
            best = max(best, ws.statusBarManager?.statusBarFrame.height ?? 0)
            if let win = ws.windows.first(where: { $0.isKeyWindow }) {
                best = max(best, win.safeAreaInsets.top)
            }
        }
        if best > 0 { return best }
        // 终极兜底：按屏幕高度粗判全面屏/非全面屏状态栏高度
        let h = UIScreen.main.bounds.height
        let w = UIScreen.main.bounds.width
        let longSide = max(h, w)
        return longSide >= 812 ? 47 : 20
    }

    // MARK: - 播放器下方：历史播放记录横向滑动条（左→右 新→旧，点击切回）

    private func historyStrip(width: CGFloat) -> some View {
        Group {
            if !historyItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(historyItems.prefix(15), id: \.bvid) { h in
                            historyCard(h)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
                .frame(width: width, height: 108)
                .background(Theme.bg)
            }
        }
    }

    private func historyCard(_ h: LocalStore.HistoryEntry) -> some View {
        var coverStr = h.cover
        if coverStr.hasPrefix("//") { coverStr = "https:" + coverStr }
        let coverURL = URL(string: coverStr)
        return Button {
            switchToHistory(h)
        } label: {
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: coverURL) { phase in
                    switch phase {
                    case .success(let img):
                        img.resizable().aspectRatio(contentMode: .fill)
                    default:
                        Theme.surface2
                    }
                }
                .frame(width: 158, height: 92)
                .clipped()
                LinearGradient(colors: [Color.black.opacity(0.0), Color.black.opacity(0.82)],
                               startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 2) {
                    Spacer(minLength: 0)
                    Text(h.title)
                        .font(Theme.Typo.caption(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 8).padding(.bottom, 7)
                .frame(width: 158, height: 92, alignment: .bottomLeading)
                // 左上角时长徽标（类似截图的集数角标）
                Text(histDur(h.durationSec))
                    .font(Theme.Typo.caption(.bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.black.opacity(0.62))
                    .cornerRadius(6)
                    .padding(.leading, 7).padding(.top, 7)
                    .frame(width: 158, height: 92, alignment: .topLeading)
            }
            .frame(width: 158, height: 92)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(state.result?.bvid == h.bvid ? Theme.accent : Color.white.opacity(0.08), lineWidth: 1.2))
        }
        .buttonStyle(.pressable)
    }

    private func histDur(_ sec: Int) -> String {
        if sec <= 0 { return "B站" }
        let h = sec / 3600, m = (sec % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        return "\(max(1, m))m"
    }

    /// 只加载当前房间的历史（房间隔绝；未进房时为单人历史）
    private func reloadHistory() {
        historyItems = LocalStore.shared.history(room: state.currentRoom)
    }

    private func switchToHistory(_ h: LocalStore.HistoryEntry) {
        guard sync.isOwner else { state.toast("只有房主可以更换视频"); return }
        if state.result?.bvid == h.bvid { return }
        LocalStore.shared.addHistory(LocalStore.HistoryEntry(
            bvid: h.bvid, title: h.title, cover: h.cover, owner: h.owner,
            durationSec: h.durationSec, ts: Int64(Date().timeIntervalSince1970 * 1000),
            room: state.currentRoom))
        reloadHistory()
        handleSwitchSource("https://www.bilibili.com/video/\(h.bvid)")
    }

    // MARK: - 竖屏：上 16:9 播放器 + 下房间/聊天面板

    private func portraitLayout(_ size: CGSize, safeTop: CGFloat) -> some View {
        let isLandscapePad = padRegular && size.width > size.height
        // iPad 横屏沉浸时状态栏已隐藏，顶部不留状态栏空白；竖屏/iPhone 保留安全区
        let topSafe = isLandscapePad ? 0 : safeTop
        let immersive = padRegular && padChatCollapsed
        let vh = immersive ? (size.height - topSafe) : min(size.width * 9 / 16, size.height * 0.56)
        return VStack(spacing: 0) {
            // 状态栏安全区留白：播放器顶边紧贴状态栏下方，不遮挡状态栏/刘海（对齐安卓 mainColumn top padding）
            Spacer(minLength: 0).frame(height: topSafe)
            playerStage(landscape: false)
                .frame(width: size.width, height: vh)
            if !immersive {
                historyStrip(width: size.width)
                RoomChatDock(onPickParts: { togglePartsPanel() },
                             onInvite: { openInvitePanel() },
                             onSwitchSource: { openSwitchPanel() })
                    .frame(width: size.width)
                    .frame(maxHeight: .infinity)
                    .padding(.bottom, keyboardHeight)
            }
        }
        // 外接键盘快捷键（聊天输入聚焦时自动失效，见 PadKeyboardShortcuts）
        .overlay(
            Group {
                if padRegular {
                    PadKeyboardShortcuts(
                        keyboardVisible: keyboardHeight > 0,
                        onPause: { togglePause() },
                        onSeek: { delta in seekTo(state.posSec + delta) },
                        onPage: { delta in guardOwnerSwitch(); switchPage((state.result?.currentP ?? 1) + delta) }
                    )
                }
            }
        )
    }

    // MARK: - iPad 分栏（参考 B 站 iPad 版：视频左上 + 历史右列 + 聊天在下）

    /// 视频列宽比例。B 站 iPad 约为 0.62，这里收窄一点给右侧历史列留出可用宽度；
    // iPad 分栏间距基线（数值与 HomePadView 的 colGap/blockGap 保持一致）
    private let padColGap: CGFloat = 16       // 播放列 ↔ 历史列缝隙
    private let padBlockGap: CGFloat = 12     // 播放列内：视频 ↔ 聊天面板

    private func padSplitLayout(_ size: CGSize, safeTop: CGFloat) -> some View {
        let immersive = padChatCollapsed
        let topSafe = immersive ? CGFloat(0) : safeTop
        let availH = max(200, size.height - topSafe)
        // 左列（播放列）= 视频 + 聊天面板，两样东西共用同一个宽度 vw：
        // 三个胶囊 / 输入框的右边界就落在播放器右缘（实测原来胶囊右缘 985、播放器右缘 598，
        // 胶囊横跨到历史列下面去了）。视频框仍然严格 16:9。
        let vw = min(size.width * 0.62, max(180.0, availH * 0.60) * 16 / 9)
        let vh = vw * 9 / 16
        return VStack(spacing: 0) {
            if immersive {
                // 全屏态：聊天入口就在播放器底栏（评论键），点击直接弹出悬浮框
                playerStage(landscape: true)
                    .frame(width: size.width, height: size.height)
                    .overlay(alignment: .trailing) {
                        if showChatOverlay { padChatFloating(size: size) }
                    }
            } else {
                Spacer(minLength: 0).frame(height: topSafe)
                HStack(alignment: .top, spacing: padColGap) {
                    VStack(alignment: .leading, spacing: padBlockGap) {
                        playerStage(landscape: false)
                            .frame(width: vw, height: vh)
                        RoomChatDock(onPickParts: { togglePartsPanel() },
                                     onInvite: { openInvitePanel() },
                                     onSwitchSource: { openSwitchPanel() })
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .frame(width: vw, alignment: .top)
                            .padding(.bottom, keyboardHeight)
                    }
                    .frame(width: vw, alignment: .topLeading)

                    // 右列（历史）整行通高：之前只给到视频框那么高（可见区仅约 171pt），
                    // 往下滑的卡片就落在父层 Theme.bg 上 —— 浅色被白盖、深色被黑吃，
                    // 看起来像「历史记录被标题那边的底色遮掉」。现在从导航下方一直铺到屏幕底，
                    // 并 clipped 到自身边界，滚动时只在列内裁切，不与视频/聊天互相侵占。
                    padHistoryColumn(width: max(220.0, size.width - vw - padColGap),
                                     height: availH)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .clipped()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .overlay(
            PadKeyboardShortcuts(
                keyboardVisible: keyboardHeight > 0,
                onPause: { togglePause() },
                onSeek: { delta in seekTo(state.posSec + delta) },
                onPage: { delta in guardOwnerSwitch(); switchPage((state.result?.currentP ?? 1) + delta) }
            )
        )
    }

    /// 全屏态聊天悬浮框：只覆盖在画面上，不改 playerStage 的 frame，
    /// 因此视频尺寸、弹幕轨道、进度条与控件位置全部不受影响；面板内含房码/邀请/换源胶囊与输入框。
    private func padChatFloating(size: CGSize) -> some View {
        RoomChatDock(compact: true,
                     onClose: {
                         withAnimation(Theme.Motion.ui) { showChatOverlay = false }
                         BiliSyncApp.dismissKeyboard()
                     },
                     onPickParts: { togglePartsPanel() },
                     onInvite: { openInvitePanel() },
                     onSwitchSource: { openSwitchPanel() },
                     historyList: historyItems,
                     onPickHistory: { switchToHistory($0) })
            .frame(width: min(390, max(280, size.width * 0.34)))
            .padding(.trailing, 12).padding(.top, 12).padding(.bottom, 12 + keyboardHeight)
            .background(Theme.surface.opacity(0.97))
            .cornerRadius(18)
            .shadow(color: Color.black.opacity(0.35), radius: 12)
    }

    /// 右列「历史片源」：横版 16:9 封面 + 标题/UP主 + 时长角标，竖向滚动，当前在播高亮
    private func padHistoryColumn(width: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("历史片源").font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.text1)
                Text("\(historyItems.count) 部").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                Spacer()
                Text("点卡片切到该片（仅房主）").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
            }
            .padding(.horizontal, 10)
            if historyItems.isEmpty {
                Text("暂无历史 · 解析一部片之后显示在这里")
                    .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                    .frame(maxWidth: .infinity, alignment: .center).padding(.top, 20)
            } else {
                // 只做两件事：① 不再截断成 30 条（LocalStore 侧本来就有 24/房间、120 总量上限），
                //    条数多就在本列内 vertically 滚，滚动区域被 clipped 到自己的列里，
                //    绝不会盖到视频或聊天面板；② 自动滚到「在播」那一条，片源多时不用自己翻。
                //    historyItems 是按当前房间取的（reloadHistory），同房间内 bvid 唯一，可安全作 id。
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: true) {
                        VStack(spacing: 8) {
                            ForEach(historyItems, id: \.bvid) { h in
                                padHistoryRow(h, coverW: max(120, width * 0.40))
                                    .id(h.bvid)
                            }
                        }
                        .padding(.horizontal, 10).padding(.bottom, 12)
                    }
                    .onAppear {
                        if let cur = state.result?.bvid, !cur.isEmpty {
                            DispatchQueue.main.async { proxy.scrollTo(cur, anchor: .center) }
                        }
                    }
                    .onChange(of: state.result?.bvid) { nv in
                        guard let nv = nv, !nv.isEmpty else { return }
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(nv, anchor: .center) }
                    }
                }
            }
        }
        .frame(width: width, height: height, alignment: .top)
    }

    private func padHistoryRow(_ h: LocalStore.HistoryEntry, coverW: CGFloat) -> some View {
        var coverStr = h.cover
        if coverStr.hasPrefix("//") { coverStr = "https:" + coverStr }
        let cur = state.result?.roomFileId == h.bvid || state.result?.bvid == h.bvid
        return Button { switchToHistory(h) } label: {
            HStack(alignment: .top, spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    AsyncImage(url: URL(string: coverStr)) { ph in
                        if ph.image != nil { ph.image?.resizable().scaledToFill() }
                        else { Theme.surface2 }
                    }
                    .frame(width: coverW, height: coverW * 9 / 16).clipped().cornerRadius(8)
                    if h.durationSec > 0 {
                        Text(fmtTime(Double(h.durationSec)))
                            .font(Theme.Typo.caption(.medium)).foregroundColor(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color.black.opacity(0.7)).cornerRadius(5).padding(3)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(h.title).font(Theme.Typo.caption(cur ? .semibold : .regular))
                        .foregroundColor(Theme.text1).lineLimit(2)
                    Text(h.owner.isEmpty ? h.bvid : h.owner)
                        .font(Theme.Typo.caption()).foregroundColor(Theme.text3).lineLimit(1)
                }
                Spacer(minLength: 0)
                if cur {
                    Text("✓").font(Theme.Typo.caption(.bold)).foregroundColor(Theme.accent)
                }
            }
            .padding(8)
            .background(cur ? Theme.surface2 : Theme.surface)
            .cornerRadius(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(cur ? Theme.accent.opacity(0.6) : Color.clear, lineWidth: 1))
    }

    // MARK: - 横屏：视频整屏 + 右侧聊天浮层

    private func landscapeLayout(_ size: CGSize) -> some View {
        ZStack {
            playerStage(landscape: true)
                .frame(width: size.width, height: size.height)
            if showChatOverlay {
                HStack {
                    Spacer()
                    RoomChatDock(compact: true, onClose: {
                        withAnimation(Theme.Motion.ui) { showChatOverlay = false }
                        BiliSyncApp.dismissKeyboard()
                    }, onPickParts: { togglePartsPanel() }, onInvite: { openInvitePanel() }, onSwitchSource: { openSwitchPanel() })
                        .frame(width: min(330, size.width * 0.42))
                        .padding(.trailing, 10).padding(.top, 10).padding(.bottom, 10 + keyboardHeight)
                        .background(Theme.surface.opacity(0.96)).cornerRadius(18)
                        .shadow(color: Color.black.opacity(0.35), radius: 12)
                }
            }
        }
    }

    // MARK: - 播放器画面区（VLC + 弹幕 + Apple 风格控件）

    private func playerStage(landscape: Bool) -> some View {
        ZStack {
            Color.black
            VlcSurfaceView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { revealControls() }

            if state.danmakuOn {
                DanmakuView(items: danmaku.items, coverage: CGFloat(state.danmakuCoverage),
                            bottomReserve: state.danmakuBottomReserve, fontScale: CGFloat(state.danmakuFontScale),
                            opacity: CGFloat(state.danmakuOpacity),
                            scrollDuration: CGFloat(state.danmakuScrollDuration),
                            stroke: CGFloat(state.danmakuStroke),
                            hideScroll: state.danmakuHideScroll,
                            hideTop: state.danmakuHideTop,
                            hideBottom: state.danmakuHideBottom,
                            positionMs: Int64(state.posSec * 1000), playing: !state.paused)
                    .allowsHitTesting(false)
            }

            // 字幕（B 站 CC / AI 字幕，按播放进度本地匹配渲染）
            if !subtitles.selectedLan.isEmpty, !subtitles.cues.isEmpty {
                let line = subtitles.text(at: state.posSec)
                if !line.isEmpty {
                    VStack {
                        Spacer()
                        Text(line)
                            .font(.system(size: CGFloat(subtitles.fontSize), weight: .semibold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .cornerRadius(6)
                            .padding(.horizontal, 22)
                            .padding(.bottom, controlsVisible ? 82 : 22)
                    }
                    .allowsHitTesting(false)
                }
            }

            if state.waitingForSource {
                VStack(spacing: 10) {
                    ProgressView().tint(Theme.accent)
                    Text("等待房主下发夸克播放链接…").font(Theme.Typo.sub()).foregroundColor(Theme.text1)
                    Text("需房主在线且片源已开始播放").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                }
            }

            // 播放/暂停控件统一放底栏正中（对齐安卓 clean43），视频中央不叠按钮，避免遮挡画面

            if controlsVisible && !locked {
                VStack(spacing: 0) {
                    topBar(landscape: landscape)
                    Spacer()
                    bottomBar(landscape: landscape)
                }
                .transition(.opacity)
            }

            // 锁屏后的解锁按钮：默认隐藏不挡画面，点一下屏幕才短暂显示（3 秒后自动隐藏）
            if locked && unlockVisible {
                Button { unlockScreen() } label: {
                    ZStack {
                        Circle().fill(Color.black.opacity(0.55)).frame(width: 64, height: 64)
                        Circle().stroke(Color.white.opacity(0.28), lineWidth: 1).frame(width: 68, height: 88)
                        VStack(spacing: 4) {
                            IconView(icon: .lock, size: 20)
                            Text("解锁")
                                .font(Theme.Typo.caption(.semibold))
                                .foregroundColor(.white)
                        }
                    }
                    // 扩大点击热区，且显式 contentShape 确保 88 圆外圈也稳定响应点击
                    .frame(width: 96, height: 96)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                .transition(.opacity)
                .zIndex(30)
            }
        }
        .clipped()
    }

    // MARK: - 播放器控件浮层（单浮层栈：同一时刻只有一个右侧小窗/浮层）

    /// 打开任一面板时关闭其余面板并暂停控件自动隐藏
    private func openOnly(_ open: () -> Void) {
        hideWork?.cancel(); hideWork = nil
        withAnimation(Theme.Motion.ui) {
            showQuality = false
            showSubtitles = false
            showAudio = false
            showParts = false
            showSwitch = false
            showDanmaku = false
            showInvite = false
            open()
        }
    }
    private func toggleQualityPanel() {
        let v = !showQuality
        openOnly { showQuality = v }
    }
    private func toggleAudioPanel() {
        let v = !showAudio
        openOnly { showAudio = v }
    }
    private func toggleSubtitlesPanel() {
        let v = !showSubtitles
        openOnly { showSubtitles = v }
    }
    private func togglePartsPanel() {
        let v = !showParts
        openOnly { showParts = v }
    }
    private func openSwitchPanel() {
        openOnly { showSwitch = true }
    }
    private func openDanmakuPanel() {
        openOnly { showDanmaku = true }
    }
    private func openInvitePanel() {
        openOnly { showInvite = true }
    }

    /// 右侧小窗容器：深色毛玻璃圆角卡片，贴屏幕/视频区右缘，不整屏压暗（不挡观看）；
    /// 横屏 / iPad regular / 竖屏统一右侧悬浮小窗，尺寸随内容收窄（上限 width 260~340、height 由调用方计算）。
    /// height 传 0 表示取可用高度上限（自适应内容高度由调用方给出更准）。
    private func rightPanel<Content: View>(
        size: CGSize, safeTop: CGFloat, anchor: CGRect?,
        height: CGFloat, onClose: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let box = anchor ?? CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let anchored = anchor != nil
        let wide = box.width > box.height || LayoutMetrics.isRegular(size.width)
        let panelW = wide ? min(max(box.width * 0.36, 264), 340) : min(size.width - 36, 320)
        // 避让顶栏（约 52pt 高）与底栏（约 76pt 高）
        let topInset: CGFloat = (anchored ? box.minY : (size.width > size.height ? 0 : safeTop)) + 56
        let bottomInset: CGFloat = wide ? (anchored ? 56 : 84) : 96
        let maxH = max(160, box.maxY - topInset - bottomInset)
        let panelH = height > 0 ? min(maxH, height) : maxH
        return ZStack {
            // 透明背板：点窗外任意处关闭，不压暗画面
            Color.black.opacity(0.001).ignoresSafeArea()
                .onTapGesture { onClose() }
            VStack(spacing: 0) { content() }
                .frame(width: panelW, height: panelH, alignment: .top)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(.regularMaterial)
                        .environment(\.colorScheme, .dark)
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.32)))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .environment(\.colorScheme, .dark)
                .shadow(color: Color.black.opacity(0.45), radius: 16, y: 6)
                .position(x: box.maxX - panelW / 2 - 10, y: topInset + panelH / 2)
        }
        .transition(.opacity)
    }

    /// 小窗标题栏：标题（可选副标题）+ 圆形 ✕ 关闭（40pt 点击区）
    private func panelHeader(_ title: String, sub: String? = nil, onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.Typo.sub(.semibold)).foregroundColor(Film.text1).lineLimit(1)
                if let s = sub, !s.isEmpty {
                    Text(s).font(Theme.Typo.caption()).foregroundColor(Film.text3).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button { onClose() } label: {
                Text("✕").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text2)
                    .frame(width: 28, height: 28)
                    .background(Film.chip).cornerRadius(14)
            }
            .frame(width: 40, height: 40)
        }
        .padding(.leading, 14).padding(.trailing, 4)
        .frame(height: 46)
    }

    // MARK: - 顶栏（对齐 Android clean43：纯白线性、无胶囊背景）
    // 返回 · 标题两行 · 观众人数 · 同步 · 弹幕；画质/评论/字幕/倍速/锁/全屏全部归底栏，
    // 换源在房间面板胶囊，设置从播放器移除并迁到「我的」页，iOS 小窗不可用已取消 PiP。

    private func topBar(landscape: Bool) -> some View {
        let res = state.result
        let sub: String = {
            if state.waitingForSource || res == nil { return "已加入房间，房主选片后自动同步播放" }
            if res!.isQuark { return "夸克网盘 · 会员直链" + (state.currentRoom.isEmpty ? "" : " · 同步中") }
            let pg = res!.currentP
            let total = max(1, res!.pages.count)
            let part = pg <= res!.pages.count ? res!.pages[pg - 1].part : ""
            let syncTag = state.currentRoom.isEmpty ? "" : " · 房间同步"
            // 合集视频显示「第x/N集」，普通多 P 显示「Px/N」（对齐安卓 updateInfoUi）
            let epTag = res!.seasonEpisodes.isEmpty ? "P\(pg)/\(total)" : "第\(res!.seasonIndex)/\(res!.seasonEpisodes.count)集"
            return epTag + (part.isEmpty ? "" : " · \(part)") + syncTag
        }()
        return HStack(spacing: 8) {
            // 返回二级识别（对齐安卓 onBackPressed）：横屏全屏第一次返回=退出全屏回竖屏，
            // 竖屏状态返回才是退出房间；用真实几何横屏判断，兼容物理旋转与点全屏按钮两种进入方式
            Button {
                if landscape && !padRegular {
                    requestOrientation(landscape: false)
                } else {
                    closePlayer()
                }
            } label: {
                IconView(icon: .back, size: 20)
            }
            .accessibilityLabel("返回")
            // 标题两行：主标题 + 副标题（分P / 房间状态）
            VStack(alignment: .leading, spacing: 0) {
                Text(res?.title ?? "BiliSync")
                    .font(Theme.Typo.sub(.semibold)).foregroundColor(.white).lineLimit(1)
                Text(sub)
                    .font(Theme.Typo.caption()).foregroundColor(.white.opacity(0.78)).lineLimit(1)
            }
            Spacer(minLength: 2)
            // 全屏「选P」：点击打开右侧小窗（partsPanel）选集，与安卓 btnParts 一致；仅全屏横屏可见
            if landscape && !padRegular {
                Button { togglePartsPanel() } label: {
                    Text("选P").font(Theme.Typo.sub(.semibold)).foregroundColor(.white)
                }
                .accessibilityLabel("选P：打开分P列表")
            }
            // 房间观众：纯线性图标 + 人数（无胶囊背景，对齐安卓 roomPill）
            if !state.currentRoom.isEmpty {
                HStack(spacing: 3) {
                    IconView(icon: .users, size: 16)
                    Text("\(max(1, state.users.count))").font(Theme.Typo.caption(.semibold)).foregroundColor(.white)
                }
            }
            // 进度同步：纯白文字（对齐安卓 btnResync，把本机进度对齐到房间当前进度）
            Button { sync.syncProgressToRoom() } label: {
                Text("同步").font(Theme.Typo.caption(.semibold)).foregroundColor(.white)
            }
            // 双内核：单击徽标在 mpv ↔ AVPlayer 间切换（从当前位置续播，选择持久化）
            Button {
                let cur = PlayerEngine.shared.engineKind
                let next: PlayerEngine.EngineKind = cur == .mpv ? .avplayer : .mpv
                PlayerEngine.shared.switchEngine(to: next)
                state.toast("已切换 \(next == .mpv ? "mpv" : "AVPlayer") 内核，从当前位置继续")
            } label: {
                let cur = PlayerEngine.shared.engineKind
                Text(cur == .mpv ? "mpv" : "AV")
                    .font(Theme.Typo.caption(.bold)).foregroundColor(.white)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(Color.white.opacity(0.16)).cornerRadius(7)
            }
            .accessibilityLabel("切换播放内核，当前 \(PlayerEngine.shared.engineKind == .mpv ? "mpv" : "AVPlayer")")
            // 弹幕设置：纯白线性图标（无圆底）
            Button { openDanmakuPanel() } label: {
                IconView(icon: .danmaku, size: 19)
            }
            .accessibilityLabel("弹幕设置")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        // 悬浮胶囊毛玻璃条：不再通栏铺满，只占内容高度，少挡画面
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.black.opacity(0.24)))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        )
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }

    // MARK: - 底栏（对齐 Android clean43：进度条行 + 9 格等宽纯白无圆底按钮行）
    // 顺序：画质 · 字幕 · 倍速 · 退10s · 播放/暂停 · 进10s · 评论 · 锁 · 全屏
    // 播放键居正中，评论紧挨前进10s；无上一P/下一P、无换源、无设置。

    private func bottomBar(landscape: Bool) -> some View {
        let qualityText: String = {
            guard let r = state.result else { return BiliQuality.name(state.currentQn) }
            if r.isQuark {
                return r.quarkResolution.isEmpty ? "夸克" : QuarkParser.resolutionLabel(r.quarkResolution)
            }
            return BiliQuality.name(state.effectiveQn)
        }()
        return VStack(spacing: 0) {
            // 进度条行：当前时间 · 进度条 · 总时间
            HStack(spacing: 6) {
                Text(fmtTime(state.posSec)).font(Theme.Typo.caption(.medium))
                    .foregroundColor(.white).frame(width: 42)
                Slider(value: $seekValue, in: 0...progressCeiling, onEditingChanged: { editing in
                    dragging = editing
                    dragWatchdog?.cancel(); dragWatchdog = nil
                    if editing {
                        // 拖动期间必须取消自动隐藏：4.5s 到点会把整条 bottomBar（连同 Slider 和
                        // onEditingChanged 回调）从视图树上卸载，「抬手」就永远不会执行 →
                        // dragging 卡在真，进度条冻结且本机从此不接受房间纠偏
                        hideWork?.cancel()
                        state.beginUserSeek(ttl: 15)
                        let w = DispatchWorkItem { self.releaseDragGuard() }
                        dragWatchdog = w
                        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: w)
                    } else {
                        state.endUserSeek()
                        seekTo(seekValue)
                        scheduleAutoHide()
                    }
                })
                .onChange(of: state.posSec) { _ in
                    if !dragging && Date() >= seekHoldUntil { seekValue = state.posSec }
                }
                .onAppear { seekValue = state.posSec }
                .allowsHitTesting(!memberReadOnly)
                .tint(.white)
                Text(state.durationSec > 1.5 ? fmtTime(state.durationSec) : "--:--")
                    .font(Theme.Typo.caption(.medium))
                    .foregroundColor(.white.opacity(0.75)).frame(width: 42)
            }
            .padding(.top, 4)
            // 按钮行：等宽均分（与安卓 LinearLayout weight=1 完全一致），纯白线性无圆底
            HStack(spacing: 0) {
                barBtn { toggleQualityPanel() } label: {
                    Text(qualityText).font(Theme.Typo.caption(.semibold)).foregroundColor(.white)
                }
                .accessibilityLabel("画质，当前 \(qualityText)")
                barBtn { toggleSubtitlesPanel() } label: {
                    Text(subtitles.selectedLan.isEmpty ? "字幕" : "字幕·开")
                        .font(Theme.Typo.caption(.semibold))
                        .foregroundColor(subtitles.selectedLan.isEmpty ? .white : Theme.accent)
                }
                .accessibilityLabel(subtitles.selectedLan.isEmpty ? "字幕" : "字幕已开启")
                barBtn { toggleAudioPanel() } label: {
                    Text(audioTrackCount > 1 ? "音轨·\(audioTrackCount)" : "音轨")
                        .font(Theme.Typo.caption(.semibold))
                        .foregroundColor(audioTrackCount > 1 ? Theme.accent : .white)
                }
                .accessibilityLabel("音轨选择")
                barBtn { cycleSpeed() } label: {
                    Text("\(fmtSpeed(state.userSpeed))x").font(Theme.Typo.caption(.semibold))
                        .foregroundColor(abs(state.userSpeed - 1.0) < 0.01 ? .white : Theme.accent)
                }
                .accessibilityLabel("倍速，当前 \(fmtSpeed(state.userSpeed)) 倍")
                barBtn { seekTo(state.posSec - 10) } label: {
                    IconView(icon: .back10, size: 24).opacity(memberReadOnly ? 0.35 : 1)
                }
                .accessibilityLabel("后退 10 秒")
                barBtn { togglePause() } label: {
                    IconView(icon: state.paused ? .play : .pause, size: 28)
                }
                .accessibilityLabel(state.paused ? "播放" : "暂停")
                barBtn { seekTo(state.posSec + 10) } label: {
                    IconView(icon: .fwd10, size: 24).opacity(memberReadOnly ? 0.35 : 1)
                }
                .accessibilityLabel("前进 10 秒")
                // 评论：紧挨进10s，竖屏聚焦下方聊天输入，横屏展开评论输入浮层
                barBtn {
                    if landscape {
                        withAnimation(Theme.Motion.ui) { showChatOverlay.toggle() }
                        if !showChatOverlay { BiliSyncApp.dismissKeyboard() }
                    } else {
                        NotificationCenter.default.post(name: .bilisyncFocusChatInput, object: nil)
                    }
                } label: {
                    IconView(icon: .comment, size: 22)
                }
                .accessibilityLabel("评论")
                barBtn { lockScreen() } label: {
                    IconView(icon: .lock, size: 22)
                }
                .accessibilityLabel("锁定屏幕")
                // 全屏 / 竖屏：iPhone 切换方向；iPad 已是版式自适应，改为切换社交栏（沉浸切换）
                barBtn {
                    if padRegular {
                        withAnimation(Theme.Motion.ui) { padChatCollapsed.toggle() }
                        if !padChatCollapsed { showChatOverlay = false }
                    } else {
                        requestOrientation(landscape: !landscape)
                    }
                    revealControls()
                } label: {
                    IconView(icon: (landscape && !padRegular) ? .portrait : .fullscreen, size: 23)
                }
                .accessibilityLabel((landscape && !padRegular) ? "退出全屏" : "全屏")
            }
            .frame(height: 40)
        }
        .padding(.horizontal, 8).padding(.bottom, 2)
        // 悬浮胶囊毛玻璃条：只占内容高度（进度行 + 40pt 按钮行），不再通栏厚底挡画面
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.black.opacity(0.26)))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
        )
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    /// 按钮行单格：等宽均分、无背景圆形（对齐安卓纯图标按钮，风格改用 iOS 轻触高亮）
    private func barBtn(action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
    }

    // MARK: - 控件显隐 / 播放控制

    /// 锁定态下点一下屏幕才短暂显示中央解锁按钮，3 秒后自动隐藏，避免常亮挡画面
    private func peekUnlock() {
        unlockHideWork?.cancel()
        withAnimation(Theme.Motion.ui) { unlockVisible = true }
        let w = DispatchWorkItem {
            withAnimation(Theme.Motion.ui) { self.unlockVisible = false }
        }
        unlockHideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: w)
    }

    private func revealControls() {
        if locked {
            // 锁定期间点画面不展开控件，只短暂显示中央「解锁」按钮
            peekUnlock()
            return
        }
        withAnimation(Theme.Motion.ui) { controlsVisible.toggle() }
        if controlsVisible { scheduleAutoHide() }
    }

    /// 锁定屏幕：隐藏全部播放控件并屏蔽画面点击，解锁按钮默认隐藏，点一下屏幕才短暂显示
    private func lockScreen() {
        hideWork?.cancel()
        unlockHideWork?.cancel()
        releaseDragGuard(resumeAutoHide: false)   // 控件整块被卸载，抬手回调同样收不到
        withAnimation(Theme.Motion.ui) {
            locked = true
            unlockVisible = false
            controlsVisible = false
            showParts = false
        }
    }

    private func unlockScreen() {
        unlockHideWork?.cancel()
        withAnimation(Theme.Motion.ui) {
            locked = false
            unlockVisible = false
            controlsVisible = true
        }
        state.toast("已解锁")
        scheduleAutoHide()
    }

    private func scheduleAutoHide() {
        hideWork?.cancel()
        guard !state.paused, !locked else { return }
        let w = DispatchWorkItem {
            withAnimation(Theme.Motion.ui) { self.controlsVisible = false }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5, execute: w)
    }

    /// 进度条量程上界。夸克直链常不返回 duration → state.durationSec 可能是 0，
    /// 用 max(1, 0) 当上限会把任何拖动/±10s 目标夹到 1 秒，看起来就是「一同步就回到开头」。
    /// 时长未知时给一个只会变大的临时量程，等播放器报出真实时长后再收敛回 durationSec。
    private var progressCeiling: Double {
        state.durationSec > 1.5 ? state.durationSec : Swift.max(60, state.posSec * 2 + 30)
    }

    /// 解除「正在拖动」保护：抬手、被锁屏/隐藏打断、或保险丝超时时调用。
    /// 没有它，一次丢失的抬手回调就能让本机永久停留在 dragging=true 的假状态。
    private func releaseDragGuard(resumeAutoHide: Bool = true) {
        dragWatchdog?.cancel(); dragWatchdog = nil
        dragging = false
        state.endUserSeek()
        if resumeAutoHide { scheduleAutoHide() }
    }

    /// 进度拖动 / ±10s：乐观更新 UI + 1.8s 保护窗口，避免 VLC seek 生效前被旧位置回调或房间状态拉回
    /// 成员（房间内非房主）：进度拖动权限禁用，进度条只跟随房主（SyncWe 式权限模型）
    private var memberReadOnly: Bool {
        let st = AppState.shared
        return st.syncEnabled && !st.roomOwner.isEmpty && st.roomOwner != st.nickname
    }

    private func seekTo(_ target: Double) {
        if memberReadOnly {
            state.toast("进度跟随房主，成员不能拖动")
            return
        }
        let t = max(0, min(target, progressCeiling))
        seekHoldUntil = Date().addingTimeInterval(1.8)
        seekValue = t
        state.posSec = t
        state.beginUserSeek(ttl: 2.5)
        PlayerEngine.shared.seek(t)
        sync.noteLocalAction()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if !PlayerEngine.shared.isSeeking { state.endUserSeek() }
        }
    }

    private func togglePause() {
        let next = !state.paused
        PlayerEngine.shared.setPaused(next)
        state.paused = next
        sync.noteLocalPauseToggle(next)
        sync.noteLocalAction()
        if !next { scheduleAutoHide() } else { hideWork?.cancel() }
    }

    /// 退出播放页（= 退出房间）：房主退出即解散房间（可开二次确认）；成员退出即离开房间。
    /// 之前这里只关播放页不断开同步，导致房主点返回后房间仍活着、成员不会被踢。
    private func closePlayer() {
        let owner = state.roomOwner
        let amOwner = !state.currentRoom.isEmpty && !owner.isEmpty && owner == state.nickname
        if amOwner && state.ownerExitConfirm {
            hideWork?.cancel()
            showOwnerLeaveConfirm = true
            return
        }
        exitRoomAndClose()
    }

    /// 真正退出房间并关闭播放页：房主广播 DESTROY 并本地销毁房间（成员随即退出/被踢）；
    /// 成员断开同步并清空本机房间状态。
    private func exitRoomAndClose() {
        hideWork?.cancel()
        locked = false
        showParts = false
        showChatOverlay = false
        BiliSyncApp.dismissKeyboard()
        if !state.currentRoom.isEmpty {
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
            }
        }
        PlayerEngine.shared.detach()
        state.waitingForSource = false
        state.showingPlayer = false
        // iPad：不做方向锁定，仅复位沉浸标记
        if !padRegular {
            requestOrientation(landscape: false)
        } else {
            isLandscape = false
        }
    }

    /// 请求横屏/竖屏；iDroid 上 requestGeometryUpdate 常不生效，叠加 KVC 兜底
    private func requestOrientation(landscape: Bool) {
        isLandscape = landscape
        let mask: UIInterfaceOrientationMask = landscape ? .landscapeRight : .portrait
        let target: UIInterfaceOrientation = landscape ? .landscapeRight : .portrait
        if #available(iOS 16.0, *) {
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
            }
        }
        DispatchQueue.main.async {
            UIDevice.current.setValue(NSNumber(value: target.rawValue), forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    func fmtSpeed(_ s: Float) -> String { String(format: "%g", s) }

    /// 单按钮循环切倍速（对齐安卓 cycleSpeed）：每按一次跳到下一档，到顶回 0.5x
    func cycleSpeed() {
        let steps: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
        let idx = steps.firstIndex(where: { $0 > state.userSpeed + 0.01 }) ?? 0
        applySpeed(steps[idx])
    }

    /// 应用倍速：同步本地播放器与房间
    private func applySpeed(_ speed: Float) {
        state.userSpeed = speed
        PlayerEngine.shared.setSpeed(speed)
        sync.sendSpeed(speed)
        state.toast("倍速 \(fmtSpeed(speed))x" + (state.currentRoom.isEmpty ? "" : "（已同步房间）"))
    }

    // MARK: - 底部上滑菜单 / 字幕选择

    /// 更换视频菜单：右侧小窗（替代原底部通栏大菜单，避免挡住画面）
    private func bottomMenuOverlay(title: String, subtitle: String? = nil,
                                   items: [(String, () -> Void)],
                                   cancel: @escaping () -> Void,
                                   size: CGSize, safeTop: CGFloat, anchor: CGRect?) -> some View {
        let rows = items.count
        let wantH = 46 + (subtitle == nil ? 0 : 4) + CGFloat(rows) * 44 + 46
        return rightPanel(size: size, safeTop: safeTop, anchor: anchor, height: wantH, onClose: cancel) {
            VStack(spacing: 0) {
                panelHeader(title, sub: subtitle, onClose: cancel)
                Divider().background(Film.line)
                ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                    Button {
                        cancel()
                        it.1()
                    } label: {
                        Text(it.0).font(Theme.Typo.sub()).foregroundColor(Film.text1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).frame(height: 44)
                            .contentShape(Rectangle())
                    }
                    Divider().background(Film.line).padding(.leading, 14)
                }
                Button { cancel() } label: {
                    Text("取消").font(Theme.Typo.sub(.semibold)).foregroundColor(Film.accent)
                        .frame(maxWidth: .infinity).frame(height: 44)
                }
            }
        }
    }

    /// 字幕选择：右侧小窗（关闭 / B 站 CC·AI / 网盘外挂 / 内嵌字幕）+ 字号调节，选中即时生效
    private func subtitlePanel(size: CGSize, safeTop: CGFloat, anchor: CGRect?) -> some View {
        let entries = subtitles.entries()
        let rowsH = CGFloat(entries.count + 1) * 38
        let emptyH: CGFloat = (!subtitles.loading && entries.isEmpty) ? 44 : 0
        let embedH: CGFloat = subtitles.selectedLan.hasPrefix("emb:") ? 28 : 0
        let wantH = 46 + 48 + rowsH + emptyH + embedH + 6
        let limit = min(size.height * 0.62, 400)
        return rightPanel(size: size, safeTop: safeTop, anchor: anchor,
                          height: min(wantH, limit), onClose: { closeSubtitles() }) {
            VStack(spacing: 0) {
                panelHeader("字幕",
                            sub: subtitles.loading ? "加载中…" : (entries.isEmpty ? "暂无字幕" : "\(entries.count) 条"),
                            onClose: { closeSubtitles() })
                Divider().background(Film.line)
                subtitleFontSizeRow()
                Divider().background(Film.line)
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        subtitleRow(title: "关闭", selected: subtitles.selectedLan.isEmpty, sub: "") {
                            subtitles.select("")
                            closeSubtitles()
                        }
                        ForEach(entries) { e in
                            subtitleRow(title: e.title, selected: subtitles.selectedLan == e.id, sub: e.detail) {
                                subtitles.select(e.id)
                                closeSubtitles()
                            }
                        }
                        if !subtitles.loading, entries.isEmpty {
                            Text("该视频没有可用字幕（B 站 CC / 网盘同目录外挂 / 视频内嵌字幕）")
                                .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14).padding(.vertical, 10)
                        }
                    }
                }
            }
        }
    }

    /// 字幕字号调节：单行紧凑布局「字号 · A− [滑杆] A+ · 16pt」，12~32pt 即时生效（对齐安卓 / IINA / Swiftfin）
    private func subtitleFontSizeRow() -> some View {
        let isEmbedded = subtitles.selectedLan.hasPrefix("emb:")
        return VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text("字号").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text2)
                Button {
                    subtitles.setFontSize(subtitles.fontSize - 2)
                } label: {
                    Text("A−").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text1)
                        .frame(width: 28, height: 26).background(Film.chip).cornerRadius(7)
                }
                Slider(value: Binding(
                    get: { Double(subtitles.fontSize) },
                    set: { subtitles.setFontSize(Int($0.rounded())) }
                ), in: 12...32, step: 2)
                Button {
                    subtitles.setFontSize(subtitles.fontSize + 2)
                } label: {
                    Text("A+").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text1)
                        .frame(width: 28, height: 26).background(Film.chip).cornerRadius(7)
                }
                Text("\(subtitles.fontSize)pt").font(Theme.Typo.caption(.semibold))
                    .foregroundColor(Film.accent).frame(width: 32, alignment: .trailing)
            }
            if isEmbedded {
                Text("内嵌字幕字号受当前环境限制，建议使用网盘外挂字幕")
                    .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func subtitleRow(title: String, selected: Bool, sub: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(Theme.Typo.caption(selected ? .semibold : .regular))
                    .foregroundColor(selected ? Film.accent : Film.text1)
                    .lineLimit(1)
                if !sub.isEmpty, sub != title {
                    Text(sub).font(Theme.Typo.caption()).foregroundColor(Film.text3).lineLimit(1)
                }
                Spacer(minLength: 4)
                if selected { Text("✓").font(Theme.Typo.caption(.bold)).foregroundColor(Film.accent) }
            }
            .padding(.horizontal, 14).frame(height: 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private func closeSubtitles() {
        withAnimation(Theme.Motion.ui) { showSubtitles = false }
        scheduleAutoHide()
    }

    // MARK: - 画质选择：右侧小窗（原系统 sheet 半屏/整屏太大挡画面）

    private func qualityPanel(size: CGSize, safeTop: CGFloat, anchor: CGRect?) -> some View {
        let wantH = min(size.height * 0.62, state.result?.isQuark == true ? 360 : 372)
        return rightPanel(size: size, safeTop: safeTop, anchor: anchor,
                          height: wantH, onClose: { closeQualityPanel() }) {
            QualityPanel(
                onClose: { closeQualityPanel() },
                onSelect: { qn in
                    // 画质只有房主能切：此前缺这道门禁，成员点 B 站档位会先本地换档再被 publish 弹
                    guard sync.isOwner || state.currentRoom.isEmpty else {
                        state.toast("只有房主可以切换画质")
                        return
                    }
                    state.currentQn = qn
                    reloadQuality()
                }
            )
        }
    }

    private func closeQualityPanel() {
        withAnimation(Theme.Motion.ui) { showQuality = false }
        scheduleAutoHide()
    }

    // MARK: - 音轨选择：右侧小窗（原声/国语/粤语等，切换 mpv aid）

    private func audioPanel(size: CGSize, safeTop: CGFloat, anchor: CGRect?) -> some View {
        let wantH = min(size.height * 0.52, 300)
        return rightPanel(size: size, safeTop: safeTop, anchor: anchor,
                          height: wantH, onClose: { closeAudioPanel() }) {
            AudioPanel(onClose: { closeAudioPanel() })
        }
    }

    private func closeAudioPanel() {
        withAnimation(Theme.Motion.ui) { showAudio = false }
        scheduleAutoHide()
    }

    /// 音轨数随片源/分P切换刷新（mpv FILE_LOADED 略晚于 roomFileId 变化，延迟读取）
    private func refreshAudioTrackCount() {
        audioTrackCount = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self else { return }
            PlayerEngine.shared.audioTracks { tracks, _ in
                self.audioTrackCount = tracks.count
            }
        }
    }

    // MARK: - 分享房间：右侧小窗（原系统 sheet 几乎整屏，改为紧凑上浮小窗）

    private func invitePanel(size: CGSize, safeTop: CGFloat, anchor: CGRect?) -> some View {
        // header 46 + 口令卡 65 + 二维码 132 + 两个按钮 90 + 提示 28 + 内边距 ≈ 412
        let wantH = min(size.height * 0.62, 412)
        return rightPanel(size: size, safeTop: safeTop, anchor: anchor,
                          height: wantH, onClose: { closeInvitePanel() }) {
            RoomInvitePanel(onClose: { closeInvitePanel() })
        }
    }

    private func closeInvitePanel() {
        withAnimation(Theme.Motion.ui) { showInvite = false }
        scheduleAutoHide()
    }

    // MARK: - 分P选择：右侧小窗（可上下滑动）

    private func partsPanel(size: CGSize, safeTop: CGFloat, anchor: CGRect?) -> some View {
        let res = state.result
        let cur = res?.currentP ?? 1
        // 优先分P；仅单P且有 ugc_season 合集时展示合集选集（与安卓 showPartsPanel 一致）
        let useSeason = (res?.pages.count ?? 0) <= 1 && !(res?.seasonEpisodes.isEmpty ?? true)
        let seasonEpisodes = res?.seasonEpisodes ?? []
        let seasonCur = res?.seasonIndex ?? 0
        let panelTitle: String = {
            guard useSeason, let r = res else { return "选择分P" }
            let prefix = r.seasonTitle.isEmpty ? "合集" : r.seasonTitle
            return "\(prefix) \(seasonCur)/\(seasonEpisodes.count)"
        }()
        let panelSubtitle = useSeason ? "共 \(seasonEpisodes.count) 集" : "共 \(res?.pages.count ?? 0) P"
        let count = useSeason ? seasonEpisodes.count : (res?.pages.count ?? 0)
        let wantH = 46 + CGFloat(max(count, 1)) * 40 + 6
        let limit = min(size.height * 0.6, 400)
        return rightPanel(size: size, safeTop: safeTop, anchor: anchor,
                          height: min(wantH, limit), onClose: { closePartsPanel() }) {
            VStack(spacing: 0) {
                panelHeader(panelTitle, sub: panelSubtitle, onClose: { closePartsPanel() })
                Divider().background(Film.line)
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            if useSeason {
                                ForEach(seasonEpisodes, id: \.index) { ep in
                                    seasonRow(ep, currentBvid: res?.bvid ?? "")
                                        .id(ep.index)
                                }
                            } else {
                                ForEach(res?.pages ?? [], id: \.page) { p in
                                    partsRow(p, current: cur)
                                        .id(p.page)
                                }
                            }
                        }
                    }
                    .onAppear {
                        DispatchQueue.main.async {
                            proxy.scrollTo(useSeason ? seasonCur : cur, anchor: .center)
                        }
                    }
                }
            }
        }
    }
    /// 换源/切P仅房主可用：成员点击提示无权（协议层 handleUsers 也只认房主片源）
    private func guardOwnerSwitch() -> Bool {
        guard sync.isOwner else {
            state.toast("只有房主可以更换视频/切换分P")
            return false
        }
        return true
    }

    private func partsRow(_ p: BiliPage, current: Int) -> some View {
        let on = p.page == current
        return Button {
            closePartsPanel()
            if !on { switchPage(p.page) }
        } label: {
            HStack(spacing: 6) {
                Text("P\(p.page)")
                    .font(Theme.Typo.caption(.bold))
                    .foregroundColor(on ? Film.accent : Film.text2)
                    .frame(minWidth: 24, alignment: .leading)
                Text(p.part.isEmpty ? "第 \(p.page) P" : p.part)
                    .font(Theme.Typo.caption(on ? .semibold : .regular))
                    .foregroundColor(on ? Film.accent : Film.text1)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if p.duration > 0 {
                    Text(partsDur(p.duration))
                        .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                }
                if on {
                    Text("播放中").font(Theme.Typo.caption(.semibold))
                        .foregroundColor(Film.accent)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? Film.rowOn : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    /// 合集（ugc_season）单集行：当前集按 bvid 命中高亮（与安卓 showPartsPanel 合集分支一致）
    private func seasonRow(_ ep: SeasonEpisode, currentBvid: String) -> some View {
        let on = !currentBvid.isEmpty && ep.bvid == currentBvid
        return Button {
            closePartsPanel()
            if !on { switchSeasonEpisode(ep.index) }
        } label: {
            HStack(spacing: 6) {
                Text("\(ep.index)")
                    .font(Theme.Typo.caption(.bold))
                    .foregroundColor(on ? Film.accent : Film.text2)
                    .frame(minWidth: 24, alignment: .leading)
                Text(ep.title.isEmpty ? (ep.part.isEmpty ? "第 \(ep.index) 集" : ep.part) : ep.title)
                    .font(Theme.Typo.caption(on ? .semibold : .regular))
                    .foregroundColor(on ? Film.accent : Film.text1)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if ep.duration > 0 {
                    Text(partsDur(ep.duration))
                        .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                }
                if on {
                    Text("播放中").font(Theme.Typo.caption(.semibold))
                        .foregroundColor(Film.accent)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? Film.rowOn : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
    }

    private func partsDur(_ sec: Int) -> String {
        let h = sec / 3600, m = (sec % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        return "\(max(1, m))m"
    }

    private func closePartsPanel() {
        withAnimation(Theme.Motion.ui) { showParts = false }
        scheduleAutoHide()
    }

    var switchSourceSheet: some View {
        SheetMenu(title: "更换视频", subtitle: "粘贴 B 站链接或从夸克网盘选片", items: [
            SheetMenuItem("从夸克网盘选片 · 会员满速") { if guardOwnerSwitch() { showQuark = true } },
            SheetMenuItem("粘贴 B 站链接换源") { if guardOwnerSwitch() { showSwitchInput = true } }
        ], cancelTitle: "取消", cancelAction: { })
    }

    /// 切换分 P（对齐安卓 switchPage）：复用已有 pages 元数据只请求 playurl，避免重复请求 view 被风控导致「无法解析分P」
    /// 互斥锁 / 20s 看门狗 / 代际令牌统一收在 SyncController（对齐安卓 loading 看门狗 + loadGen）
    func switchPage(_ target: Int) {
        guard sync.isOwner else { state.toast("只有房主可以切换分P"); return }
        guard let res = state.result else { return }
        // 夸克分 P：切集 = 取同目录下一集的直链再走换源管道（只房主可发起）
        if res.isQuark { sync.switchQuarkPart(target); return }
        sync.switchBiliPage(target)
    }

    /// 切换视频合集（ugc_season）某一集：每集是独立 BV 号，须完整 parse，再走换源链路同步房间
    /// （对齐安卓 switchSeasonEpisode；仅房主可切换）
    func switchSeasonEpisode(_ target: Int) {
        sync.switchSeasonEpisode(target)
    }

    /// 字幕列表随片源/分P切换重新加载
    private func reloadSubtitles() {
        refreshAudioTrackCount()
        guard let r = state.result else {
            SubtitleStore.shared.clear()
            return
        }
        if r.isQuark {
            if !r.subFid.isEmpty {
                SubtitleStore.shared.loadExternal(cookie: r.httpCookie, fid: r.subFid, name: r.subName)
            } else {
                SubtitleStore.shared.clear()
                // 无同目录外挂时自动匹配 OpenSubtitles 在线中文字幕（nfo IMDb 精确 + 简中优先 + 时长校验）
                SubtitleStore.shared.loadOnline(
                    cookie: r.httpCookie.isEmpty ? state.quarkCookie : r.httpCookie,
                    fid: r.sourceFid,
                    title: r.title,
                    videoDuration: r.durationSec
                )
            }
            return
        }
        SubtitleStore.shared.load(bvid: r.bvid, cid: r.cid, cookie: state.biliCookie)
    }

    func reloadQuality() {
        guard let res = state.result, !res.isQuark else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let new = try BiliParser.parse(res.bvid, pageIndex: res.currentP, qn: state.currentQn,
                                               cookie: state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip))
                DispatchQueue.main.async {
                    // 服务端可能降级（如未登录/风控拿不到所选档）：把期望档同步成实际档，
                    // 画质按钮与面板高亮才能反映真实画质，后续切P也按实际可用档请求
                    if new.quality > 0 { state.currentQn = new.quality }
                    sync.apply(new, autoPlay: !state.paused, startPos: state.posSec)
                    sync.publish(new)
                }
            } catch { DispatchQueue.main.async { state.toast("切画质失败：\(error.localizedDescription)") } }
        }
    }

    func handleSwitchSource(_ input: String) {
        guard sync.isOwner else { state.toast("只有房主可以更换视频"); return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let res = try BiliParser.parse(input, pageIndex: BiliParser.extractPage(input), qn: state.currentQn,
                                               cookie: state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip))
                DispatchQueue.main.async {
                    sync.apply(res, autoPlay: true, startPos: 0)
                    sync.publish(res)
                    if !state.currentRoom.isEmpty {
                        LocalStore.shared.setRoomSource(state.currentRoom, bvid: res.roomFileId,
                                                        page: res.currentP, title: res.title)
                    }
                    state.toast(state.currentRoom.isEmpty ? "已更换视频" : "已更换视频并同步给房间成员")
                }
            } catch { DispatchQueue.main.async { state.toast("换源失败：\(error.localizedDescription)") } }
        }
    }
}

/** 房间观众 + 聊天面板（竖屏停靠下方 / 横屏右侧浮层，共用） */
struct RoomChatDock: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @State private var input = ""
    @FocusState private var inputFocused: Bool
    @State private var inputResetID = 0
    @State private var lastSentText = ""
    @State private var lastSentAt = Date.distantPast
    var compact: Bool = false
    /// 横屏浮层：面板内也能关闭（与底栏评论按钮 toggle 双向一致）
    var onClose: (() -> Void)? = nil
    /// 胶囊行动作（安卓 Clean 同款）：换P / 邀请 / 换源
    var onPickParts: (() -> Void)? = nil
    var onInvite: (() -> Void)? = nil
    var onSwitchSource: (() -> Void)? = nil
    /// 播放列表：iPad 全屏态的聊天悬浮框内使用（横滑历史片源，点击切源）。
    /// 不传 onPickHistory 或列表为空时整块不渲染，因此 iPhone 停靠区与原有浮层行为不变。
    var historyList: [LocalStore.HistoryEntry] = []
    var onPickHistory: ((LocalStore.HistoryEntry) -> Void)? = nil

    /// 悬浮框里的紧凑历史卡：16:9 封面 + 两行标题 + 时长角标，当前在播高亮
    private func historyMiniCard(_ h: LocalStore.HistoryEntry) -> some View {
        var coverStr = h.cover
        if coverStr.hasPrefix("//") { coverStr = "https:" + coverStr }
        let cur = state.result?.bvid == h.bvid || state.result?.roomFileId == h.bvid
        return Button {
            onPickHistory?(h)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                ZStack(alignment: .bottomTrailing) {
                    AsyncImage(url: URL(string: coverStr)) { ph in
                        if ph.image != nil { ph.image?.resizable().scaledToFill() }
                        else { Theme.surface2 }
                    }
                    .frame(width: 148, height: 84).clipped().cornerRadius(8)
                    if h.durationSec > 0 {
                        Text(fmtTime(Double(h.durationSec)))
                            .font(Theme.Typo.caption(.medium)).foregroundColor(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(Color.black.opacity(0.7)).cornerRadius(5).padding(3)
                    }
                    if cur {
                        Text("在播").font(Theme.Typo.caption(.bold)).foregroundColor(Theme.onPrimary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.accent).cornerRadius(5)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(3)
                    }
                }
                Text(h.title).font(Theme.Typo.caption(cur ? .semibold : .regular))
                    .foregroundColor(Theme.text1).lineLimit(2)
                    .frame(width: 148, alignment: .leading)
            }
            .padding(6)
            .frame(width: 160, alignment: .leading)
            .background(cur ? Theme.surface2 : Theme.surface)
            .cornerRadius(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(cur ? Theme.accent.opacity(0.6) : Color.clear, lineWidth: 1))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(state.currentRoom.isEmpty ? "房间聊天" : "房码 \(state.currentRoom)")
                    .font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.text1)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.surface2).cornerRadius(14)
                    .onTapGesture {
                        if !state.currentRoom.isEmpty {
                            let pass = LocalStore.shared.roomPasscode(state.currentRoom)
                            UIPasteboard.general.string = pass
                            state.toast("进房口令已复制：\(pass)")
                        }
                    }
                Text("· \(state.users.count) 人").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                Spacer()
                if !state.syncStatus.isEmpty {
                    Text(state.syncStatus).font(Theme.Typo.caption()).foregroundColor(Theme.text3).lineLimit(1)
                }
                if let onClose = onClose {
                    Button { onClose() } label: {
                        IconView(icon: .close, size: 14, color: Theme.text2)
                            .frame(width: 26, height: 26)
                            .background(Theme.surface2).clipShape(Circle())
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)

            if !state.users.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.users, id: \.self) { u in
                            HStack(spacing: 4) {
                                Text(u).font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                                if !state.roomOwner.isEmpty && u == state.roomOwner {
                                    Text("房主").font(Theme.Typo.caption(.semibold))
                                        .foregroundColor(Theme.onPrimary).padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(Theme.accent).cornerRadius(4)
                                }
                            }
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(Theme.surface2).cornerRadius(10)
                        }
                    }
                }.padding(.horizontal, 14).padding(.bottom, 7)
            }

            if onInvite != nil || (sync.isOwner && (onPickParts != nil || onSwitchSource != nil)) {
                HStack(spacing: 8) {
                    // 片源只有房主能决定：换P / 换源对成员不出现（此前横屏也漏了这道视觉门禁）
                    if sync.isOwner { dockPill("换P / 分集", onPickParts) }
                    dockPill("邀请好友", onInvite)
                    if sync.isOwner { dockPill("粘贴换源", onSwitchSource) }
                }
                .padding(.horizontal, 14).padding(.bottom, 8)
            }

            Divider().background(Theme.surface2)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if state.chat.isEmpty {
                            Text("还没有聊天消息，打个招呼吧").font(Theme.Typo.caption())
                                .foregroundColor(Theme.text3).frame(maxWidth: .infinity).padding(.top, 18)
                        }
                        ForEach(state.chat) { m in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(m.user).font(Theme.Typo.caption()).foregroundColor(m.mine ? Theme.onPrimary.opacity(0.72) : Theme.text3)
                                    Text(m.text).font(Theme.Typo.caption()).foregroundColor(m.mine ? Theme.onPrimary : Theme.text1)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                            }
                            .padding(9)
                            // 修复浅色主题「黑底黑字看不到评论」：Theme.primary 在浅色下是深墨 #1D1D1F，Theme.text1 也是深墨，
                            // 原先写死 text1 → 黑底黑字。一律「主色底 + 反色字」；他人气泡用随主题翻转的 bubbleOther
                            .background(m.mine ? Theme.primary : Theme.bubbleOther)
                            .cornerRadius(12)
                        }
                    }.padding(12)
                }
                .onChange(of: state.chat.count) { _ in
                    if let last = state.chat.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }

            // 播放列表（全屏悬浮框内）：横滑历史片源，点一下就切过去（仅房主生效，成员点了会提示）
            if onPickHistory != nil && !historyList.isEmpty {
                Divider().background(Theme.surface2)
                HStack(spacing: 6) {
                    Text("播放列表").font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.text2)
                    Text("\(historyList.count) 部").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                    Spacer()
                    if !sync.isOwner {
                        Text("仅房主可切换").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                    }
                }
                .padding(.horizontal, 12).padding(.top, 8)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(historyList.prefix(20), id: \.bvid) { h in
                            historyMiniCard(h)
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                }
            }

            HStack(spacing: 8) {
                TextField("发消息（房间内同步）", text: $input)
                    .foregroundColor(Theme.text1).font(Theme.Typo.caption())
                    .padding(10).background(Theme.surface2).cornerRadius(12)
                    .focused($inputFocused)
                    .id(inputResetID)
                    .submitLabel(.send)
                    .onSubmit { send() }
                Button("发送") { send() }
                    .font(Theme.Typo.caption(.semibold)).foregroundColor(Theme.onPrimary)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.primary).cornerRadius(12)
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
        .background(Theme.bg)
        .onReceive(NotificationCenter.default.publisher(for: .bilisyncFocusChatInput)) { _ in
            inputFocused = true
        }
    }

    private func dockPill(_ title: String, _ action: (() -> Void)?) -> some View {
        Button {
            action?()
        } label: {
            Text(title)
                .font(Theme.Typo.caption(.medium)).foregroundColor(Theme.text1)
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(Theme.surface2).cornerRadius(16)
        }
    }

    func send() {
        let t = input.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        // 先清空并收起键盘：onSubmit（回车）与「发送」按钮在 iDroid 上可能同一次点击同时触发，
        // 清空后第二次调用直接返回；再叠加 1s 同文案去重兜底，避免同一条消息发两次。
        // 递增 inputResetID 强制重建 TextField：iDroid 上仅置 input="" 有时无法清掉输入法残留文本。
        input = ""
        inputFocused = false
        inputResetID += 1
        BiliSyncApp.dismissKeyboard()
        let now = Date()
        if t == lastSentText && now.timeIntervalSince(lastSentAt) < 1.0 { return }
        lastSentText = t
        lastSentAt = now
        sync.sendChat(t)
    }
}

struct SwitchSourceSheet: View {
    let onConfirm: (String) -> Void
    @State private var input = ""
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                Text("粘贴 B 站视频链接 / BV 号").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
                TextEditor(text: $input).foregroundColor(Theme.text1).font(Theme.Typo.caption())
                    .frame(minHeight: 90).padding(8).background(Theme.surface2).cornerRadius(12)
                PrimaryButton(title: "解析并切换") {
                    dismiss()
                    onConfirm(input)
                }
                Spacer()
            }.padding(20).background(Theme.bg)
            .navigationTitle("更换视频").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("取消") { dismiss() } } }
        }
    }
}

/** VLC 画面承载 UIView：完全服从 SwiftUI 分配的 bounds，绝不自行改 frame。
 *  之前强行撑成全屏(390×864)会越界盖住下方聊天面板并拦截全部触摸，导致触控失效；
 *  SwiftUI 通过 AutoLayout 设置本视图尺寸，layoutSubviews 里只做「尺寸有效时 attach」。 */
final class VlcVideoContainer: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        // 不做任何 frame 赋值，避免与 SwiftUI AutoLayout 打架、越界遮挡下方聊天区
        if bounds.width >= 1 && bounds.height >= 1 {
            PlayerEngine.shared.attach(self)
        }
    }
}

final class VlcDrawableHolder: ObservableObject {
    static let shared = VlcDrawableHolder()
    /// 每次重建 VLC 实例都配一个全新 UIView（旧 vout 与旧视图一起退役），
    /// 避免两个 vout 争用同一 CALayer 导致 iDroid 上 OpenGL framebuffer 创建失败。
    @Published private(set) var generation: Int = 0
    private(set) var surface: VlcVideoContainer
    private init() {
        surface = VlcDrawableHolder.makeSurface()
    }
    private static func makeSurface() -> VlcVideoContainer {
        let v = VlcVideoContainer(frame: .zero)
        v.backgroundColor = .black
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 触摸交给 SwiftUI 层（revealControls / 控件按钮），避免 UIKit 视图拦截点击
        v.isUserInteractionEnabled = false
        return v
    }
    /// 由 PlayerEngine 在重建实例时调用（主线程）：换新视图并递增代次驱动 SwiftUI 重新挂载
    @discardableResult
    func renew() -> VlcVideoContainer {
        surface = VlcDrawableHolder.makeSurface()
        generation += 1
        return surface
    }
}

/// SwiftUI 侧包装：监听 holder 代次变化，代次变化时用 .id 强制重建承载视图，挂载全新 surface
struct VlcSurfaceView: View {
    @ObservedObject var holder = VlcDrawableHolder.shared
    var body: some View {
        VlcDrawableView()
            .id(holder.generation)
    }
}

struct VlcDrawableView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        VlcDrawableHolder.shared.surface
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        // 只确保 drawable 绑定，绝不改 frame
        DispatchQueue.main.async {
            if uiView.bounds.width >= 1 && uiView.bounds.height >= 1 {
                PlayerEngine.shared.attach(uiView)
            }
        }
    }
}

/** 音轨选择面板：右侧小窗内容（深色毛玻璃内恒白字），列出 mpv 音轨，切换 aid */
struct AudioPanel: View {
    @State private var tracks: [(id: Int, label: String, trail: String)] = []
    @State private var curAid: String = ""
    @State private var loaded = false
    let onClose: () -> Void

    private func load() {
        PlayerEngine.shared.audioTracks { list, aid in
            tracks = list
            curAid = aid
            loaded = true
        }
    }

    private func row(_ id: String, label: String, trail: String) -> some View {
        let current = curAid == id
        return Button {
            onClose()
            PlayerEngine.shared.setAudioTrack(id)
        } label: {
            HStack(spacing: 6) {
                Text(label).font(Theme.Typo.sub(current ? .semibold : .regular))
                    .foregroundColor(current ? Film.accent : Film.text1).lineLimit(1)
                if !trail.isEmpty {
                    Text(trail).font(Theme.Typo.caption()).foregroundColor(Film.text3)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Film.chip).cornerRadius(4)
                }
                Spacer(minLength: 4)
                if current { Text("✓").font(Theme.Typo.caption(.bold)).foregroundColor(Film.accent) }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? Film.rowOn : Color.clear)
            .cornerRadius(10)
            .contentShape(Rectangle())
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("选择音轨").font(Theme.Typo.sub(.semibold))
                        .foregroundColor(Film.text1).lineLimit(1)
                    Text("原声 / 国语 / 粤语等 · 切换立即生效")
                        .font(Theme.Typo.caption()).foregroundColor(Film.text3).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { onClose() } label: {
                    Text("✕").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text2)
                        .frame(width: 28, height: 28).background(Film.chip).cornerRadius(14)
                }
                .frame(width: 40, height: 40)
            }
            .padding(.leading, 14).padding(.trailing, 4)
            .frame(height: 46)
            Divider().background(Film.line)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 4) {
                    if tracks.isEmpty {
                        Text(loaded ? "当前片源没有可选音轨" : "正在读取音轨…")
                            .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8).padding(.vertical, 10)
                    } else {
                        ForEach(tracks, id: \.id) { t in
                            row(String(t.id), label: t.label, trail: t.trail)
                        }
                        Divider().background(Film.line).padding(.vertical, 4)
                        row("no", label: "关闭音轨", trail: "")
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 6)
            }
        }
        .onAppear { load() }
    }
}

/** 画质选择面板：右侧小窗内容（深色毛玻璃内恒白字），列出 B 站全部档位或夸克已就绪档 */
struct QualityPanel: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @State private var quarkOpts: [(prefer: String, label: String)] = []
    @State private var quarkLoaded = false
    let onClose: () -> Void
    let onSelect: (Int) -> Void

    private var isQuarkSource: Bool { state.result?.isQuark ?? false }
    /// 夸克片源时不渲染 B 站档位（协议不同源），改渲染夸克已就绪档
    private var biliRows: [(Int, String, String)] { isQuarkSource ? [] : all }

    private func loadQuarkOptions() {
        guard isQuarkSource, quarkOpts.isEmpty, let r = state.result, !r.sourceFid.isEmpty else { return }
        let ck = r.httpCookie.isEmpty ? state.quarkCookie : r.httpCookie
        let fid = r.sourceFid
        DispatchQueue.global(qos: .utility).async {
            let opts = (try? QuarkParser.playOptions(ck, fid: fid)) ?? []
            DispatchQueue.main.async { quarkLoaded = true; quarkOpts = opts }
        }
    }

    @ViewBuilder
    private func quarkRow(_ opt: (prefer: String, label: String)) -> some View {
        let cur = (state.result?.quarkResolution ?? "").lowercased()
        let current = !cur.isEmpty && (cur == opt.prefer
            || QuarkParser.resolutionLabel(cur) == opt.label)
        let canPick = sync.isOwner
        Button {
            guard canPick else { state.toast("只有房主可以切换画质"); return }
            onClose()
            sync.switchQuarkQuality(opt.prefer)
        } label: {
            HStack(spacing: 6) {
                Text(opt.label).font(Theme.Typo.sub(current ? .semibold : .regular))
                    .foregroundColor(canPick ? (current ? Film.accent : Film.text1) : Film.text3)
                Spacer(minLength: 4)
                if current { Text("✓").font(Theme.Typo.caption(.bold)).foregroundColor(Film.accent) }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? Film.rowOn : Color.clear)
            .cornerRadius(10)
            .contentShape(Rectangle())
        }
        .disabled(!canPick)
    }

    private let all: [(Int, String, String)] = [
        (BiliQuality.q4K, "4K", "VIP"),
        (BiliQuality.q1080P, "1080P+", "VIP"),
        (116, "1080P60", "VIP"),
        (BiliQuality.q1080, "1080P", "登录"),
        (BiliQuality.q720, "720P", ""),
        (BiliQuality.q480, "480P", ""),
        (BiliQuality.q360, "360P", "")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(isQuarkSource ? "夸克画质档位" : "选择画质")
                        .font(Theme.Typo.sub(.semibold)).foregroundColor(Film.text1).lineLimit(1)
                    if isQuarkSource {
                        Text("只列已转码就绪档 · 换档从当前位置续播")
                            .font(Theme.Typo.caption()).foregroundColor(Film.text3).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Button { onClose() } label: {
                    Text("✕").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text2)
                        .frame(width: 28, height: 28).background(Film.chip).cornerRadius(14)
                }
                .frame(width: 40, height: 40)
            }
            .padding(.leading, 14).padding(.trailing, 4)
            .frame(height: 46)
            Divider().background(Film.line)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 4) {
                    if isQuarkSource {
                        if quarkOpts.isEmpty {
                            Text(quarkLoaded ? "没读到夸克可用转码档（可能还在转码中），请稍后再试"
                                             : "正在读取夸克可用档位…")
                                .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 10)
                        } else {
                            ForEach(quarkOpts, id: \.prefer) { opt in quarkRow(opt) }
                        }
                    }
                    ForEach(biliRows, id: \.0) { qn, label, need in
                        let allowed = qn <= BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip)
                        let current = state.effectiveQn == qn
                        Button {
                            if allowed {
                                onClose()
                                onSelect(qn)
                            } else {
                                state.toast(need == "VIP" ? "\(label) 需要 B 站大会员" : "\(label) 需要登录 B 站账号")
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(label).font(Theme.Typo.sub(current ? .semibold : .regular))
                                    .foregroundColor(allowed ? (current ? Film.accent : Film.text1) : Film.text3)
                                if !need.isEmpty {
                                    Text(need).font(Theme.Typo.caption()).foregroundColor(Film.text3)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Film.chip).cornerRadius(4)
                                }
                                Spacer(minLength: 4)
                                if current { Text("✓").font(Theme.Typo.caption(.bold)).foregroundColor(Film.accent) }
                                else if !allowed { Text("锁定").font(Theme.Typo.caption()).foregroundColor(Film.text3) }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 40)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(current ? Film.rowOn : Color.clear)
                            .cornerRadius(10)
                            .contentShape(Rectangle())
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 8)
            }
        }
        .onAppear { loadQuarkOptions() }
    }
}

/** 分享房间右侧小窗内容：口令 + 二维码 + 复制/分享（深色毛玻璃 Film 色板，紧凑上浮，替代原整屏 sheet） */
struct RoomInvitePanel: View {
    @ObservedObject var state = AppState.shared
    @State private var share = false
    let onClose: () -> Void

    private var pin: String { LocalStore.shared.roomPin(state.currentRoom) }
    private var hasPin: Bool { pin.count == 4 }
    private var passcode: String { LocalStore.shared.roomPasscode(state.currentRoom) }
    private var link: String {
        "bilisync://join?room=\(state.currentRoom)" + (hasPin ? "&pin=\(pin)" : "")
    }

    private func makeQr(_ text: String, _ size: CGFloat) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(text.data(using: .utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = filter.outputImage else { return nil }
        let scale = size / out.extent.width
        let scaled = out.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏（与画质/选集面板同款：标题 + 副标题 + 圆形 ✕）
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("分享房间").font(Theme.Typo.sub(.semibold)).foregroundColor(Film.text1).lineLimit(1)
                    Text("好友点开链接即可加入并同步播放").font(Theme.Typo.caption()).foregroundColor(Film.text3).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { onClose() } label: {
                    Text("✕").font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text2)
                        .frame(width: 28, height: 28).background(Film.chip).cornerRadius(14)
                }
                .frame(width: 40, height: 40)
            }
            .padding(.leading, 14).padding(.trailing, 4)
            .frame(height: 46)
            Divider().background(Film.line)

            VStack(spacing: 10) {
                // 口令卡：整块可点复制（可交互即明确 + 轻提示）
                Button {
                    UIPasteboard.general.string = passcode
                    state.toast("进房口令 \(passcode) 已复制")
                } label: {
                    VStack(spacing: 4) {
                        Text(hasPin ? "进房口令（点击复制）" : "房间码（点击复制）")
                            .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                        Text(passcode)
                            .font(Theme.Typo.value(.bold))
                            .foregroundColor(Film.text1)
                            .kerning(1.2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Film.chip).cornerRadius(12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)

                // 二维码：白底圆角卡（深色面板内保证扫码对比度）
                if let qr = makeQr(link, 116) {
                    Image(uiImage: qr).interpolation(.none).resizable()
                        .frame(width: 116, height: 116)
                        .padding(8).background(Color.white).cornerRadius(12)
                        .frame(maxWidth: .infinity)
                }

                // 主操作：复制邀请链接；次操作：系统分享
                Button {
                    UIPasteboard.general.string = link
                    state.toast("房间邀请链接已复制，发给好友即可一起看")
                } label: {
                    Text("复制邀请链接")
                        .font(Theme.Typo.caption(.semibold)).foregroundColor(Color.black.opacity(0.85))
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(Film.accent).cornerRadius(10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)
                Button { share = true } label: {
                    Text("分享…")
                        .font(Theme.Typo.caption(.semibold)).foregroundColor(Film.text1)
                        .frame(maxWidth: .infinity).frame(height: 40)
                        .background(Film.chip).cornerRadius(10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pressable)

                Text(hasPin ? "手动输入时填上面的进房口令即可，无需分开输两个码。"
                            : "好友点链接一键进入，或在首页输入房间码 \(state.currentRoom) 加入。")
                    .font(Theme.Typo.caption()).foregroundColor(Film.text3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .sheet(isPresented: $share) {
            let manual = hasPin ? "进房口令 \(passcode)（手动输入填这一串即可）" : "房间码 \(state.currentRoom)"
            ActivityShareSheet(items: ["来 BiliSync 一起看 B 站吧！\(manual)，点开链接自动加入：\(link)"])
        }
    }
}

struct SheetMenuItem {
    let title: String
    let action: () -> Void
    init(_ title: String, _ action: @escaping () -> Void) { self.title = title; self.action = action }
}

/** 通用底部菜单 sheet：替代 UIAlertController(.actionSheet) 在 iDroid 上弹不出的兼容问题 */
struct SheetMenu: View {
    let title: String
    var subtitle: String? = nil
    let items: [SheetMenuItem]
    let cancelTitle: String
    let cancelAction: () -> Void
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.text2)
                .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.vertical, 12)
            if let sub = subtitle {
                Text(sub).font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                    .frame(maxWidth: .infinity).padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider().background(Theme.surface2)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(items.indices), id: \.self) { i in
                        Button {
                            dismiss()
                            items[i].action()
                        } label: {
                            Text(items[i].title).font(Theme.Typo.sub()).foregroundColor(Theme.text1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 18).padding(.vertical, 13)
                        }
                        Divider().background(Theme.surface2).padding(.leading, 18)
                    }
                }
            }
            Button {
                dismiss()
                cancelAction()
            } label: {
                Text(cancelTitle).font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.accent)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
            }
        }
        .background(.regularMaterial)
        .cornerRadius(18)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }
}
