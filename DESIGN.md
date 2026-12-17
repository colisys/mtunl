# MTunl 界面设计规范

本文记录 MTunl 菜单栏快速连接面板与控制中心的视觉语言、布局参数、组件规格、页面结构和交互设计。实现以 `Sources/MTunl/DesignSystem.swift` 及各界面文件为准；后续新增界面应复用这里的组件和参数，避免重新堆砌零散控件。

## 1. 设计原则

- **紧凑但不拥挤**：快速连接面板强调信息密度，控制中心强调阅读与操作效率。
- **层级清晰**：页面标题、分组卡片、字段标签、辅助说明、状态信息各司其职，不使用重复标题或多层嵌套卡片。
- **原生 macOS 质感**：系统语义色、SF Symbols、系统材质、圆角卡片、原生控件，自动适配浅色/深色模式与系统强调色。
- **空间随窗口伸缩**：控制中心内容根据宽高自适应，表单与规则编辑器按可用宽度展开，只有内容超出时才滚动。
- **操作位置稳定**：编辑、通知等表单的确认/取消按钮固定在底部操作栏；危险操作使用 destructive 语义。
- **状态反馈一致**：运行状态、守护进程状态、错误、警告、下载进度、保存进度使用统一组件表达。

## 2. 窗口与布局尺寸

| 项目 | 参数 |
| --- | --- |
| 控制中心窗口标题 | `MTunl · 控制中心` |
| 控制中心默认内容尺寸 | `920 × 660 pt` |
| 控制中心最小内容尺寸 | `780 × 540 pt` |
| 窗口行为 | `isReleasedWhenClosed = false`、`isRestorable = false`、关闭后居中重新创建；关闭最后窗口不退出应用 |
| 侧边栏宽度 | `182 pt`，背景 `.thinMaterial` |
| 侧边栏内边距 | 外框 `12 pt`，顶部额外 `9 pt` |
| 快速连接面板宽度 | `376 pt` |
| 快速连接头部高度 | `42 pt`，水平内边距 `14 pt` |
| 快速连接隧道行高度 | `48 pt`，水平内边距 `8 pt` |
| 快速连接列表可见行数 | 最多 `6` 行（`6 × 48 = 288 pt`），超过后滚动；不超过 6 行禁用滚动 |
| 快速连接底部操作栏高度 | `36 pt`，水平内边距 `14 pt` |
| 隧道编辑弹窗尺寸 | `630 × 620 pt` |
| 隧道管理内容内边距 | `22 pt` |
| 通用页面内容内边距 | `22 pt` |
| 通知设置内容内边距 | `22 pt` |
| 流量接管内容内边距 | 水平 `22 pt`，底部 `20 pt`，顶部 `3 pt` |
| 页面头部内边距 | 水平 `24 pt`，垂直 `18 pt` |
| 命令预览滚动区高度 | `88 pt` |
| Mihomo 规则编辑器高度 | `106 pt` |
| 对话框/页面间距基准 | `14 pt`（卡片堆叠），`11 pt`（卡片内部），`22 pt`（页面内容） |

## 3. 字体体系

全部使用 macOS 系统字体：拉丁与数字使用 SF Pro，中文回退到苹方，等宽区域使用 SF Mono；通过 SwiftUI 语义字体自动响应系统字号设置。颜色只使用语义层级，不硬编码正文颜色。

| 用途 | SwiftUI 字体 | 说明 |
| --- | --- | --- |
| 应用品牌名、页面主标题 | `.title2.bold()` | 侧边栏 `MTunl`、控制中心页面标题、弹窗标题 |
| 空状态标题 | `.title3.weight(.semibold)` | 隧道为空时的引导标题 |
| 卡片标题、隧道名称（列表） | `.headline` | `SettingsCard` 标题、控制中心隧道行名称；带 `.accessibilityAddTraits(.isHeader)` |
| 普通强调标题 | `.body.weight(.medium)` | 快速面板隧道名、非 prominent `Heading` |
| 正文/输入内容 | 系统默认 `.body` | 原生 TextField、Toggle、Picker 默认文字 |
| 辅助正文 | `.callout` | 字段标签、说明、错误提示、P2P 成员 IP |
| 说明文字 | `.caption` | 次级说明、字段 hint、计数、状态徽标文字、helper |
| 次要小标题 | `.caption.weight(.semibold)` | 侧边栏分组标题、P2P 房间成员标题 |
| 状态徽标文字 | `.caption.weight(.medium)` | `StatusBadge` |
| 数字与端点摘要 | `.caption.monospacedDigit()` / `.callout.monospacedDigit()` | 端口、IP、隧道摘要，避免数值跳动 |
| 规则编辑器/命令预览 | `.system(.callout, design: .monospaced)` | Mihomo 规则、命令预览 |
| 等宽辅助 | 等宽数字修饰符 | `quickEndpoint`、隧道摘要、端点和端口 |

