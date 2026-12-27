import SwiftUI
import UIKit

/** 视频播放页（对应 Android PlayerActivity）：VLC 画面 + 弹幕 + 沉浸式控件 + 更多菜单 */
struct PlayerView: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @ObservedObject var danmaku = DanmakuStore.shared
    @State private var controlsVisible = true
    @State private var showMore = false
    @State private var showQuality = false
    @State private var showSwitch = false
    @State private var showSwitchInput = false
    @State private var showQuark = false
    @State private var showInvite = false
    @State private var switchInput = ""
    @State private var seekValue: Double = 0
    @State private var dragging = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // VLC 画面
            VlcDrawableView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { controlsVisible.toggle() } }
                .onDisappear { PlayerEngine.shared.detach() }

            // 弹幕
            if state.danmakuOn {
                DanmakuView(items: danmaku.items, coverage: CGFloat(state.danmakuCoverage),
                            bottomReserve: state.danmakuBottomReserve, fontScale: CGFloat(state.danmakuFontScale),
                            positionMs: Int64(state.posSec * 1000), playing: !state.paused)
                    .ignoresSafeArea().allowsHitTesting(false)
            }

            // 等待房主下发
            if state.waitingForSource {
                VStack(spacing: 10) {
                    ProgressView().tint(Theme.accent)
                    Text("等待房主下发夸克播放链接…").font(.system(size: 14)).foregroundColor(Theme.text1)
                    Text("需房主在线且片源已开始播放").font(.system(size: 12)).foregroundColor(Theme.text3)
                }
            }

            // 控件层
            if controlsVisible {
                VStack {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }
        }
        .ignoresSafeArea(.keyboard)
        .statusBar(hidden: true)
        .sheet(isPresented: $showQuark) { QuarkBrowserSheet() }
        .sheet(isPresented: $showInvite) { RoomInviteSheet() }
        .sheet(isPresented: $showSwitchInput) { SwitchSourceSheet { input in
            handleSwitchSource(input)
        } }
        .actionSheet(isPresented: $showMore) { moreActionSheet }
        .sheet(isPresented: $showQuality) { QualityPanel { qn in
            state.currentQn = qn
            reloadQuality()
        } }
        .actionSheet(isPresented: $showSwitch) { switchActionSheet }
        .onAppear {
            // 兜底：进房后强制收起首页残留键盘，避免遮挡画面与底部控件
            BiliSyncApp.dismissKeyboard()
            requestOrientation(landscape: true)
            PlayerEngine.shared.onStateChange = { playing, pos, dur in
                state.paused = !playing
                if !dragging { state.posSec = pos }
                if dur > 0 { state.durationSec = dur }
            }
            PlayerEngine.shared.onEnd = { /* 播放结束 */ }
        }
        .onDisappear {
            requestOrientation(landscape: false)
            // 保存房间进度
            if !state.currentRoom.isEmpty, let res = state.result {
                LocalStore.shared.setRoomPos(state.currentRoom, posMs: Int64(state.posSec * 1000),
                                             durMs: Int64(state.durationSec * 1000))
                LocalStore.shared.setRoomSource(state.currentRoom, bvid: res.roomFileId,
                                                page: res.currentP, title: res.title,
                                                posMs: Int64(state.posSec * 1000), durMs: Int64(state.durationSec * 1000))
            }
        }
    }

    /// P0：状态退出替代 dismiss()（ZStack 条件叠加时 @Environment dismiss 无效）
    private func closePlayer() {
        PlayerEngine.shared.detach()
        state.waitingForSource = false
        state.showingPlayer = false
        requestOrientation(landscape: false)
    }

    /// 进入播放页请求横屏，退出恢复竖屏
    /// iDroid 上 requestGeometryUpdate 常常不生效，叠加 KVC setValue(forKey:"orientation") + attemptRotationToDeviceOrientation 兜底
    private func requestOrientation(landscape: Bool) {
        let mask: UIInterfaceOrientationMask = landscape ? .landscapeRight : .portrait
        let target: UIInterfaceOrientation = landscape ? .landscapeRight : .portrait
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
        }
        DispatchQueue.main.async {
            UIDevice.current.setValue(NSNumber(value: target.rawValue), forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    var topBar: some View {
        HStack(spacing: 12) {
            Button { closePlayer() } label: { Text(Theme.sym("chevron.left")).font(.system(size: 20)).foregroundColor(.white) }
            Text(state.result?.title ?? "BiliSync").font(.system(size: 15, weight: .semibold)).foregroundColor(.white).lineLimit(1)
            Spacer()
            if !state.currentRoom.isEmpty {
                Button { showInvite = true } label: { Text(Theme.sym("square.and.arrow.up")).foregroundColor(.white) }
            }
            Button { showQuality = true } label: {
                Text(BiliQuality.name(state.result?.quality ?? state.currentQn)).font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6).background(Color.black.opacity(0.45)).cornerRadius(10)
            }
            Button { showMore = true } label: { Text(Theme.sym("ellipsis")).font(.system(size: 20)).foregroundColor(.white) }
        }
        .padding(.horizontal, 16).padding(.top, 12)
        .background(LinearGradient(colors: [Color.black.opacity(0.7), Color.black.opacity(0)], startPoint: .top, endPoint: .bottom))
    }

    var bottomBar: some View {
        VStack(spacing: 8) {
            // 进度条
            HStack(spacing: 8) {
                Text(fmtTime(state.posSec)).font(.system(size: 11)).foregroundColor(.white).frame(width: 46)
                Slider(value: $seekValue, in: 0...max(1, state.durationSec), onEditingChanged: { editing in
                    dragging = editing
                    if !editing {
                        PlayerEngine.shared.seek(seekValue)
                        state.posSec = seekValue
                        state.seekingByUser = true
                        sync.reportState(true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { state.seekingByUser = false }
                    }
                })
                .onChange(of: state.posSec) { _ in if !dragging { seekValue = state.posSec } }
                .onAppear { seekValue = state.posSec }
                .tint(Theme.accent)
                Text(fmtTime(state.durationSec)).font(.system(size: 11)).foregroundColor(.white).frame(width: 46)
            }
            // 按钮行
            HStack(spacing: 0) {
                ctrlBtn("backward.fill") { PlayerEngine.shared.seek(state.posSec - 10); sync.reportState(true) }
                ctrlBtn(state.paused ? "play.fill" : "pause.fill") {
                    let next = !state.paused
                    PlayerEngine.shared.setPaused(next)
                    state.paused = next
                    sync.reportState(true)
                }
                ctrlBtn("forward.fill") { PlayerEngine.shared.seek(state.posSec + 10); sync.reportState(true) }
                Spacer()
                Button { showSwitch = true } label: { Text("换源").font(.system(size: 13)).foregroundColor(.white) }
                Button { cycleSpeed() } label: { Text("\(fmtSpeed(state.userSpeed))x").font(.system(size: 13, weight: .semibold)).foregroundColor(.white) }
                    .padding(.horizontal, 8)
                Button { state.danmakuOn.toggle() } label: {
                    Text(Theme.sym(state.danmakuOn ? "captions.bubble.fill" : "captions.bubble"))
                        .foregroundColor(state.danmakuOn ? .white : .gray)
                }.padding(.horizontal, 8)
                if !state.currentRoom.isEmpty {
                    Button { sync.syncProgressToRoom() } label: { Text("同步").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.accent) }
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.bottom, 12)
        .background(LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
    }

    func ctrlBtn(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(Theme.sym(icon)).font(.system(size: 22)).foregroundColor(.white).frame(width: 44, height: 44) }
    }

    func fmtSpeed(_ s: Float) -> String { String(format: "%g", s) }

    func cycleSpeed() {
        let list: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]
        let idx = list.firstIndex(where: { abs($0 - state.userSpeed) < 0.01 }) ?? 2
        state.userSpeed = list[(idx + 1) % list.count]
        PlayerEngine.shared.setSpeed(state.userSpeed)
        sync.sendSpeed(state.userSpeed)
        state.toast("倍速 \(fmtSpeed(state.userSpeed))x（已同步房间）")
    }

    var moreActionSheet: ActionSheet {
        var buttons: [ActionSheet.Button] = [
            .default(Text("切换画质（当前 \(BiliQuality.name(state.result?.quality ?? state.currentQn))）")) { showQuality = true },
            .default(Text("倍速：\(fmtSpeed(state.userSpeed))x")) { cycleSpeed() },
            .default(Text(state.danmakuOn ? "关闭弹幕" : "开启弹幕")) { state.danmakuOn.toggle() },
            .default(Text("不遮挡底部字幕：\(state.danmakuBottomReserve ? "已开启" : "已关闭")")) {
                state.danmakuBottomReserve.toggle()
                LocalStore.shared.setDanmakuBottomReserve(state.danmakuBottomReserve)
            },
            .default(Text("解码：\(state.hwdecSoftOnly ? "软解（最稳）" : "硬解·VideoToolbox")（点击切换）")) {
                state.hwdecSoftOnly.toggle()
                LocalStore.shared.setHwdecSoftOnly(state.hwdecSoftOnly)
                if let res = state.result { sync.apply(res, autoPlay: !state.paused, startPos: state.posSec) }
            },
            .default(Text(state.syncEnabled ? "同步观看：开（点击切为独立播放）" : "同步观看：关（点击跟随房间）")) {
                sync.setSyncEnabled(!state.syncEnabled)
            },
            .default(Text(state.currentRoom.isEmpty ? "分享房间链接（先加入房间）" : "分享房间链接（邀请好友进房）")) { showInvite = true },
            .default(Text(state.currentRoom.isEmpty ? "更换视频（换源）" : "更换视频（换源并同步给房间）")) { showSwitch = true }
        ]
        buttons.append(.cancel(Text("退出播放器")) { closePlayer() })
        return ActionSheet(title: Text(state.result?.title ?? "播放器"), buttons: buttons)
    }


    var switchActionSheet: ActionSheet {
        ActionSheet(title: Text("更换视频"), message: Text("粘贴 B 站链接或从夸克网盘选片"), buttons: [
            .default(Text("从夸克网盘选片 · 会员满速")) { showQuark = true },
            .default(Text("粘贴 B 站链接换源")) { showSwitchInput = true },
            .cancel()
        ])
    }

    func reloadQuality() {
        guard let res = state.result, !res.isQuark else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let new = try BiliParser.parse(res.bvid, pageIndex: res.currentP, qn: state.currentQn,
                                               cookie: state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip))
                DispatchQueue.main.async {
                    sync.apply(new, autoPlay: !state.paused, startPos: state.posSec)
                    sync.publish(new)
                }
            } catch { DispatchQueue.main.async { state.toast("切画质失败：\(error.localizedDescription)") } }
        }
    }

    func handleSwitchSource(_ input: String) {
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

struct SwitchSourceSheet: View {
    let onConfirm: (String) -> Void
    @State private var input = ""
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                Text("粘贴 B 站视频链接 / BV 号").font(.system(size: 18, weight: .bold)).foregroundColor(Theme.text1)
                TextEditor(text: $input).foregroundColor(Theme.text1).font(.system(size: 13))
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

/** VLC 画面承载 UIView：在 layoutSubviews 里强制铺满父视图，避免 SwiftUI AutoLayout 把它压成 0×0 */
final class VlcVideoContainer: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        let sb = superview?.bounds ?? .zero
        let target = (sb.width >= 1 && sb.height >= 1) ? sb : UIScreen.main.bounds
        if bounds.size != target.size || bounds.width < 1 || bounds.height < 1 {
            frame = target
        }
    }
}

