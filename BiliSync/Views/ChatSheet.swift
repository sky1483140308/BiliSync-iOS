import SwiftUI

struct ChatSheet: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @Environment(\.dismiss) var dismiss
    @State private var input = ""
    @FocusState private var inputFocused: Bool
    @State private var inputResetID = 0
    @State private var lastSentText = ""
    @State private var lastSentAt = Date.distantPast
    @State private var showMembers = true

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                if showMembers && !state.users.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(state.users, id: \.self) { u in
                                HStack(spacing: 4) {
                                    Text(u).font(Theme.Typo.caption()).foregroundColor(Theme.text1)
                                    if !state.roomOwner.isEmpty && u == state.roomOwner {
                                        Text("房主").font(Theme.Typo.caption(.semibold))
                                            .foregroundColor(Theme.onPrimary).padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(Theme.accent).cornerRadius(4)
                                    }
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Theme.surface2).cornerRadius(12)
                            }
                        }
                    }.padding(10)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(state.chat) { m in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(m.user).font(Theme.Typo.caption()).foregroundColor(m.mine ? Theme.onPrimary.opacity(0.72) : Theme.text3)
                                        Text(m.text).font(Theme.Typo.sub()).foregroundColor(m.mine ? Theme.onPrimary : Theme.text1)
                                        .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                }
                                // 同 RoomChatDock 修复：浅色下自己的气泡是深墨底，必须配反色字才看得见
                                .padding(10).background(m.mine ? Theme.primary : Theme.bubbleOther).cornerRadius(12)
                                // 自己的气泡：白底 + 深色文字（定稿 §6.1 主操作唯一化）
                            }
                        }.padding(12)
                    }
                    .onChange(of: state.chat.count) { _ in
                        if let last = state.chat.last { withAnimation { proxy.scrollTo(last.id, anchor: .bottom) } }
                    }
                }
                HStack {
                    TextField("发消息（房间内同步）", text: $input)
                        .foregroundColor(Theme.text1).padding(12).background(Theme.surface2).cornerRadius(14)
                        .focused($inputFocused).id(inputResetID)
                        .submitLabel(.send).onSubmit { send() }
                    Button("发送") { send() }
                        .font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.onPrimary)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .background(Theme.primary).cornerRadius(14)
                        .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                }.padding(12)
            }
            .background(Theme.bg)
            .navigationTitle("房间聊天 · \(state.currentRoom)").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
        }
    }

    func send() {
        let t = input.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        // 立即清空 + 失焦 + 重建 TextField，避免 iDroid 输入法残留文本与 onSubmit/按钮双发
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

// MARK: - 各类设置弹窗

struct LoginSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    @State private var qrImage: UIImage?
    @State private var qrKey = ""
    @State private var message = "点击「扫码登录」生成二维码"
    @State private var polling = false

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Text("B 站扫码登录").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
                if state.isLoggedIn {
                    Text("已登录：\(state.uname) \(state.vipLabel)").foregroundColor(Theme.text1)
                    SecondaryButton(title: "退出登录") {
                        BiliLogin.logout(); state.reloadAccount(); dismiss()
                    }
                } else {
                    if let img = qrImage {
                        Image(uiImage: img).resizable().interpolation(.none).frame(width: 220, height: 220)
                            .background(Color.white).cornerRadius(12)
                    }
                    Text(message).font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                    PrimaryButton(title: polling ? "等待扫码…" : "扫码登录") { startLogin() }
                        .disabled(polling)
                }
                Spacer()
            }.padding(20).background(Theme.bg)
            .navigationTitle("账号").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { polling = false; dismiss() } } }
        }
    }

    func startLogin() {
        do {
            let s = try BiliLogin.generateQr()
            qrImage = s.image; qrKey = s.key; polling = true; message = "等待扫码…"
            DispatchQueue.global(qos: .utility).async {
                while true {
                    let r = BiliLogin.poll(qrKey)
                    switch r {
                    case .waiting(let m): DispatchQueue.main.async { message = m }
                    case .success(let sess, let ck, let acc):
                        DispatchQueue.main.async {
                            BiliLogin.save(sess, ck, acc)
                            state.reloadAccount(); polling = false; message = "登录成功：\(acc.uname)"
                            dismiss()
                        }; return
                    case .expired(let m):
                        DispatchQueue.main.async { message = m; polling = false }; return
                    case .error(let m):
                        DispatchQueue.main.async { message = m; polling = false }; return
                    }
                }
            }
        } catch { message = error.localizedDescription }
    }
}