字号层级关系：`title2` > `title3` > `headline` > `body` > `callout` > `caption`。同一卡片内最多出现两级文字强调（标题 + 正文/说明）。

## 4. 颜色、材质与圆角

### 4.1 语义色

| 语义 | 颜色 | 使用位置 |
| --- | --- | --- |
| 品牌/选中/主要操作 | `Color.accentColor`（跟随系统强调色） | 侧边栏图标、选中背景、卡片标题图标、主要按钮、默认图标底色 |
| 运行中/成功 | `.green` | 隧道运行状态、守护进程运行中、Mihomo TUN 正常 |
| 启动中/重试/等待/警告 | `.orange` | 启动中、等待加入者、重试中、局域网暴露警告、TUN 未接管提示 |
| 失败/错误/危险 | `.red` | 连接失败、错误 `Notice`、未运行状态、破坏性操作文字 |
| 已停止/未知/次要信息 | `.secondary` | 停止状态、辅助说明、分组标题 |
| 类型标识 | 动态代理 `.indigo`、本地转发 `.blue`、远程转发 `.teal`、socat 中继 `.purple`、P2P `.cyan` | `TunnelConfig.kindTile` 的图标着色 |

### 4.2 背景与材质

- 控制中心右侧内容区：`Color(nsColor: .windowBackgroundColor)`。
- 侧边栏：`.thinMaterial`。
- 卡片表面：`Color(nsColor: .controlBackgroundColor).opacity(0.68)` + 1pt `.quaternary` 描边。
- 规则编辑器：`Color(nsColor: .textBackgroundColor)` + 1pt `.quaternary` 描边，隐藏 TextEditor 默认背景。
- 命令预览代码区：`.quaternary` 背景。
- 快速面板底部操作栏：`.primary.opacity(0.035)`。
- 快速面板行悬停：`Color.accentColor.opacity(0.09)`。
- 侧边栏导航选中：`Color.accentColor.opacity(0.16)`。
- 图标底块：`tint.opacity(0.12)`。
- 状态徽标背景：状态色 `opacity(0.12)`；紧凑模式无背景。
- 错误/警告提示背景：红色或橙色 `opacity(0.08)`。
- P2P 成员区域背景：`.quaternary.opacity(0.5)`。
- 不使用自定义 hex 颜色、不使用硬编码白色按钮前景色，也不使用阴影堆叠。

### 4.3 圆角

| 元素 | 圆角 |
| --- | --- |
| 卡片 `cardSurface` | `12 pt`，`.continuous` |
| 图标底块 `SymbolTile` | `size × 0.26`，`.continuous`（默认 34 → 约 `8.8 pt`） |
| 快速面板隧道行悬停 | `8 pt` |
| 侧边栏导航项 | `7 pt` |
| 错误/警告提示 `Notice` | `7 pt` |
| P2P 成员区域 | `8 pt` |
| 规则编辑器 / 命令预览 | `6 pt` |
| 状态胶囊 | `Capsule()` |

### 4.4 描边与分隔

- 卡片与输入类容器：`1 pt` `.quaternary` 描边。
- 页面区块分隔：`Divider()`；隧道列表行间分隔线左侧缩进 `60 pt`；快速面板行分隔线左侧缩进 `46 pt`。
- 页面头部、底部操作栏与内容之间均有 `Divider()` 分隔。

## 5. 间距体系

常用间距值来自现有实现，新增界面优先复用：

`2`（标题与摘要）、`4`（字行/组件内小间距）、`5`（徽标内间距、FieldRow 内容间距）、`6`（紧凑图标/文本间距）、`7`（卡片标题、P2P 成员行）、`8`（快速面板头部与提示）、`9`（行内元素间距、TunnelRow 外层间距）、`10`（底部栏、侧边栏底部、P2P 内边距）、`11`（卡片内元素间距）、`12`（侧边栏内边距、TunnelRow 主行间距、FieldRow 标签间距）、`14`（卡片堆叠、快速面板水平内边距）、`16`（卡片默认内边距、空状态内边距）、`18`（页面头部垂直内边距、弹窗滚动区内边距）、`20`（弹窗底部栏水平内边距）、`22`（页面内容内边距、顶部操作栏水平内边距）、`24`（页面头部水平内边距）。

