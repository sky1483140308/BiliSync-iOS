# BiliSync iPad 适配设计规格（定稿 v1.0）

> 适用版本：基于现有 iPhone 版（SwiftUI + MobileVLCKit，部署目标 iOS 15.0）
> 定稿日期：2026-12-28
> 状态：设计定稿，待实施

---

## 1. 目标与原则

| 项 | 定稿 |
|---|---|
| 目标形态 | 大屏体验版：横屏影院式播放 + 社交常驻栏 + 内容货架首页 |
| 系统要求 | **iOS 15.0 硬要求**（不可使用任何 iOS 16+ API） |
| 设计风格 | Apple TV 式材质：纯黑背景 `#000`、白色主操作、深色实底卡片、无磨砂玻璃（放弃方案，含白色背景模式一并放弃） |
| 布局原则 | 宽度断点驱动；< 768pt 完全沿用现有 iPhone 版式（零改动）；≥ 768pt 启用 iPad 版式 |
| 复用原则 | 播放引擎（PlayerEngine）、同步层（SyncController/SyncplayClient）、存储（LocalStore）**一律不动**；只改视图层 |

---

## 2. 版式断点规则

```swift
enum LayoutMetrics {
    case compact    // < 768pt：现有 iPhone 版式，走现有代码路径
    case regular    // ≥ 768pt：iPad 版式
    // 附加维度：isLandscape、isSplitViewNarrow（分屏滑走时的窄窗口）
}
```

| 场景 | 版式 |
|---|---|
| iPhone（任意方向） | 现有版式，完全不变 |
| iPad 竖屏全屏 | 首页：单栏化（货架全宽）；播放页：沿用现有竖屏版式（16:9 视频 + 底部停靠聊天） |
| iPad 横屏全屏 | 首页：Hero + 货架（见 §3）；播放页：视频区 + 右侧常驻社交栏（见 §4） |
| iPad 分屏 / Slide Over 窄窗口（< 768pt） | 自动退回 compact 版式 |
| iPad 分屏宽窗口（≥ 768pt） | 同全屏版式 |

实现方式：顶层 `GeometryReader` 读取宽度 → 注入 `LayoutMetrics`，不使用 `UIDevice.current.userInterfaceIdiom` 逐处判断。

---

## 3. 首页设计规格（iPad 横屏）

### 3.1 结构（自上而下）

1. **顶部导航**（替代现有 bottomNav 双 Tab）
   - 左：`放映`（选中）/ `片源库` / `我的`，纯文字 Tab，选中白色加粗
   - 右：搜索图标（P2）、头像 + 在线绿点（点击进「我的」）
2. **大标题区**
   - 主标题：`一起看电影`（30pt, bold, -0.5 字距）
   - 副标题：`选一部片，把房间码发给朋友`（13pt, text2）
3. **Hero 区（双卡）**
   - 左卡「开一场放映」（占 55%）：深色卡 `#141418` + 1px `#26262E` 描边，16px 圆角；标题 24pt 白；说明文案「粘贴 B站链接或从夸克选片 → 自动建房」；底部**白色主按钮**「＋ 开一场放映」（点击 → 现有 CreateRoomSheet）
   - 左卡下方：全宽粘贴输入框 `🔗 粘贴房间码 / 邀请链接 / B站链接 ＋ 加入`（对应现有 `applyInviteText` 三合一识别逻辑，行为不变）
   - 右卡：**暖橘猫咪喝咖啡插画**（见 §7 资源规范），纯图 + 16px 圆角，无描边；兼作品牌吉祥位与空状态视觉
4. **货架一：历史房间**（横滑或网格 4 列）
   - 卡片：16:9 封面位（无封面时显示房间名首字/首字色块）+ 房名 + 元信息行「房码 · 上次观看 · x 人」
   - 数据源：`LocalStore.shared.rooms()` + `joinedRooms()` 合并（现有「我的房间」与「历史加入房间」合并为一个货架）
   - 末尾固定「＋ 新建」虚线卡
   - **不强调房间**：房码只出现在元信息行，不出现大号房码/徽章
5. **货架二：继续观看 · 历史片源**
   - 2:3 海报卡，底部进度条（白色，压海报底边，无圆角）
   - 数据源：`LocalStore.shared.history()`；`cover` 字段有值则加载封面，无值用标题色渐变占位
   - 点击行为 = 现有点历史行 → `parseAndPlay()`，不变
   - 末尾「＋ 粘贴 B站链接解析」卡（内容即入口）