struct ServerSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    @State private var host = LocalStore.shared.syncHost
    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                Text("同步服务器").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
                Text("手机和电脑必须连同一台 Syncplay 服务器才能进同一房间。公共服 syncplay.pl（默认）；局域网自建可填电脑 IP（电脑上运行 syncplayServer.exe，端口 8995）。")
                    .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                TextField("syncplay.pl 或 电脑局域网 IP", text: $host)
                    .foregroundColor(Theme.text1).padding(12).background(Theme.surface2).cornerRadius(12)
                    .disableAutocorrection(true)
                PrimaryButton(title: "保存") {
                    LocalStore.shared.setSyncHost(host)
                    state.syncHost = LocalStore.shared.syncHost
                    dismiss()
                }
                SecondaryButton(title: "恢复默认") {
                    LocalStore.shared.setSyncHost(LocalStore.defaultSyncHost)
                    state.syncHost = LocalStore.defaultSyncHost
                    dismiss()
                }
                Spacer()
            }.padding(20).background(Theme.bg)
            .navigationTitle("同步服务器").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
        }
    }
}

struct NicknameSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    @State private var nick = LocalStore.shared.nickname
    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                Text("房间昵称").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
                Text("房间内显示的名字（≤16 字），修改后自动以新名字重连").font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                TextField("输入昵称", text: $nick).foregroundColor(Theme.text1)
                    .padding(12).background(Theme.surface2).cornerRadius(12)
                PrimaryButton(title: "保存") {
                    LocalStore.shared.setNickname(nick)
                    state.nickname = LocalStore.shared.nickname
                    if !state.currentRoom.isEmpty {
                        let room = state.currentRoom
                        let wasOwner = SyncController.shared.isOwner
                        let res = state.result
                        SyncController.shared.disconnect()
                        // 房主改名：以房主身份重连（本地房主记录同步为新昵称）并重发片源/OWNER 广播；
                        // 普通成员改名只重连、不发布 —— 否则成员改个名会顺手把自己发布成房主
                        SyncController.shared.connect(room: room, createAsOwner: wasOwner)
                        if wasOwner, let r = res { SyncController.shared.publish(r) }
                    }
                    dismiss()
                }
                Spacer()
            }.padding(20).background(Theme.bg)
            .navigationTitle("昵称").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
        }
    }
}

struct InviteLinkSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var text = ""
    @State private var errorMsg = ""
    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                Text("粘贴邀请链接 / 房间码").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
                TextEditor(text: $text).foregroundColor(Theme.text1).font(Theme.Typo.caption())
                    .frame(minHeight: 100).padding(8).background(Theme.surface2).cornerRadius(12)
                if !errorMsg.isEmpty {
                    Text(errorMsg).font(Theme.Typo.caption()).foregroundColor(.red)
                }
                PrimaryButton(title: "加入房间") {
                    if let q = parseInvite(text) {
                        NotificationCenter.default.post(name: .bilisyncOpenJoin, object: q)
                        dismiss()
                    } else {
                        errorMsg = "格式不正确：请粘贴 bilisync:// 邀请链接或 1–35 位房间码"
                    }
                }
                Spacer()
            }.padding(20).background(Theme.bg)
            .navigationTitle("链接加入").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
        }
    }

    /// 先按 URL 解析 room 参数；失败时兼容纯房间码（去首尾空白、转大写、长度 1–35）
    func parseInvite(_ s: String) -> [String: String]? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed),
           let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            var q: [String: String] = [:]
            for i in items { q[i.name] = i.value }
            if let room = q["room"], !room.isEmpty { return q }
        }
        let code = trimmed.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard (1...35).contains(code.count) else { return nil }
        return ["room": code]
    }
}

