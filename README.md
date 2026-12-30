# BiliSync (iOS / iPadOS)

BiliSync 的 iOS / iPadOS 客户端，与安卓端（[BiliSync-Android](https://github.com/sky1483140308/BiliSync-Android)）通过同一套同步协议跨端互通。基于 SwiftUI + Swift 5.9，部署目标 iOS 15.0，支持 iPhone 与 iPad。

## 核心功能

- **同步放映（房主基准制）**：房主为播放进度/播放暂停权威；新成员进房对齐后自动起播，房主未启播时发送 `\u0001SYNCREQPLAY|` 请求房主统一启播；支持切 P / 合集跟随、粘贴换源、进度镜像死区、房主解散 `\u0001SYNCDESTROY|`。
- **B 站解析**：`view` + `playurl`（单文件 / DASH 分轨）、登录态 1080P、字幕轨、分 P 选集与 **合集（`ugc_season`）选集**。
- **夸克网盘**：Cookie 登录、多档位取链、切 P / 换档（带代际令牌丢弃迟到回包）。
- **播放内核**：`PlayerEngine`（AVPlayer），支持软解偏好、画中画、后台播放。
- **弹幕与字幕**：`DanmakuView`、内嵌/外挂字幕，MD3 风格的 Bottom Sheet 设置面板。
- **iPad 适配**：播放页 B 站式分栏（左上 16:9 视频 + 右侧通高历史列 + 下方聊天/底栏胶囊）、全屏沉浸态悬浮聊天框、首页 `HomePadView` 版式统一与双猫抠底贴图。

## 构建

需要 macOS + Xcode + XcodeGen + CocoaPods。

```bash
xcodegen generate --spec project.yml
pod install
xcodebuild -workspace BiliSync.xcworkspace -scheme BiliSync \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO clean build
# 打包 unsigned IPA：将 build/Build/Products/Release-iphoneos/BiliSync.app 放入 Payload/ 后 zip
```

也可通过 **Codemagic**（workflow `bilisync-ios`）或本仓库 **GitHub Actions**（`.github/workflows/build-ipa.yml`，手动 dispatch）生成 unsigned IPA。

## 目录结构

```
BiliSync/
  SyncController.swift    同步主逻辑 / 状态机 / 直链收发
  SyncplayClient.swift    同步协议客户端（Chat 信令）
  BiliParser.swift        B 站 view/playurl/合集解析
  QuarkParser.swift       夸克网盘取链
  PlayerEngine.swift      AVPlayer 播放内核
  Models.swift            BiliResult / BiliPage / SeasonEpisode / DirectLink
  Net.swift               网络层
  Views/
    PlayerView.swift      播放页（含选集面板 / 分栏 / 全屏沉浸态）
    HomeView.swift        iPhone 首页
    iPad/HomePadView.swift iPad 首页
    Theme.swift / ChatSheet.swift / ...
```

## 跨端同步说明

与安卓共用 Chat 通道私有信令（`\u0001SYNCREQPLAY|`、`\u0001SYNCDESTROY|`）及直链 JSON（含分 P 与合集字段，可空兼容旧版）。改动协议时请同步两端。

## 相关

- 安卓端：https://github.com/sky1483140308/BiliSync-Android
