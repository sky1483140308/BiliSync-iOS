import SwiftUI
import UIKit
import AVFoundation
import CoreText

@main
struct BiliSyncApp: App {
    @ObservedObject var state = AppState.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate

    init() {
        // P1：配置音频会话 + 系统媒体中心，让锁屏/控制中心/系统空间识别「正在播放视频」
        MediaCenter.shared.setup()
        DanmakuManifest.loadInitial()
        Self.registerBundledCJKFont()
    }

    /// 把 App 自带的单 face 中文字体注册进 CoreText，供 VLC freetype 使用。
    /// 根因：iOS 18.4+ / iDroid 的 PingFangUI.ttc 是含大量 named instance 的可变字体集合，
    /// CoreText descriptor 数组下标（如 180）与 FreeType TTC face index（实际仅 32 个）不一致，
    /// VLC 3.0 darwin.c 直接用 descriptor 下标当 face index → FT_New_Face 失败 → 中文字幕画成 □□□。
    /// 参考 VLC 官方修复 commit 6187fe1d (vlc-ios#1867) 与 Apple 开发者论坛 FB15161959 的建议：
    /// 自带一份单 face 中文字体绕过系统 PingFang。见 https://code.videolan.org/videolan/vlc/-/merge_requests/5284
    private static func registerBundledCJKFont() {
        guard let url = Bundle.main.url(forResource: "HYQiHei-55S", withExtension: "ttf") else {
            SyncplayClient.sdiag("CJK font not found in bundle")
            return
        }
        var err: Unmanaged<CFError>? = nil
        let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &err)
        SyncplayClient.sdiag("CJK font register ok=\(ok) err=\(err?.takeRetainedValue().localizedDescription ?? "nil") url=\(url.lastPathComponent)")

        // 诊断：模拟 VLC darwin.c 的字体选择，确认 iDroid CoreText 对中文的 fallback 目标
        let desc = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL)
        SyncplayClient.sdiag("CJK desc count=\(desc.map { CFArrayGetCount($0) } ?? -1)")
        for name in ["HYQiHei-55S", "汉仪旗黑-55S"] {
            let f = CTFontCreateWithName(name as CFString, 0, nil)
            let fam = CTFontCopyFamilyName(f) as String? ?? "?"
            let ps = CTFontCopyPostScriptName(f) as String? ?? "?"
            SyncplayClient.sdiag("CTFontCreateWithName(\(name)) fam=\(fam) ps=\(ps)")
        }
        // 中文字符 fallback：CTFontCreateForString 是 VLC CoreText_GetFallbacks 的核心
        let base = CTFontCreateWithName("HYQiHei-55S" as CFString, 0, nil)
        let s = "中" as CFString
        let fb = CTFontCreateForString(base, s, CFRangeMake(0, 1))
        let fbFam = CTFontCopyFamilyName(fb) as String? ?? "?"
        let fbPs = CTFontCopyPostScriptName(fb) as String? ?? "?"
        let fbDesc = CTFontDescriptorCreateWithNameAndSize(fbPs as CFString, 0)
        let fbURL = CTFontDescriptorCopyAttribute(fbDesc, kCTFontURLAttribute)
        let fbPath = (fbURL as? URL)?.path ?? "nil"
        SyncplayClient.sdiag("CTFontCreateForString(中) fam=\(fbFam) ps=\(fbPs) path=\(fbPath)")
        // PingFangUI.ttc 的 descriptor 数：验证 VLC darwin.c 的下标错位
        let pfPath = "/System/Library/PrivateFrameworks/FontServices.framework/CorePrivate/PingFangUI.ttc"
        if FileManager.default.fileExists(atPath: pfPath) {
            let pfDesc = CTFontManagerCreateFontDescriptorsFromURL(URL(fileURLWithPath: pfPath) as CFURL)
            SyncplayClient.sdiag("PingFangUI.ttc desc count=\(pfDesc.map { CFArrayGetCount($0) } ?? -1)")
        }
    }

    var body: some Scene {
        WindowGroup {
            GeometryReader { geo in
                ZStack {
                    // iPad regular（≥768pt）走 HomePadView（定稿 §3）；iPhone / 分屏窄窗口走现有 HomeView
                    if LayoutMetrics.isRegular(geo.size.width) {
                        HomePadView()
                    } else {
                        HomeView()
                    }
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
                                .font(Theme.Typo.caption()).foregroundColor(.white)
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .background(Theme.surface2.opacity(0.95)).cornerRadius(12)
                                .padding(.bottom, 100)
                        }
                        .allowsHitTesting(false)
                    }
                }
                }
            // 切主题不能再靠 .id(themeRevision) 重建整棵树：
            // 那会把 PlayerView 的 @State(seekValue/dragging) 全部归零、重新注册播放器回调，
            // 播放中切深浅色就表现为进度条掉回开头/不同步。Theme 的颜色是静态量，
            // setTheme 已先改值再发布 themeRevision，本视图随之重算 → 只需让颜色变化走动画。
            .animation(.easeInOut(duration: 0.25), value: state.themeRevision)
            .preferredColorScheme(state.themeMode == 2 ? .light : (state.themeMode == 1 ? .dark : nil))
            .animation(.easeInOut(duration: 0.2), value: state.showingPlayer)
            // 进房/打开播放器时收起首页输入框
            .onChange(of: state.showingPlayer) { showing in
                if showing { Self.dismissKeyboard() }
            }
            .onOpenURL { url in
                handleDeepLink(url)
            }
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
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Theme.applyTheme(mode: LocalStore.shared.themeMode,
                         systemDark: UITraitCollection.current.userInterfaceStyle == .dark)
        return true
    }
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        // iPad 多任务硬要求：任意窗口尺寸四向支持（定稿 §8.3）；
        // iPhone 保持原行为：首页竖屏、播放页全向
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .allButUpsideDown
        }
        return AppState.shared.showingPlayer ? .allButUpsideDown : .portrait
    }
}