struct MoreSettingsSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationView {
            List {
                Section("画质") {
                    let opts = BiliQuality.options(loggedIn: state.isLoggedIn, isVip: state.isVip)
                    ForEach(opts.indices, id: \.self) { i in
                        let qn = opts[i].0
                        let label = opts[i].1
                        Button {
                            state.currentQn = qn
                            if let res = state.result, !res.isQuark {
                                reloadQuality()
                            }
                        } label: {
                            HStack { Text(label); Spacer()
                                if state.currentQn == qn { Text(Theme.sym("checkmark")).foregroundColor(Theme.accent) } }
                        }.foregroundColor(Theme.text1)
                    }
                }
                Section("弹幕") {
                    Toggle("显示弹幕", isOn: $state.danmakuOn)
                    Toggle("不遮挡底部字幕", isOn: $state.danmakuBottomReserve)
                        .onChange(of: state.danmakuBottomReserve) { LocalStore.shared.setDanmakuBottomReserve($0) }
                    VStack(alignment: .leading) {
                        Text("弹幕区域：\(coverageLabel(state.danmakuCoverage))")
                        Slider(value: $state.danmakuCoverage, in: 0.2...1.0, step: 0.3)
                            .onChange(of: state.danmakuCoverage) { LocalStore.shared.setDanmakuCoverage($0) }
                    }
                    VStack(alignment: .leading) {
                        Text("弹幕字体：\(Int(state.danmakuFontScale * 100))%")
                        Slider(value: $state.danmakuFontScale, in: 0.6...1.6, step: 0.1)
                            .onChange(of: state.danmakuFontScale) { LocalStore.shared.setDanmakuFontScale($0) }
                    }
                }
            }
            .navigationTitle("更多设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } } }
        }
    }

    func coverageLabel(_ f: Float) -> String { f >= 0.99 ? "全屏（100%）" : f >= 0.45 ? "半屏（50%）" : "顶部一条（20%）" }

    func reloadQuality() {
        guard var res = state.result else { return }
        let input = res.bvid.hasPrefix("quark|") ? res.title : (state.currentQn >= 0 ? "https://www.bilibili.com/video/\(res.bvid)" : "")
        _ = input
        DispatchQueue.global(qos: .utility).async {
            do {
                let new = try BiliParser.parse(res.bvid, pageIndex: res.currentP, qn: state.currentQn,
                                               cookie: state.biliCookie,
                                               maxAllowedQn: BiliQuality.maxQn(loggedIn: state.isLoggedIn, isVip: state.isVip))
                DispatchQueue.main.async {
                    SyncController.shared.apply(new, autoPlay: true, startPos: state.posSec)
                    SyncController.shared.publish(new)
                }
            } catch { DispatchQueue.main.async { state.toast("切画质失败：\(error.localizedDescription)") } }
        }
    }
}

/** 在线字幕 Api-Key 设置：夸克 PGS 位图字幕片自动匹配 OpenSubtitles 简中字幕 */
struct OpenSubtitlesSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    @State private var key = LocalStore.shared.openSubtitlesApiKey
    @State private var testing = false
    @State private var resultText = ""

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 14) {
                Text("在线字幕").font(Theme.Typo.title(.bold)).foregroundColor(Theme.text1)
                Text("夸克网盘 PGS 位图字幕无法直接读取时，自动按影片 IMDb / 片名匹配 OpenSubtitles 简体中文字幕并校验时长。免费 Api-Key 可在 opensubtitles.com 注册获取，直连可用无需梯子。")
                    .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                TextField("粘贴 OpenSubtitles Api-Key", text: $key)
                    .foregroundColor(Theme.text1).padding(12).background(Theme.surface2).cornerRadius(12)
                    .disableAutocorrection(true).autocapitalization(.none)
                HStack(spacing: 10) {
                    Button {
                        let k = key.trimmingCharacters(in: .whitespaces)
                        guard !k.isEmpty else { resultText = "请先填写 Api-Key"; return }
                        testing = true; resultText = ""
                        DispatchQueue.global(qos: .utility).async {
                            let r = OpenSubtitlesService.test(k)
                            DispatchQueue.main.async {
                                testing = false
                                resultText = r.1
                                if r.0 {
                                    LocalStore.shared.setOpenSubtitlesApiKey(k)
                                    state.openSubtitlesApiKey = k
                                    state.toast("Api-Key 已保存")
                                }
                            }
                        }
                    } label: {
                        Text(testing ? "测试中…" : "测试并保存")
                            .font(Theme.Typo.body(.semibold)).foregroundColor(Theme.onPrimary)
                            .frame(maxWidth: .infinity, minHeight: 52).background(Theme.primary).cornerRadius(16)
                    }
                    if !LocalStore.shared.openSubtitlesApiKey.isEmpty {
                        Button {
                            key = ""
                            LocalStore.shared.setOpenSubtitlesApiKey("")
                            state.openSubtitlesApiKey = ""
                            resultText = "已清空"
                        } label: {
                            Text("清空").font(Theme.Typo.body(.semibold)).foregroundColor(Theme.text1)
                                .frame(maxWidth: .infinity, minHeight: 52).background(Theme.surface2).cornerRadius(16)
                        }
                    }
                }
                if !resultText.isEmpty {
                    Text(resultText).font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                }
                Spacer()
            }.padding(20).background(Theme.bg)
            .navigationTitle("在线字幕").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
        }
    }
}
