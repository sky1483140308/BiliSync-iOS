import SwiftUI
import UIKit
import AVFoundation

@main
struct BiliSyncApp: App {
    @ObservedObject var state = AppState.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        // P1：配置音频会话，保证锁屏/切后台不被系统暂停
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                HomeView()
                if state.showingPlayer {
                    PlayerView()
                        .edgesIgnoringSafeArea(.all)
                        .transition(.move(edge: .bottom))
                }
                // Toast
                if state.toastVisible && !state.toastText.isEmpty {
                    VStack {
                        Spacer()
                        Text(state.toastText)
                            .font(.system(size: 13)).foregroundColor(.white)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(Theme.surface2.opacity(0.95)).cornerRadius(12)
                            .padding(.bottom, 100)
                    }
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: state.showingPlayer)
            // 进房/打开播放器时收起首页输入框残留的键盘（ZStack 覆盖不会自动 resignFirstResponder）
            .onChange(of: state.showingPlayer) { showing in
                if showing { Self.dismissKeyboard() }
            }
            .onOpenURL { url in
                handleDeepLink(url)
            }
            .preferredColorScheme(.dark)
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme == "bilisync", url.host == "join",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        var q: [String: String] = [:]
        for i in items { q[i.name] = i.value }
        NotificationCenter.default.post(name: .bilisyncOpenJoin, object: q)
    }

    static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        DispatchQueue.main.async {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .forEach { $0.endEditing(true) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppState.shared.showingPlayer ? .allButUpsideDown : .portrait
    }
}