### 3.2 明确删除项

- ~~房间动态流~~（不实现）
- ~~Hero 房间卡 / 房码徽章 / 进入房间大按钮~~（房间降级为货架元信息）
- ~~首页 6 行设置入口~~（迁入「我的」Tab）
- ~~底部双 Tab 导航~~（改为顶部文字导航）

---

## 4. 播放页设计规格（iPad 横屏）

### 4.1 结构

```
┌────────────────────────────────┬──────────────┐
│ 顶栏胶囊（浮于画面上）          │              │
│ ‹返回 · 标题·同步 | 👀 ·画质 ·P▾│  房间 824176 │
│                                │  已连接徽章   │
│        VLC 画面区              │  成员头像排   │
│        + 弹幕 + 字幕            │──────────────│
│                                │  聊天（滚动） │
│                                │              │
│ ┌─ 控制条浮岛（实底）────────┐ │  输入框 发送  │
│ │ 进度条 / ⏮-10⏸+10⏭ / 功能 │ │  ⌨ 快捷键提示│
│ └────────────────────────────┘ └──────────────┘
```

- **视频区**：占 72%，VLC drawable + 弹幕（`DanmakuCanvas`，弹幕层在一切浮层之上）+ 字幕
- **控制条浮岛**：`rgba(12,12,17,.92)` 实底 + 16px 圆角 + 1px `rgba(255,255,255,.12)` 描边，距边 12px；白色进度滑块；控件顺序保持现有底栏顺序：上一P · -10 · 播放暂停 · +10 · 下一P · 倍速 · 评论 · 换源(房主) · 同步 · 弹幕 · 全屏
- **顶栏胶囊**：返回 / 标题（含状态语义文案，沿用现有 `waitingForSource` / 夸克 / 同步中文案）/ 同步状态徽章（绿色 `#30D158`）/ 观众人数 / 画质 / 分P / 锁屏 / 齿轮——全部现有功能，仅改为胶囊样式浮于画面
- **右侧社交栏**：占 28%，深色 `#141418` 实底
  - 头部：房名/房码 + 已连接徽章
  - 成员头像排（26px 圆形，房主带角标）
  - 聊天列表：**复用 `RoomChatDock` 组件**（它已有 `compact`/`onClose` 参数）；自己的消息 = 白色气泡（右对齐），他人 = `#1D1D22` 气泡 + 方向性圆角
  - 输入框 + 发送
  - 快捷键提示行（外接键盘时显示）
- **折叠开关**：社交栏可折叠为纯视频（折叠后顶部观众胶囊可再次展开）——对应现有横屏 `showChatOverlay` 逻辑的常驻化改造
- **锁屏功能保留**：锁定后隐藏全部浮层，点屏幕短暂显示解锁按钮（现有逻辑不变）

### 4.2 iPad 竖屏播放页

沿用现有竖屏版式（上 16:9 视频 + 下 RoomChatDock 停靠），仅按 §6 调整字号/密度。

### 4.3 方向处理（重要差异）

- iPad 上**不做方向锁定**：移除 `requestOrientation` 调用在 iPad 分支的效力，改为「版式跟随窗口宽高比」——现有 `geo.size.width > geo.size.height` 判断天然支持
- 横竖屏切换 = 版式切换，播放不中断（PlayerEngine.detach 不可在旋转时调用）
- Info.plist 需为 iPad 声明四向支持（多任务硬要求，见 §8）

---

## 5. 次级页面容器规范

| 页面（现有代码） | iPad 容器 | 尺寸 | 备注 |
|---|---|---|---|
| CreateRoomSheet | Form Sheet | 540pt 宽居中 | 内容按 540 重排，顶部「取消/创建」导航栏 |
| LoginSheet（B站扫码） | Form Sheet | 540pt | 二维码居中放大 |
| ServerSheet · NicknameSheet · InviteLinkSheet | Form Sheet | 540pt | 系统默认即可，内容不拉满 |
| MoreSettingsSheet（含原首页 6 设置行） | Form Sheet | 540pt | 从「我的」Tab 进入 |
| QuarkBrowserSheet（网盘选片） | Page Sheet | 满高 · 屏宽-100pt | 大窗浏览 |
| ChatSheet（独立聊天入口） | Page Sheet | 满高 · 屏宽-100pt | |
| QualityPanel · 弹幕设置 · 字幕选择 · 分P选集 · 倍速 | **Popover 锚定** | ≤320pt 宽 | 替代现有自绘「右侧悬浮框/底部上滑」；`.popover` iOS 13+ 可用，iPhone 侧自动退化为 sheet，一套代码双端 |
| 解散房间 / 房主退出确认 | Alert | 系统样式 | 已是 `.alert`，合规不动 |

