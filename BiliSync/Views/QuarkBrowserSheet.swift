import SwiftUI

/** 夸克网盘浏览器（首页入口 + 播放页「更换视频 → 夸克」共用）：Cookie 输入区智能显隐 */
struct QuarkBrowserSheet: View {
    @ObservedObject var state = AppState.shared
    @ObservedObject var sync = SyncController.shared
    @Environment(\.dismiss) var dismiss
    @State private var cookieInput = LocalStore.shared.quarkCookie
    @State private var showCookie = LocalStore.shared.quarkCookie.isEmpty
    @State private var dirStack: [(fid: String, name: String)] = [("0", "根目录")]
    @State private var files: [QuarkParser.QuarkFile] = []
    @State private var hasMore = false
    @State private var page = 1
    @State private var status = "未验证 · 填 Cookie 后点「测试登录」"
    @State private var loading = false
    @State private var fromPlayer = false

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                if showCookie {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("夸克 Cookie").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.text2)
                        TextEditor(text: $cookieInput)
                            .foregroundColor(Theme.text1).font(.system(size: 12))
                            .frame(minHeight: 78)
                            .padding(8).background(Theme.surface2).cornerRadius(12)
                        Text("Chrome 登录 pan.quark.cn → F12 → Network → 点任意 drive-pc.quark.cn 请求 → Request Headers 里 Cookie: 只复制冒号后的一整段（须含 __pus、__puus，不要带 Cookie: 前缀、引号或花括号）。私有文件需会员账号才能满速。")
                            .font(.system(size: 11)).foregroundColor(Theme.text3)
                        PrimaryButton(title: "测试登录并列出文件") { loadDir("0", "根目录", 1) }
                    }
                } else {
                    HStack {
                        Text("已登录 · \(dirStack.last?.name ?? "根目录")").font(.system(size: 13, weight: .medium)).foregroundColor(Theme.text1)
                        Spacer()
                        Button("更换 Cookie") { showCookie = true }
                            .font(.system(size: 12)).foregroundColor(Theme.accent)
                    }
                }

                Text(status).font(.system(size: 11)).foregroundColor(Theme.text3)

                if dirStack.count > 1 {
                    Button { dirStack.removeLast(); page = 1; loadDir(dirStack.last!.fid, dirStack.last!.name, 1) } label: {
                        Text("↑ 返回上级（\(dirStack.last?.name ?? "")）").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.accent)
                    }
                }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(files.filter { $0.isDir || $0.isVideo }, id: \.fid) { f in
                            Button { onFile(f) } label: {
                                HStack(spacing: 10) {
                                    Text(Theme.sym(f.isDir ? "folder" : "play.circle"))
                                        .foregroundColor(f.isDir ? Theme.text2 : Theme.accent)
                                    Text(f.name).font(.system(size: 13)).foregroundColor(Theme.text1).lineLimit(1)
                                    Spacer()
                                    Text(f.isDir ? "文件夹" : fmtSize(f.size)).font(.system(size: 11)).foregroundColor(Theme.text3)
                                }
                                .padding(.vertical, 12).padding(.horizontal, 6)
                            }
                        }
                        if hasMore {
                            Button { page += 1; loadDir(dirStack.last!.fid, dirStack.last!.name, page) } label: {
                                Text("↓ 加载下一页").font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.accent)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                            }
                        }
                    }
                }
                if loading { ProgressView().frame(maxWidth: .infinity) }
            }
            .padding(16).background(Theme.bg)
            .navigationTitle("夸克网盘 · 我的网盘").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
            .onAppear { if !cookieInput.isEmpty { loadDir("0", "根目录", 1) } }
        }
    }

    func loadDir(_ fid: String, _ title: String, _ pageNo: Int) {
        let ck = QuarkParser.cleanCookie(cookieInput)
        guard !ck.isEmpty else { status = "请先填写夸克 Cookie"; showCookie = true; return }
        loading = true
        status = "正在读取目录…"
        DispatchQueue.global(qos: .utility).async {
            do {
                // 自动翻完所有页（目录里常混几百个 .nfo/.json 刮削文件，第一页 50 条可能全是它们）
                let folder = try QuarkParser.listAllFolder(ck, pdirFid: fid)
                let visibleCount = folder.files.filter { $0.isDir || $0.isVideo }.count
                DispatchQueue.main.async {
                    loading = false
                    LocalStore.shared.setQuarkCookie(ck)
                    state.quarkCookie = ck
                    showCookie = false
                    state.reloadLocalSettings()
                    files = folder.files
                    hasMore = false
                    status = "已登录 · \(title) · \(visibleCount) 个视频/文件夹（共 \(folder.files.count) 项）"
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    loading = false
                    status = "读取失败：\(msg)"
                    if QuarkParser.looksLikeCookieExpired(msg) {
                        showCookie = true
                        state.toast("夸克 Cookie 可能已失效，请重新粘贴")
                    }
                }
            }
        }
    }

    func onFile(_ f: QuarkParser.QuarkFile) {
        if f.isDir {
            dirStack.append((f.fid, f.name))
            page = 1
            loadDir(f.fid, f.name, 1)
            return
        }
        let ck = QuarkParser.cleanCookie(cookieInput)
        let matchedSub = QuarkParser.matchSubtitles(videoName: f.name, files: files).first
        state.toast("正在获取会员播放流：\(f.name)" + (matchedSub != nil ? "（附带字幕）" : ""))
        DispatchQueue.global(qos: .utility).async {
            do {
                let link = try QuarkParser.getDownloadUrl(ck, fid: f.fid)
                let res = BiliResult(
                    bvid: "quark|\(f.fid)", cid: 0, title: f.name,
                    pages: [BiliPage(cid: 0, page: 1, part: f.name, duration: link.durationSec)],
                    playUrl: link.url, videoUrl: nil, audioUrl: nil, isDash: false,
                    quality: 0, acceptQuality: [0], durationSec: link.durationSec,
                    sourceKind: "quark", sourceFid: f.fid,
                    httpCookie: ck, httpReferrer: QuarkParser.referer, httpUserAgent: QuarkParser.ua,
                    subFid: matchedSub?.fid ?? "", subName: matchedSub?.name ?? ""
                )
                DispatchQueue.main.async {
                    LocalStore.shared.setQuarkCookie(ck)
                    state.quarkCookie = ck
                    state.reloadLocalSettings()
                    dismiss()
                    if !state.currentRoom.isEmpty && !sync.isOwner {
                        state.toast("只有房主可以更换视频")
                        return
                    }
                    if state.currentRoom.isEmpty {
                        state.currentRoom = String(format: "%06d", Int.random(in: 100000...999999))
                        sync.connect(room: state.currentRoom, fileId: res.roomFileId, durationSec: Double(res.durationSec), createAsOwner: true)
                    }
                    sync.publish(res)
                    let now = Int64(Date().timeIntervalSince1970 * 1000)
                    LocalStore.shared.upsertRoom(LocalStore.RoomEntry(code: state.currentRoom, title: f.name,
                                                                     bvid: res.roomFileId, page: 1, ts: now))
                    LocalStore.shared.setRoomSource(state.currentRoom, bvid: res.roomFileId, page: 1, title: f.name)
                    state.toast("夸克取链：\(link.resolution) \(link.isHls ? "会员HLS" : "原文件兜底")")
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    state.toast("取直链失败：\(msg)")
                    if QuarkParser.looksLikeCookieExpired(msg) { showCookie = true }
                }
            }
        }
    }
}
