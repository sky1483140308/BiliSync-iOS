import SwiftUI

/**
 * 「我的」页弹幕设置三个浮层：弹幕源 / 屏蔽关键词 / 中文简繁转换。
 * 遵循 Apple HIG + 项目 Clean UI：字阶 20/16/14/12、8pt 网格、44pt 点击区、
 * 固定图标列保证左基线齐平、单一浮层栈（点进子页在本浮层内替换内容）。
 */

// MARK: - 弹幕源管理

struct DanmakuSourcesSheet: View {
    @ObservedObject var state = AppState.shared
    @Environment(\.dismiss) var dismiss
    @State private var sources = LocalStore.shared.danmakuSources
    @State private var biliOn = LocalStore.shared.biliSearchDanmaku
    /// 单一浮层栈：点进「添加/编辑」时在本浮层内替换内容，绝不叠加第二个 sheet
    @State private var editing: LocalStore.DanmakuSource? = nil
    @State private var showingEdit = false
    @State private var manifestUrl = DanmakuManifest.remoteUrl
    @State private var manifestStatus = ""

    var body: some View {
        NavigationView {
            if showingEdit {
                DanmakuSourceEditView(source: editing) { _ in
                    sources = LocalStore.shared.danmakuSources
                    showingEdit = false
                }
                .navigationTitle(editing == nil ? "添加弹幕源" : "编辑弹幕源")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarLeading) {
                    Button("< 返回") { showingEdit = false }
                } }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(spacing: 0) {
                            dmToggleRow("B站登录搜索", sub: "搜番剧 / 电影 / UP → cid，朋友端零配置", on: biliOn) {
                                biliOn.toggle()
                                LocalStore.shared.biliSearchDanmaku = biliOn
                            }
                            Divider().background(Theme.surface3).padding(.leading, 16)
                            // 自建源（弹性展示，副标题独占整行不裸铺含 Token URL）
                            ForEach(sources, id: \.id) { s in
                                dmToggleRow(s.name, sub: s.url.isEmpty ? "未配置地址 · 点标题编辑" : "已配置 · 点标题编辑地址", on: s.enabled,
                                            onEdit: { editing = s; showingEdit = true }) {
                                    LocalStore.shared.setDanmakuSourceEnabled(id: s.id, on: !s.enabled)
                                    sources = LocalStore.shared.danmakuSources
                                }
                                Divider().background(Theme.surface3).padding(.leading, 16)
                            }
                            dmNavRow("＋ 添加弹幕源") { editing = nil; showingEdit = true }
                        }
                        .background(Theme.surface).cornerRadius(16)

                        // 弹幕源清单热更新（对齐 Danmaku Anywhere：接口改版只改清单，无需重装）
                        VStack(spacing: 0) {
                            dmNavRow("清单热更新", action: {
                                DanmakuManifest.remoteUrl = manifestUrl
                                manifestStatus = "正在检查…"
                                DispatchQueue.global(qos: .utility).async {
                                    let ok = DanmakuManifest.refresh()
                                    DispatchQueue.main.async {
                                        manifestStatus = ok
                                            ? "已更新到 v\(DanmakuManifest.version)"
                                            : "当前 v\(DanmakuManifest.version)（网络不可达则用内置基线）"
                                    }
                                }
                            })
                            Divider().background(Theme.surface3).padding(.leading, 16)
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Text("清单地址").font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                                    TextField("https://gitee.com/.../raw/main/danmaku-manifest.json", text: $manifestUrl)
                                        .font(Theme.Typo.caption()).foregroundColor(Theme.text1)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                                        .onChange(of: manifestUrl) { DanmakuManifest.remoteUrl = $0 }
                                }
                                Text("当前 v\(DanmakuManifest.version)\(DanmakuManifest.updated.isEmpty ? " · 内置基线" : " · \(DanmakuManifest.updated)")\(manifestStatus.isEmpty ? "" : " · \(manifestStatus)")")
                                    .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                                Text("填 Gitee 公开仓库 danmaku-manifest.json 的 raw 链接；留空用内置基线，拉取失败静默回退，不影响播放。")
                                    .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 12)
                        }
                        .background(Theme.surface).cornerRadius(16)

                        Text("内置兜底源（爱奇艺 / 腾讯视频 / 人人）默认启用，仅当 B站与自建源都没有匹配结果时才会启用，无需配置。自建源填御坂 / 弹弹play 兼容地址（到 /api/v1/<Token> 这一层）。")
                            .font(Theme.Typo.caption()).foregroundColor(Theme.text3)
                            .padding(.horizontal, 16)
                    }
                    .padding(16)
                }
                .background(Theme.bg)
                .navigationTitle("弹幕源").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } } }
            }
        }
        .onAppear { sources = LocalStore.shared.danmakuSources; biliOn = LocalStore.shared.biliSearchDanmaku }
    }

    private func dmToggleRow(_ title: String, sub: String, on: Bool,
                             onEdit: (() -> Void)? = nil, action: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Text("").frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.Typo.body()).foregroundColor(Theme.text1).lineLimit(1)
                Text(sub).font(Theme.Typo.caption()).foregroundColor(Theme.text3).lineLimit(1)
                    .truncationMode(.tail)
            }
            .contentShape(Rectangle())
            .onTapGesture { onEdit?() }
            Spacer(minLength: 8)
            Button(action: action) {
                RoundedRectangle(cornerRadius: 13)
                    .fill(on ? Theme.primary : Theme.surface3.opacity(0.85))
                    .frame(width: 46, height: 28)
                    .overlay(Circle().fill(on ? Theme.onPrimary : .white).frame(width: 22, height: 22)
                        .offset(x: on ? 9 : -9))
            }.buttonStyle(.pressable)
        }
        .padding(.horizontal, 16).frame(minHeight: 60)
    }

    private func dmNavRow(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text("").frame(width: 24)
                Text(title).font(Theme.Typo.body()).foregroundColor(Theme.accent)
                Spacer()
                Text(">").font(Theme.Typo.sub()).foregroundColor(Theme.text3).frame(width: 16)
            }
            .padding(.horizontal, 16).frame(minHeight: 52).contentShape(Rectangle())
        }.buttonStyle(.pressable)
    }
}

