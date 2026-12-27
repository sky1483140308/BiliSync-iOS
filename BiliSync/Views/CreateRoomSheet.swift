import SwiftUI

struct CreateRoomSheet: View {
    let onCreate: (String, String, Bool) -> Void
    @State private var room = String(format: "%06d", Int.random(in: 100000...999999))
    @State private var url = ""
    @State private var source = 0  // 0 = B站视频, 1 = 夸克网盘
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 18) {
                Text("开一个放映房间").font(.system(size: 22, weight: .bold)).foregroundColor(Theme.text1)
                VStack(alignment: .leading, spacing: 8) {
                    Text("房间码（可分享给好友）").font(.system(size: 13)).foregroundColor(Theme.text2)
                    HStack {
                        TextField("房间码", text: $room)
                            .foregroundColor(Theme.text1).font(.system(size: 18, weight: .semibold))
                            .padding(12).background(Theme.surface2).cornerRadius(12)
                        Button { room = String(format: "%06d", Int.random(in: 100000...999999)) } label: {
                            Text(Theme.sym("arrow.clockwise")).foregroundColor(Theme.accent).padding(12)
                        }
                    }
                }
                Text("片源").font(.system(size: 13)).foregroundColor(Theme.text2)
                HStack {
                    Chip(text: "B 站视频", selected: source == 0) { source = 0 }
                    Chip(text: "夸克网盘", selected: source == 1) { source = 1 }
                }
                if source == 0 {
                    TextField("粘贴 BV 号 / B站链接 / 分享文案", text: $url)
                        .foregroundColor(Theme.text1).disableAutocorrection(true)
                        .padding(12).background(Theme.surface2).cornerRadius(12)
                    Text("留空则建房后等待选片，或粘贴邀请链接加入").font(.system(size: 11)).foregroundColor(Theme.text3)
                } else {
                    Text("下一步打开「我的网盘」填夸克 Cookie 选片，会员满速取直链并下发给房间成员")
                        .font(.system(size: 12)).foregroundColor(Theme.text3)
                }
                Spacer()
                PrimaryButton(title: "创建房间") {
                    onCreate(room.trimmingCharacters(in: .whitespaces).uppercased(), url, source == 1)
                }
            }
            .padding(20).background(Theme.bg)
            .navigationTitle("开房间").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("关闭") { dismiss() } } }
        }
    }
}
