import SwiftUI

/** 底部弹层「开个房间」（对齐安卓 Clean 定稿截图1）：
 *  把手 + × · 大标题/副标题 · B站视频解析/夸克网盘 · 邀请链接填写(可展开) · 体验片(龙猫/天空之城) · 16:9 预览
 */
struct CreateRoomSheet: View {
    let onPickLink: () -> Void
    let onQuark: () -> Void
    let onInviteLink: (String) -> Void
    let onDemo: (String) -> Void
    let onHelp: () -> Void

    @State private var inviteExpanded = false
    @State private var inviteText = ""
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(spacing: 0) {
            // 顶部把手 + 关闭
            ZStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Theme.isDark ? Color(white: 0.45) : Color(white: 0.77))
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Text("×").font(.system(size: 16, weight: .medium))
                            .foregroundColor(Theme.text3)
                            .frame(width: 30, height: 30)
                            .background(Theme.surface2)
                            .clipShape(Circle())
                    }
                    .padding(.trailing, 14)
                }
            }
            .frame(height: 42)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    // Header
                    VStack(alignment: .leading, spacing: 8) {
                        Text("开个房间").font(.system(size: 32, weight: .bold)).foregroundColor(Theme.text1)
                        Text("先选片从哪来，选好视频就能生成房间码")
                            .font(.system(size: 15)).foregroundColor(Theme.text2)
                    }
                    .padding(.horizontal, 6)

                    // 片源两行卡
                    VStack(spacing: 0) {
                        sourceRow(title: "B 站视频解析", sub: "粘贴 BV 号 / B 站链接，自动解析") {
                            dismiss(); onPickLink()
                        }
                        Divider().background(Theme.surface3).padding(.leading, 16)
                        sourceRow(title: "夸克网盘", sub: "Cookie 登录后浏览我的网盘 · 会员满速，选片即开房") {
                            dismiss(); onQuark()
                        }
                    }
                    .background(Theme.surface)
                    .cornerRadius(16)

                    // 邀请链接填写（可展开）
                    VStack(spacing: 0) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) { inviteExpanded.toggle() }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("邀请链接填写").font(.system(size: 17, weight: .medium)).foregroundColor(Theme.text1)
                                    Text("粘贴好友发来的邀请链接或 B 站链接")
                                        .font(.system(size: 13)).foregroundColor(Theme.text3)
                                }
                                Spacer()
                                Text(inviteExpanded ? "⌄" : ">")
                                    .font(.system(size: 15)).foregroundColor(Theme.text3)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 14)
                        }
                        if inviteExpanded {
                            VStack(spacing: 10) {
                                TextField("粘贴邀请链接 / 视频直链", text: $inviteText)
                                    .foregroundColor(Theme.text1).disableAutocorrection(true)
                                    .padding(12).background(Theme.surface2).cornerRadius(12)
                                Button {
                                    let raw = inviteText.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !raw.isEmpty else { return }
                                    dismiss(); onInviteLink(raw)
                                } label: {
                                    Text("填入并生成房间码")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(Theme.onPrimary)
                                        .frame(maxWidth: .infinity).frame(height: 46)
                                        .background(Theme.primary).cornerRadius(14)
                                }
                            }
                            .padding(.horizontal, 14).padding(.bottom, 14)
                        }
                    }
                    .background(Theme.surface)
                    .cornerRadius(16)

                    // 体验片
                    Text("没想好看什么？先用体验片试试")
                        .font(.system(size: 13)).foregroundColor(Theme.text3)
                        .padding(.horizontal, 16).padding(.top, 10)

                    VStack(spacing: 0) {
                        demoRow(ch: "龙", title: "龙猫", sub: "宫崎骏动漫") { dismiss(); onDemo("龙猫 宫崎骏") }
                        Divider().background(Theme.surface3).padding(.leading, 16)
                        demoRow(ch: "天", title: "天空之城", sub: "宫崎骏动漫") { dismiss(); onDemo("天空之城 宫崎骏") }
                    }
                    .background(Theme.surface)
                    .cornerRadius(16)

                    // 16:9 预览播放器（静态占位 + 播放按钮，点击走 B 站解析）
                    Button { dismiss(); onPickLink() } label: {
                        ZStack {
                            Rectangle().fill(Color.black).cornerRadius(16)
                            VStack(alignment: .leading) {
                                Text("B站解析 / 预览")
                                    .font(.system(size: 11)).foregroundColor(.white.opacity(0.72))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(Color.white.opacity(0.12)).cornerRadius(8)
                                Spacer()
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(12)
                            Circle().fill(Color.white.opacity(0.22))
                                .frame(width: 56, height: 56)
                                .overlay(Text("▶").font(.system(size: 20)).foregroundColor(.white))
                        }
                    }
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .padding(.top, 4)

                    // 选片帮助
                    Button { dismiss(); onHelp() } label: {
                        Text("选片帮助").font(.system(size: 15, weight: .medium))
                            .foregroundColor(.blue)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 28)
            }
        }
        .background(Theme.bg)
    }

    private func sourceRow(title: String, sub: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 17, weight: .medium)).foregroundColor(Theme.text1)
                    Text(sub).font(.system(size: 13)).foregroundColor(Theme.text3)
                }
                Spacer()
                Text(">").font(.system(size: 16)).foregroundColor(Theme.text3)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
    }

    private func demoRow(ch: String, title: String, sub: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(ch).font(.system(size: 16, weight: .medium))
                    .foregroundColor(Theme.text3)
                    .frame(width: 38, height: 38).background(Theme.surface2).cornerRadius(10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 17, weight: .medium)).foregroundColor(Theme.text1)
                    Text(sub).font(.system(size: 13)).foregroundColor(Theme.text3)
                }
                Spacer()
                Text("开房").font(.system(size: 16, weight: .medium)).foregroundColor(.blue)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
        }
    }
}