// MARK: - 添加 / 编辑自建源

struct DanmakuSourceEditView: View {
    let source: LocalStore.DanmakuSource?
    let onSave: (LocalStore.DanmakuSource) -> Void
    @State private var name = ""
    @State private var url = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 0) {
                HStack {
                    Text("名称").font(Theme.Typo.body()).foregroundColor(Theme.text1).frame(width: 56)
                    TextField("例如：御坂弹幕", text: $name)
                        .font(Theme.Typo.body()).foregroundColor(Theme.text1)
                }
                .padding(.horizontal, 16).frame(minHeight: 52)
                Divider().background(Theme.surface3).padding(.leading, 16)
                VStack(alignment: .leading, spacing: 4) {
                    Text("接口地址").font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                    TextField("http://192.168.5.10:7768/api/v1/<Token>", text: $url)
                        .font(Theme.Typo.sub()).foregroundColor(Theme.text1)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .background(Theme.surface).cornerRadius(16)
            Text("填到 /api/v1/<Token> 这一层，App 会拼接 /search/anime、/search/episodes、/comment/{episodeId}。地址仅保存在本机，不随房间传给他人。")
                .font(Theme.Typo.caption()).foregroundColor(Theme.text3).padding(.horizontal, 16)
            Spacer()
            Button("保存") {
                let s = source == nil
                    ? LocalStore.shared.addDanmakuSource(name: name.isEmpty ? "自建源" : name, url: url)
                    : LocalStore.DanmakuSource(id: source!.id, name: name.isEmpty ? "自建源" : name,
                                               url: url, enabled: source!.enabled)
                if source != nil {
                    var list = LocalStore.shared.danmakuSources
                    if let idx = list.firstIndex(where: { $0.id == s.id }) { list[idx] = s }
                    LocalStore.shared.danmakuSources = list
                }
                onSave(s)
            }
            .font(Theme.Typo.sub(.semibold)).foregroundColor(Theme.onPrimary)
            .frame(maxWidth: .infinity, minHeight: 46).background(Theme.primary).cornerRadius(16)
            .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(16).background(Theme.bg)
        .onAppear { name = source?.name ?? ""; url = source?.url ?? "" }
    }
}

// MARK: - 屏蔽关键词

struct DanmakuBlockWordsSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var text = LocalStore.shared.danmakuBlockWords

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                Text("逗号、换行或分号分隔；命中即不显示该条弹幕。")
                    .font(Theme.Typo.caption()).foregroundColor(Theme.text2)
                TextEditor(text: $text)
                    .font(Theme.Typo.sub()).foregroundColor(Theme.text1)
                    .frame(minHeight: 180)
                    .padding(8).background(Theme.surface).cornerRadius(14)
                Spacer()
            }
            .padding(16).background(Theme.bg)
            .navigationTitle("屏蔽关键词").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("保存") { LocalStore.shared.danmakuBlockWords = text; dismiss() }
                }
            }
        }
    }
}

// MARK: - 中文简繁转换

struct DanmakuConvertPicker: View {
    @Environment(\.dismiss) var dismiss
    @State private var mode = LocalStore.shared.danmakuConvertMode
    private let opts = [(0, "不转换"), (1, "转简体"), (2, "转繁体")]

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ForEach(opts, id: \.0) { m, label in
                    Button {
                        mode = m
                        LocalStore.shared.danmakuConvertMode = m
                    } label: {
                        HStack {
                            Text(label).font(Theme.Typo.body()).foregroundColor(Theme.text1)
                            Spacer()
                            if mode == m { Text("√").font(Theme.Typo.body(.semibold)).foregroundColor(Theme.accent) }
                        }
                        .padding(.horizontal, 16).frame(minHeight: 52).contentShape(Rectangle())
                    }.buttonStyle(.pressable)
                    if m != 2 { Divider().background(Theme.surface3).padding(.leading, 16) }
                }
                Spacer()
            }
            .padding(16).background(Theme.bg)
            .navigationTitle("中文简繁转换").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } } }
        }
    }
}