**iOS 15 约束**：禁用 SwiftUI `presentationDetents`（iOS 16+）；如需半高 sheet，经 `UIViewControllerRepresentable` 桥接 `UISheetPresentationController`（iOS 15+）。

---

## 6. 色板与排版规范

### 6.1 色板（替换现有 Theme，保持深色固定）

| Token | 色值 | 用途 |
|---|---|---|
| `bg` | `#000000` | 页面背景 |
| `surface` | `#141418` | 卡片 / 侧栏 |
| `surface2` | `#1D1D22` | 次级卡片 / 输入框 / 他人气泡 |
| `surface3` | `#26262E` | 描边 / 分隔 |
| `text1` | `#FFFFFF` | 主文字 / 主操作 |
| `text2` | `#9E9EAC` | 副文字 |
| `text3` | `#5E5E6C` | 元信息 / 占位 |
| `success` | `#30D158` | 在线 / 放映中 / 同步正常 |
| `warning` | `#FFB454` | 缓冲 / 房主离线提示 |
| `danger` | 系统红 | 解散 / 退出 |
| `white` | `#FFFFFF` | **主按钮 / 进度滑块 / 自己的气泡**（主操作唯一化，替代原品牌蓝） |

品牌蓝 `#5C73FA` 全局退场；`Theme.sym()` 字符图标 → iPad 版式下换真 SF Symbols（iDroid 兼容逻辑保留在 compact 分支）。

### 6.2 排版

| 元素 | iPhone 现状 | iPad regular |
|---|---|---|
| 大标题 | 26pt | 30pt bold |
| 页面/货架标题 | 16pt | 17pt semibold |
| 卡片标题 | 14pt | 13–14pt semibold |
| 正文 | 13pt | 13pt |
| 元信息 | 11pt | 10.5pt（text3） |
| 按钮最小高度 | 46pt | 52pt（主按钮）；胶囊 28pt |
| 卡片圆角 | 12–22pt | 12–16pt 统一 |

---

## 7. 吉祥物插画资源规范

| 项 | 规格 |
|---|---|
| 母版 | `猫咪喝咖啡-暖橘风.png`（1536×1024，暖橘底 #F6A83C 系，粗描边 Q版三花猫抱咖啡杯） |
| 用途 | ① 首页 Hero 右卡 ② 空状态（无房间/无历史）③ 房间等待片源页（P1 可选） |
| 切图 | Hero 卡：@1x 480×300 / @2x 960×600 / @3x 1440×900（16:10 裁切，`scaleAspectFill`）；空状态小图：@1x 200 / @2x 400 / @3x 600 |
| 命名 | `Assets.xcassets` → `MascotCoffee.hero` / `MascotCoffee.empty` |
| 注意 | 卡片直接以橘色图为底，圆角 16px，不加描边 |

---

## 8. iOS 15 兼容清单

### 8.1 禁用（iOS 16+，本项目不可用）

- `NavigationStack` / `NavigationPath`（继续用 `NavigationView`）
- `Grid` / `Layout` 协议 / `AnyLayout`
- SwiftUI `presentationDetents` / `presentationContentInteraction`
- `scrollDismissesKeyboard`（现有代码已做 `#available` 分支，保持）
- `fontDesign(.rounded)` 之外的 iOS16 字体 API（现有 `.rounded` 是 iOS 13 API，可用）
- `UIWindowSceneDragBehavior` 等多任务新 API

### 8.2 可用（iOS 15 就有）

- `.ultraThinMaterial` 等材质（本项目已放弃，仅备忘）
- `UISheetPresentationController`（UIKit 桥接，如需半高）
- `.popover`、`.alert`、`FocusState`、`Task`/`async-await`
- SF Symbols 3（iOS 15 自带）

### 8.3 Info.plist / 工程配置

1. `UISupportedInterfaceOrientations~ipad` 声明四向（Portrait / UpsideDown / LandscapeLeft / LandscapeRight）——iPad 多任务硬要求
2. `UIRequiresFullScreen` **必须为 NO**（否则不支持分屏）
3. `TARGETED_DEVICE_FAMILY` 已是 `1,2`，不动
4. 检查 `launchScreen` 在 iPad 各方向的表现