## 6. 通用组件规格

实现见 `Sources/MTunl/DesignSystem.swift`：

| 组件 | 规格 |
| --- | --- |
| `SymbolTile` | 默认尺寸 `34 pt`；图标字号 `size × 0.46`、medium 字重；底块圆角 `size × 0.26`、底色 `tint.opacity(0.12)`；快速面板头部用 `24 pt`，行内用 `28 pt`，空状态用 `54 pt` |
| `StatusBadge` | 圆点 `7 × 7 pt` + 文字间距 `5 pt`；普通模式胶囊内边距水平 `9 pt`、垂直 `5 pt`，背景 `color.opacity(0.12)`；紧凑模式（`compact: true`）无胶囊背景、文字 `.secondary`、垂直内边距 `0` |
| `DaemonStatus` | 使用 `StatusBadge(compact: true)`：绿色「守护进程运行中」/ 红色「守护进程未运行」 |
| `Heading` | 垂直间距 `4 pt`；`prominent: true` 时标题 `.title2.bold()`、说明 `.callout`；普通模式标题 `.body.weight(.medium)`、说明 `.caption`；占满宽度、左对齐 |
| `SettingsCard` | 标题栏：图标宽 `18 pt` + 标题 `.headline`，间距 `7 pt`，图标使用强调色；正文间距 `11 pt`；自动为内容应用 `.textFieldStyle(.roundedBorder)`；使用 `cardSurface()` |
| `cardSurface(inset:)` | 内边距默认 `16 pt`，最大宽度铺满、左对齐；卡片背景 `.controlBackgroundColor.opacity(0.68)`；圆角 `12 pt`；1pt `.quaternary` 描边且不拦截点击 |
| `FieldRow` | 顶部对齐 HStack，间距 `12 pt`；标签 `.callout`、`.secondary`、宽度 `84 pt`、右对齐、顶部内边距 `4 pt`；右侧内容垂直排列、间距 `5 pt`、占满剩余宽度 |
| `Notice` | 图标 + 文案 `.callout`，普通错误红色/警告橙色；内边距 `9 pt`，占满宽度；背景同色 `opacity(0.08)`、圆角 `7 pt`；支持文本选择与 `.help` 完整提示 |
| `TunnelConfig.kindTile` | 隧道类型图标与颜色映射（见 4.1） |
| `TunnelConfig.quickEndpoint` | 快速面板端点文案：动态代理 `SOCKS5 · 监听地址:端口`；P2P `P2P <角色> · 虚拟 IP`；中继 `中转 · 监听端口 → 目标:端口`；本地/远程 `本地/远程 · 目标:端口 → 监听端口` |
| `TunnelStateLabel` | 8pt 状态圆点 + 状态文字；颜色映射见 4.1；`compact` 时运行中简写为「运行中」、重试中简写为「重试中」；支持 tooltip 显示完整状态与消息 |

## 7. 页面与弹窗规格

### 7.1 菜单栏快速连接面板（`TunnelMenuView`）

- **结构**：头部 → 分隔线 → 隧道列表（或空状态）→ 错误提示 → 分隔线 → 一体化底部操作栏。
- **头部**：`24 pt` 图标 + 「快速连接」`.headline` + 右侧紧凑守护进程状态；高度 `42 pt`。
- **隧道行**：`28 pt` 类型图标 + 两行信息（名称 / 端点摘要）+ 紧凑状态标签 + 启动/停止按钮。
  - 名称为 `.body.weight(.medium)`，单行截断；局域网暴露时显示橙色警告三角与说明 tooltip。
  - 端点摘要为 `.caption.monospacedDigit()`、`.secondary`、单行中部截断。
  - 状态为 `TunnelStateLabel(compact: true)`。
  - 启动/停止按钮 `.controlSize(.small)`、不拉伸。
  - 行高度 `48 pt`，水平内边距 `8 pt`，悬停强调色 9% 背景，圆角 `8 pt`。
  - 行间分隔线左侧缩进 `46 pt`。