final class VlcDrawableHolder {
    static let shared = VlcDrawableHolder()
    let view = VlcVideoContainer(frame: UIScreen.main.bounds)
    private init() {
        view.backgroundColor = .black
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }
}

struct VlcDrawableView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = VlcDrawableHolder.shared.view
        DispatchQueue.main.async { PlayerEngine.shared.attach(v) }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            let sb = uiView.superview?.bounds ?? .zero
            let target = (sb.width >= 1 && sb.height >= 1) ? sb : UIScreen.main.bounds
            if uiView.frame.size != target.size { uiView.frame = target }
            if PlayerEngine.shared.player.drawable !== uiView {
                PlayerEngine.shared.attach(uiView)
            }
        }
    }
}

/** 画质选择面板：列出 B 站全部档位（不依赖登录态裁剪，iDroid 上显示稳定） */
struct QualityPanel: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    let onSelect: (Int) -> Void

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
            HStack {
                Text("选择画质").font(.system(size: 18, weight: .bold)).foregroundColor(Theme.text1)
                Spacer()
                Button("关闭") { dismiss() }.foregroundColor(Theme.accent)
            }.padding(16)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(all, id: \.0) { qn, label, need in
                        let allowed = qn <= BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip)
                        let current = (state.result?.quality ?? state.currentQn) == qn
                        Button {
                            if allowed {
                                dismiss()
                                onSelect(qn)
                            } else {
                                state.toast(need == "VIP" ? "\(label) 需要 B 站大会员" : "\(label) 需要登录 B 站账号")
                            }
                        } label: {
                            HStack {
                                Text(label).font(.system(size: 15, weight: current ? .bold : .regular))
                                    .foregroundColor(allowed ? (current ? Theme.accent : Theme.text1) : Theme.text3)
                                if !need.isEmpty {
                                    Text(need).font(.system(size: 10)).foregroundColor(Theme.text3)
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(Theme.surface2).cornerRadius(4)
                                }
                                Spacer()
                                if current { Text("✓").foregroundColor(Theme.accent).font(.system(size: 15, weight: .bold)) }
                                else if !allowed { Text("锁定").font(.system(size: 11)).foregroundColor(Theme.text3) }
                            }
                            .padding(.horizontal, 14).padding(.vertical, 12)
                            .background(current ? Theme.surface2 : Theme.surface).cornerRadius(10)
                        }
                    }
                }.padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
        .background(Theme.bg)
    }
}

struct RoomInviteSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("邀请好友进房").font(.system(size: 20, weight: .bold)).foregroundColor(Theme.text1)
            let link = "bilisync://join?room=\(state.currentRoom)"
            Text(link).font(.system(size: 12)).foregroundColor(Theme.text2).textSelection(.enabled)
            PrimaryButton(title: "复制邀请链接") {
                UIPasteboard.general.string = link
                state.toast("已复制邀请链接")
            }
            SecondaryButton(title: "关闭") { dismiss() }
        }.padding(20).background(Theme.bg)
    }
}