### 8.4 输入

- 键盘快捷键：`UIKeyCommand`（iOS 15 可用）——空格=播放暂停、←/→=±10s、`[`/` `]=上一P/下一P、M=静音；复用现有 `±10`/换P 逻辑
- 触控板指针：SwiftUI `.onHover` 处理控件浮层显隐 + 按钮 hover 态（P2）

---

## 9. 文件级改动清单

### 新增

| 文件 | 内容 |
|---|---|
| `Views/iPad/LayoutMetrics.swift` | 断点枚举 + `GeometryReader` 注入器 |
| `Views/iPad/HomePadView.swift` | iPad 首页（Hero + 货架 + 顶部导航），内部复用 `CreateRoomSheet` / `applyInviteText` / `parseAndPlay` |
| `Views/iPad/PlayerPadView.swift` | iPad 播放页横屏版式（容器层）；VLC 区/弹幕/字幕/控制逻辑全部转发给现有 `PlayerView` 内部组件拆出的子视图 |
| `Views/iPad/ShelfCard.swift` | 房间卡 / 海报卡 / 新建卡通用组件 |
| `Views/iPad/KeyboardShortcuts.swift` | `UIKeyCommand` 注册 |

### 修改

| 文件 | 改动 |
|---|---|
| `BiliSyncApp.swift` | 顶层加宽度监听，`compact ? HomeView : HomePadView`；播放器覆盖层同理分流 |
| `Views/Theme.swift` | 色板替换为 §6.1；新增 `symPad()` SF Symbols 映射 |
| `Views/PlayerView.swift` | 拆出可复用子视图（视频层、控制条、顶栏胶囊、RoomChatDock 容器）供 Pad 版引用；`requestOrientation` 加 iPad 分支（不做方向锁定）；`.sheet` 播放页轻面板在 regular 下改 `.popover` |
| `Views/HomeView.swift` | 6 个设置入口行迁至 MoreSettingsSheet；其余不动（compact 路径保留） |
| `Info.plist` / `project.yml` | §8.3 方向与多任务声明 |
| `Assets.xcassets` | 新增 MascotCoffee 三档切图 |

### 不动

`PlayerEngine` · `SyncController` · `SyncplayClient` · `LocalStore` · `BiliParser` · `QuarkParser` · `LocalMediaProxy` · `SubtitleService` · `DanmakuView`（仅参数化字体/车道密度）

---

## 10. 实施阶段

| 阶段 | 内容 | 验收 |
|---|---|---|
| **P0 基线** | Info.plist 四向 + LayoutMetrics + iPad 上可旋转不崩、播放不中断 | 分屏拖动全程播放正常 |
| **P1 播放页** | PlayerPadView 横屏三区 + RoomChatDock 常驻 + 控制条浮岛 + 折叠开关 + popover 面板 | 横屏边看边聊；弹幕/字幕/选集/画质全功能可用 |
| **P2 首页** | HomePadView（Hero + 猫咪卡 + 两货架）+ 顶部导航 + 设置迁移 + 吉祥物资源 | 粘贴三合一/建房/进房/历史重播全链路 |
| **P3 打磨** | 键盘快捷键、hover 态、空状态猫咪、动效过渡 | 外接键盘全快捷键可用 |

---

## 11. 风险与备忘

1. **VLC drawable 层级**：弹幕画布必须位于控制浮岛之上；旋转时确认 VLC 层不重建（`VlcDrawableHolder` 已有保活机制）
2. **键盘遮挡**：iPad 分屏下键盘高度变化，`RoomChatDock` 的手动键盘避让逻辑需在 Pad 容器中复核
3. **分屏窗口记忆**：用户可能长期窄窗使用，compact/regular 切换时保留播放状态（不重连房间）
4. **`Theme.sym` 双轨**：compact 分支保留字符画图标（iDroid 兼容），regular 用 SF Symbols，避免回归模拟器测试环境
5. **历史合并去重**：`rooms()` 与 `joinedRooms()` 合并货架时按房码去重，销毁标记（`isRoomDestroyed`）房间不展示
6. **开源参考协议**：Swiftfin/vlc-ios 仅参考交互，不拷代码（GPL/LGPL 风险）；dusk-player 为 MIT 可参考实现