- **空状态**：`SymbolTile` + `Heading("尚未配置隧道", "在控制中心新建第一条隧道。")`，内边距 `16 pt`。
- **底部栏**：左侧「控制中心…」带 `sidebar.left` 图标，右侧「退出界面」（tooltip 说明隧道继续由守护进程运行）；`.buttonStyle(.borderless)`，高度 `36 pt`。
- **错误**：`Notice` 最多 3 行，内边距 `8 pt`。

### 7.2 控制中心框架（`TunnelControlView` + `MTunlApp`）

- **侧边栏**：
  - 顶部品牌：`SymbolTile`（默认 34）+ 「MTunl」`.title2.bold()`，左侧缩进 `8 pt`，底部间距 `12 pt`。
  - 导航分组：「连接」包含 隧道管理、流量接管；「偏好设置」包含 通知设置、通用。
  - 分组标题 `.caption.weight(.semibold)`、`.secondary`，左缩进 `10 pt`，上间距 `14 pt`，下间距 `3 pt`。
  - 导航项高度 `34 pt`、水平内边距 `10 pt`、图标宽 `19 pt` 强调色；选中项强调色 16% 背景、圆角 `7 pt`、文字 semibold，并带 `.isSelected` 无障碍 trait。
  - 「隧道管理」右侧显示隧道总数（等宽数字）。
  - 底部固定守护进程状态。
- **右侧页面头部**：
  - 左侧 `Heading(prominent: true)` 显示页面标题与副标题；隧道多于 0 条时右侧显示「新建隧道」主按钮（`.borderedProminent`，快捷键 `⌘N`）。
  - 副标题随页面变化：隧道统计、Mihomo 自动保存说明、通知说明、通用说明。
  - 全局错误 `Notice` 显示在头部下方，水平内边距 `24 pt`、顶部 `12 pt`。
- **启动窗口行为**：
  - `MenuBarExtra` 使用 `.menuBarExtraStyle(.window)`，标签为 `MTunl` / `arrow.left.arrow.right`。
  - 登录自启带 `--background` 参数，只显示菜单栏；首次手动启动打开控制中心；之后可在快速面板点击「控制中心…」打开。
  - 记录首次打开状态的 UserDefaults key：`hasShownControlCenter`。

### 7.3 隧道管理

- **列表容器**：`cardSurface(inset: 0)`，行间 `Divider` 左侧缩进 `60 pt`。
- **空状态**：居中 VStack，间距 `12 pt`；`54 pt` 图标、`.title3.weight(.semibold)` 标题「还没有隧道」、`.secondary` 引导文案、主按钮「新建隧道」。
- **`TunnelRow`**：
  - 外层 VStack 间距 `9 pt`，内边距水平 `15 pt`、垂直 `14 pt`。
  - 主行 HStack 间距 `12 pt`：`34 pt` 类型图标 → 名称 `.headline` + 完整摘要 `.callout.monospacedDigit()`、`.secondary`、最多 2 行 → 状态徽标 → 启动/停止按钮（`.bordered`、固定尺寸）→ 「更多」菜单（`ellipsis.circle`，borderless，隐藏菜单箭头）。
  - 更多菜单项：编辑、复制命令、打开终端会话、SFTP 文件管理（非 P2P 显示）、分隔线、删除（destructive）。
  - P2P 房主房间成员：标题 `.caption.weight(.semibold)`「房间成员 · N」；成员行显示 6pt 连接状态圆点、虚拟 IP `.callout.monospacedDigit()`、传输方式（IPv4直连 / IPv6直连 / SSH中继 / 等待模式协商）`.caption`、`.secondary`、右侧「封禁」destructive 小按钮；区域内边距 `10 pt`，圆角 `8 pt`，左侧缩进 `46 pt`。
  - 局域网暴露警告：橙色 `.caption`，左侧缩进 `46 pt`。
  - 非运行状态消息：`.callout`，失败为红色、其余 `.secondary`，支持文本选择，左侧缩进 `46 pt`。

### 7.4 流量接管（Mihomo）

