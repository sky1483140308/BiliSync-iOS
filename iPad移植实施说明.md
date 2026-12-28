# BiliSync iPad 移植实施说明（2026-12-28）

基于交付包 `BiliSync_源码打包_20261228.zip` 中的 iOS 端（v0.48）实施，依据《BiliSync-iPad适配设计规格-v1.0.md》（见本目录 DESIGN-SPEC.md）与《BiliSync跨端移植参考方案意见书》的复用结论。

## 一、交付内容

```
BiliSynciOS/                  ← 完整可构建工程（XcodeGen + CocoaPods，与原工程同构）
├── BiliSync/
│   ├── BiliSyncApp.swift     ← 修改：入口按窗口宽度分流 HomeView / HomePadView；iPad 四向支持
│   ├── Info.plist            ← 修改：新增 UIRequiresFullScreen=false（iPad 多任务硬要求）
│   ├── Assets.xcassets/
│   │   └── MascotCoffee.imageset/   ← 新增：暖橘 Q版猫咪喝咖啡插画（1536×1024）
│   └── Views/
│       ├── Theme.swift       ← 修改：色板定稿（纯黑 #000 + 三级表面 + 白主操作 + 状态色）
│       ├── PlayerView.swift  ← 修改：新增 padLandscapeLayout（横屏三区）；方向锁 iPad 豁免
│       ├── HomeView.swift    ← 微调：Hero 渐变去品牌蓝（compact 版式逻辑零改动）
│       ├── ChatSheet.swift   ← 微调：房主徽章 / 自己气泡适配白色主操作
│       ├── DanmakuView.swift ← 微调：完成按钮 / 选中 chip 对比度适配
│       └── iPad/             ← 新增 iPad 视图层
│           ├── LayoutMetrics.swift        ← 断点（768pt）+ adaptiveHome 选择器
│           ├── HomePadView.swift          ← iPad 首页（顶部导航 + Hero + 两货架 + 片源库 + 我的）
│           └── PadKeyboardShortcuts.swift ← 外接键盘快捷键（空格/←→/[]）
├── DESIGN-SPEC.md            ← 设计规格定稿副本
├── project.yml               ← 未改（sources 目录通配，新文件自动纳入）
├── Podfile / codemagic.yaml  ← 未改（MobileVLCKit >=3.6.0，iOS 15.0）
└── ...
```

## 二、功能对照（定稿 → 实现）

| 定稿条目 | 实现位置 | 状态 |
|---|---|---|
| §2 断点 768pt，compact 沿用现有代码路径 | LayoutMetrics + BiliSyncApp 分流 | ✅ |
| §3 首页：顶部导航（放映/片源库/我的） | HomePadView.topNav | ✅ |
| §3 Hero：开一场放映 + 粘贴码 + 猫咪卡 | HomePadView.heroRow | ✅ |
| §3 历史房间货架（rooms+joined 合并去重、销毁过滤） | HomePadView.roomShelf | ✅ |
| §3 继续观看海报墙（history 封面） | HomePadView.historyShelf | ✅ |
| §3 删除房间动态流 / 房码强调 | 未实现即删除项 | ✅ |
| §4 播放页横屏三区（视频72% + 社交栏28%） | PlayerView.padLandscapeLayout | ✅ |
| §4 社交栏复用 RoomChatDock + 折叠开关 | padLandscapeLayout + padChatCollapsed | ✅ |
| §4 iPad 不做方向锁定，版式跟随窗口 | onAppear/onChange 豁免 requestOrientation | ✅ |
| §4 状态栏：iPad 横屏隐藏防重叠 | statusBar 移入 GeometryReader 分支 | ✅ |
| §4 全屏按钮 iPad = 沉浸切换（折叠社交栏） | bottomBar 全屏按钮分支 | ✅ |
| §5 次级页面容器 | 系统 sheet 自动 Form Sheet（iPad 默认行为）；轻量面板保持现有浮层 | ⚠️ 部分（见偏差 3） |
| §6 色板（#000/#141418/#1D1D22/#26262E/白主操作） | Theme.swift | ✅ |
| §8.3 Info.plist 四向 + UIRequiresFullScreen=NO | Info.plist | ✅ |
| §8.4 键盘快捷键（空格/←→/[]） | PadKeyboardShortcuts（输入聚焦自动失效） | ✅ |
| §7 吉祥物资源 MascotCoffee | Assets.xcassets | ✅ |

## 三、与定稿的偏差（3 处，均已说明理由）

1. **PlayerPadView.swift 未单独建文件**：播放器 iPad 版式直接在 PlayerView 内新增 `padLandscapeLayout` 分支。理由：播放页 1500 行的状态与手势逻辑（seekHoldUntil、锁屏、弹幕、字幕）全部是 struct 私有状态，拆分复用需大规模重构风险高；分支式改动零逻辑复制，且 iPad 竖屏直接沿用现有 portraitLayout，行为天然一致。
2. **海报进度条暂缺**：`LocalStore.HistoryEntry` 无逐条观看进度字段（仅房间级 roomPos），货架海报暂不显示进度条；后续在 addHistory 时落 posSec 即可补上（数据层一行改动）。
3. **Popover 化轻量面板未改**：画质/弹幕/字幕/选集面板仍走现有浮层实现。理由：这些浮层在 iPad 大屏表现正常且逻辑稳定；按 §5 计划可在 P3 打磨期切换 `.popover`（每处 1-2 行）。Form Sheet 由系统自动生效，无需改动。

## 四、构建步骤

```bash
cd BiliSynciOS
xcodegen generate          # 生成 BiliSync.xcodeproj（新文件已通配纳入）
pod install                # MobileVLCKit >= 3.6.0
open BiliSync.xcworkspace  # Xcode 选 iOS 15+ 真机/模拟器
```
CI：codemagic.yaml 未改动，iPad 构建与现有 iOS 流程一致（意见书 §4.4：iPad 走 Codemagic）。

## 五、回归清单（对应意见书第三类历史错误）

- [ ] iPad 分屏拖动全程播放不中断、不重连房间（P0 验收）
- [ ] iPad 横屏进播放页：视频区 + 社交栏，弹幕/字幕/选集/画质/换源全可用
- [ ] 社交栏折叠 ↔ 展开；折叠后全屏按钮再展开
- [ ] 房主换源（夸克/B站）、成员收直链、进度同步、房主解散 —— 与 iPhone/Android 互通
- [ ] 聊天输入时空格不触发暂停（快捷键失效保护）
- [ ] 深色色板回归：首页/片源库/我的/聊天/弹幕设置无白底白字
- [ ] bilisync:// 邀请链接在 iPad 冷启动直达进房
- [ ] 猫咪插画在 Hero 卡正确显示（MascotCoffee）

## 六、不改动声明（意见书 §4.1 复用边界）

SyncplayClient / SyncController / BiliParser / QuarkParser / SubtitleService / LocalStore / LocalMediaProxy / PlayerEngine / MediaCenter / BiliDanmaku / Net 全部零改动；协议私有前缀（\u0001SYNCLINK| 等）与房主制语义严格保持，保证三端互通。