- **顶部操作栏**：标题区之外独立一行，水平内边距 `22 pt`、垂直内边距 `14 pt`；左侧状态 `StatusBadge`，右侧「重置授权」+ 主要操作按钮（启动 / 停止 / 重新启动，`.borderedProminent`）。
- **状态色**：停止 `.secondary`、启动中 `.orange`、运行且 TUN 开启 `.green`、运行但 TUN 未开启 `.orange`、失败 `.red`。
- **按钮禁用规则**：运行/启动中禁用「重置授权」；失败且未选择动态隧道时禁用启动类按钮；下载中禁用更新按钮。
- **内容区**：VStack 间距 `14 pt`；先显示 TUN 错误 `Notice` 或状态消息，再显示两张 `SettingsCard`。
- **内核与网络卡片**（icon `cpu`）：
  - 字段行：内核路径（输入框 +「选择…」按钮）、镜像前缀、混合端口（输入框宽 `86 pt` + 更新/下载按钮）、内核版本（运行中版本与缓存版本）。
  - 版本错误用 warning `Notice`；下载消息用 `arrow.down.circle` 图标 + `.callout`。
- **SSH 出口与规则卡片**（icon `point.3.connected.trianglepath.dotted`）：
  - SOCKS 出口 Picker（隐藏标签）。
  - 匹配规则 TextEditor 高度 `106 pt`、等宽 `.callout`、内边距 `6 pt`、圆角 `6 pt`、隐藏默认背景；空值显示两行等宽占位示例；下方 `.caption` 说明。
- **自动保存**：`path`、`mirror`、`rulesText`、`mixedPort`、`selectedTunnel` 任一变化均调用 `save()`，保持原有立即保存行为。

### 7.5 通知设置（`NotificationEditor`）

- **布局**：页面头部由控制中心提供，不再重复「通知设置」标题；主体为可滚动卡片区，内边距 `22 pt`，卡片间距 `14 pt`。
- **Bark 卡片**（icon `bell.badge`）：
  - `FieldRow`：推送地址、设备 Key（SecureField，占位「地址已含 Key 时留空」）、展示选项（铃声/分组两个输入框并排）、提醒级别 Picker（默认 + active/timeSensitive/passive/critical）。
  - 分隔线后为 AES 加密区：开关 + 锁图标 + `.body.weight(.medium)`；开启后显示加密参数（AES 128/192/256 与 mode 两个 Picker + 填充说明 `.caption`）、密钥 SecureField、CBC 模式下的初始向量 IV SecureField。
- **ntfy 卡片**（icon `antenna.radiowaves.left.and.right`）：主题地址、访问令牌 SecureField。
- **底部固定操作栏**：顶部 `Divider`，内边距水平 `22 pt`、垂直 `14 pt`；可显示最多 5 行错误 `Notice`；左侧 `.caption` 提示「测试通过后保存两项服务的设置。」；右侧「取消」与「测试并保存」。
- **状态**：读取失败/不可读或保存中时主体禁用；保存中按钮显示「正在测试…」并禁用取消、保存；快捷键 `Esc` 取消、`Return` 测试并保存。

### 7.6 通用设置

两张 `SettingsCard`，垂直间距 `16 pt`：

1. **启动与诊断**（icon `macwindow`）：
   - 登录时自启：左侧 `Heading` 说明「在后台启动，仅显示菜单栏图标。」，右侧系统风格开关 `.toggleStyle(.switch)`，隐藏标签。
   - 运行日志：左侧 `Heading` 说明路径 `~/Library/Logs`，右侧「打开日志目录」按钮。
2. **退出**（icon `power`）：
   - 保留后台连接：说明「关闭菜单栏和窗口，守护进程继续运行隧道。」+「退出界面」。
   - 结束所有连接：说明「停止所有隧道，同时退出守护进程和界面。」+「全部停止并退出」（destructive）。

### 7.7 隧道编辑弹窗（`TunnelEditor`）

- **尺寸**：`630 × 620 pt`，在控制中心通过 `.sheet(item:)` 弹出。
- **头部**：`34 pt` 类型图标 + `Heading(prominent: true)`（标题「新建/编辑隧道」+ 当前类型的 `directionDescription`）；内边距水平 `22 pt`、垂直 `16 pt`。
- **滚动内容区**：间距 `14 pt`，内边距 `18 pt`，按条件显示分组卡片：
  1. 基本信息（icon `slider.horizontal.3`）：名称、类型 Picker。
  2. SSH 连接（icon `terminal`，仅 SSH 类型）：主机 + 端口（端口框 `76 pt`）、用户、认证方式分段 Picker（说明文字随方式变化）、私钥路径（私钥方式时显示）、跳板机。
  3. P2P 房间（icon `person.2`，仅 P2P）：角色分段 Picker、预共享密钥 SecureField + 说明、我的虚拟 IP、房主 IP（peer）或加入者 IP/CIDR（master）、直连策略 checkbox + 说明。
  4. 监听与目标（icon `network`，标题使用 `listenLabel`）：监听地址 + 端口（端口框 `76 pt`）、中继端口（P2P）、目标地址 + 端口、非回环地址橙色 `Notice`。
  5. 命令预览：`DisclosureGroup("命令预览")` 包裹在 `cardSurface(inset: 12)` 中；代码区等宽 `.callout`、高度 `88 pt`、可滚动、可选中、内边距 `10 pt`、圆角 `6 pt`。
- **底部固定操作栏**：`Divider` 后内边距水平 `20 pt`、垂直 `14 pt`；显示校验/操作错误 `Notice`（最多 4 行）；非 P2P 时左侧保留「守护进程启动时自动开启」checkbox；右侧「取消」（`Esc`）与「保存」（`Return`）。
- **逻辑保持**：字段状态、空值处理、P2P 密钥校验（1–1023 字节、不可含控制字符、已存在密钥时留空沿用）、`validate()` 与 `build()` 规则均不随布局改动。

## 8. 交互与功能设计约定

- **信息架构**：菜单栏只保留高频的快速启停与入口；配置、Mihomo、通知、退出策略全部收进控制中心，页面按「连接 / 偏好设置」分组。
- **新建入口**：隧道列表非空时入口在页面头部右侧；为空时在居中空状态中同时出现，快捷键 `⌘N`。
- **保存策略**：
  - Mihomo 设置采用即时自动保存（`.onChange`）。
  - 通知设置采用「测试并保存」，测试通过后才落盘，失败保留原配置并显示错误。
  - 隧道编辑采用底部显式「保存 / 取消」，校验失败显示在操作栏上方。
- **危险操作**：删除、封禁、全部停止并退出使用 destructive 角色或红色语义；「退出界面」与「全部停止并退出」分列并明确说明后果。
- **状态与反馈**：
  - 状态徽标用颜色 + 文案双重编码，不单靠颜色。
  - 错误使用 `Notice`（红）/ warning `Notice`（橙），长消息支持换行、文本选择和 tooltip。
  - 悬停提供行高亮与完整摘要提示；按钮禁用、进行中状态明确。
- **无障碍**：
  - 图标底块与纯装饰圆点隐藏无障碍；菜单等图标按钮提供 `accessibilityLabel`；页面/卡片标题使用 header trait；侧边栏选中项添加 `.isSelected`。
  - 主要状态与文本保留对比度，颜色仅作辅助。
- **适配**：浅色/深色模式由系统语义色与材质自动适配；窗口缩放到最小尺寸时侧边栏固定、内容区仍可滚动；弹窗主体可滚动且底部按钮始终可见。

## 9. 实现文件对应关系

| 文件 | 负责内容 |
| --- | --- |
| `Sources/MTunl/DesignSystem.swift` | 通用组件、卡片表面、状态徽标、表单行、提示、隧道类型图标与快速摘要 |
| `Sources/MTunl/MTunlApp.swift` | 菜单栏场景、控制中心 NSWindow 尺寸/行为、首次启动打开逻辑 |
| `Sources/MTunl/TunnelMenuView.swift` | 快速连接面板 |
| `Sources/MTunl/TunnelControlView.swift` | 控制中心框架、侧边栏、页面头部、隧道管理、通用设置 |
| `Sources/MTunl/TunnelRow.swift` | 隧道列表行、状态标签、P2P 房间成员与警告 |
| `Sources/MTunl/MihomoPanel.swift` | 流量接管页面 |
| `Sources/MTunl/NotificationEditor.swift` | 通知设置页面 |
| `Sources/MTunl/TunnelEditor.swift` | 隧道新建/编辑弹窗 |

## 10. 后续维护约定

- 新页面必须复用 `Heading`、`SettingsCard`、`FieldRow`、`Notice`、`SymbolTile`、`StatusBadge`，不要重新定义一套相似的私有卡片样式。
- 新增颜色优先使用系统语义色或现有状态色；确需品牌色时只通过 `Color.accentColor` 或低透明度强调色表达。
- 表单标签保持 `FieldRow` 的 `84 pt` 标签列，按钮区保持底部固定操作栏，内容只放在可滚动区域。
- 调整尺寸或视觉 token 时同步更新本文件与对应源码。
