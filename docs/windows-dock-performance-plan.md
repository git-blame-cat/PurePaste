# Windows 端 DockWindow 快捷键唤出性能与渲染掉帧优化方案

> 状态：待实施（方案已结合源码与架构红线完成复核）  
> 适用端：`windows/`（C# / WPF / .NET 10，Windows 10 19041+ / Windows 11）

## 1. 背景与核心结论

在 Windows 下通过全局快捷键唤出 `DockWindow` 时，存在首帧响应慢、偶发二次闪跳以及展开后切卡/悬停掉帧的问题。沿完整唤出链路排查后确认，**瓶颈不在全局热键 Hook 或 SQLite 阻塞主线程**（`GlobalShortcutService` 已在独立高优先级线程运行且异步派发，`PurePasteDatabase.ReadAsync` 也已通过 `Task.Run` 离主线程执行），而由以下叠加因素导致：

1. **呼出首帧延迟主因（P0，约 50–150+ ms）**：每次呼出都在 UI 线程同步执行全屏宽 `Graphics.CopyFromScreen`（触发 DWM GPU→CPU 读回停顿）+ 单线程 CPU 3-Pass 盒式模糊 + `UpdateLayout()` + 人为 `WaitForRenderedFramesAsync(1)` 等帧，且隐藏时直接清空缓存。
2. **展开与切卡掉帧主因（P0）**：`DockWindow` 为兼容 Win10 19044 矢量大圆角与 ClearType 文本清晰度，采用 `AllowsTransparency="True"`（Win32 分层窗口 `UpdateLayeredWindow`，每帧变化需将整窗 ARGB 表面 6–11 MB 从 GPU 读回 CPU 提交 DWM）。在此之上叠加了整窗 `Quality` 阴影、选中卡片双层 `Radius=48, Quality` 模糊/阴影及每卡 2 个 `HeaderTextShadow`，配合 180 ms 选中上浮位移动画，导致切卡/悬停逐帧重算大核着色器并全窗回拷。
3. **次生抖动与冷启动（P1）**：隐藏期间有新复制只标脏不刷新（导致呼出后二次重排闪烁）；刷新时在 UI 线程一次性构造最多 200 张 `ClipboardCardModel` 并立即派发全部图片解码与 Shell 图标探测，实质架空了 `VirtualizingStackPanel`；`--background` 启动仅 `EnsureHandle()` 未做视觉树预热；`ToggleVisibility()` 还存在抢跑双激活竞态。

---

## 2. 必须严守的平台约束与红线

在落地任何优化前，必须严格遵守以下既有约束（见 `AGENTS.md` 与 `docs/architecture.md` 第 3.6 节）：

- **焦点与中文 IME 直通红线**：唤出即常规激活，由常驻视觉树的 `SearchBox` 持有键盘与 TSF 输入法焦点，实现零拦截、零按键重放直通微软拼音；隐藏或 `SendInput` 粘贴前必须准确还原 `_returnForeground`。
- **Win10 19044 兼容红线**：`docs/architecture.md` 第 3.6 节已实测淘汰路线 B1（`SetWindowCompositionAttribute` + `SetWindowRgn`，拖拽掉帧且圆角锯齿）与路线 B2（`AllowsTransparency="False"` + `DwmExtendFrameIntoClientArea(-1)` + `HostBackdropBrush`，Win10 19044 LTSC 下 WPF ClearType 正文发花残缺且模糊退化为实白底）。在最低系统版本仍为 Windows 10 19041+ 期间，**保留单层透明常驻窗架构，在架构内部做根因级减负**（仅在未来最低版本收敛至 Win11 22H2+ 时再单独评估原生 `DWMSBT_TRANSIENTWINDOW`）。
- **零自拍约束**：不可简单改为“先将 `DockWindow` 置为 `Opacity = 1` 再后台 `CopyFromScreen`”，否则 GDI 桌面 DC 会截到 `DockWindow` 自身导致重影反馈；若需先揭幕后补模糊图，必须配合 `SetWindowDisplayAffinity(..., WDA_EXCLUDEFROMCAPTURE)`（Win10 19041+ 原生支持）隔离自身并在采样完成后恢复 `WDA_NONE`。

---

## 3. 根因清单与源码定位

### [P0-1] 呼出主线程同步截屏 + 单线程 CPU 3-Pass 模糊 + 强制同步布局与等帧

- **代码定位**：
  - `windows/Views/DockWindow.xaml.cs:366-404`（`ShowSnapshotBackdropAsync`）
  - `windows/Views/DockWindow.xaml.cs:925-965`（`CaptureDockBackdropAt`）
  - `windows/Platform/LiquidGlassBackdrop.cs:96-216`、`280-311`（`CaptureRawHalfRes` / `RenderBlurred` / `BoxBlurVertical`）
  - `windows/Views/DockWindow.xaml.cs:1093-1095`（`HideDock` 清空缓存）
- **根因说明**：
  1. 2K/4K 高 DPI 屏幕下贴底全宽采样区可达 ~3800×750 物理像素（约 11 MB），`Graphics.CopyFromScreen` 在 WDDM/DWM 下会触发同步 GPU→CPU 读回停顿，阻塞 UI 线程 25–80+ ms（4K/HDR 下更高）。
  2. `CaptureRawHalfRes` 实际为线性 1/2 降采样（像素面积 1/4，并非注释所述 1/4 线性降采样），在 UI 线程单线程执行降采样、饱和度提亮及 3 遍（6 趟）盒式模糊；每像素每通道执行整数除法，且 `BoxBlurVertical` 按列跨大步长访问产生严重 Cache Miss，同时分配约 2.8 MB LOH 数组。
  3. 紧接着同步调用 `UpdateLayout()` 并 `await WaitForRenderedFramesAsync(Dispatcher, frames: 1, timeoutMs: 30)`，额外硬等 1 个垂直同步帧（16.7–30 ms）才切换 `Opacity = 1`。
  4. `HideDock()` 直接丢弃 `DockBackdropBlurImage.Source` 与 `_capturedBackdropRaw`，导致每次呼出均走完整冷链路。

### [P0-2] 分层窗口下叠加多重 `RenderingBias="Quality"` 大半径着色器与位移动画

- **代码定位**：
  - `windows/Views/DockWindow.xaml:6`（`AllowsTransparency="True"`）
  - `windows/Views/DockWindow.xaml:18`、`597`、`608`（`HeaderTextShadow`）
  - `windows/Views/DockWindow.xaml:325-329`（整窗 `DockShadowLayer` `DropShadowEffect BlurRadius="16" RenderingBias="Quality"`）
  - `windows/Views/DockWindow.xaml:573-582`、`623`、`661`、`720`（卡片 `CardGlow`、`CardShadow`、双层 `CardClipGrid`、`BitmapScalingMode="HighQuality"`）
  - `windows/Views/DockCardAppearance.cs:34-67`（选中态 `BlurEffect(Radius=48, Quality)` + `DropShadowEffect(BlurRadius=48, ShadowDepth=14, Quality)`）
  - `windows/Views/DockWindow.xaml.cs:1147-1163`（180 ms `TranslateTransform.Y` 上浮动画）
- **根因说明**：
  1. `AllowsTransparency="True"` 关闭硬件 Direct-Flip，每帧重绘需整窗 32-bit ARGB 表面回拷到 CPU 提交 DWM。
  2. 整窗 `Quality` 阴影 + 可见卡片每张 1 个卡片阴影 + 2 个 `HeaderTextShadow` 导致一屏常驻 15–30 个离屏 Shader RenderTarget。
  3. 选中切卡时同时激活两个 `Radius=48, Quality` 着色器（`CardGlow` + `CardShadow`），再叠加 180 ms 逐帧 `TranslateTransform.Y` 动画，使连续 11–22 帧触发大规模高精度卷积与整窗回拷，直接掉帧。
  4. `CardClipGrid` 每次 `SizeChanged` 均通过 `UiHelpers.ContinuousRect` 现算新的 4 段三次贝塞尔 `StreamGeometry`，未按尺寸共享缓存；小尺寸图标均使用开销最高的 `HighQuality`（Fant）缩放。

### [P1-1] 隐藏期跳过数据刷新（`_dataDirty` 延迟）导致呼出后二次闪跳

- **代码定位**：
  - `windows/Views/DockWindow.xaml.cs:318-323`（`ScheduleReload` 在 `!_isDockOpen` 时直接 return）
  - `windows/Views/DockWindow.xaml.cs:413-417`（揭幕后触发 `ReloadAndOptionallyScrollTopAsync`）
  - `windows/Views/DockWindow.xaml.cs:628-687`（`ReconcileItems`）
- **根因说明**：
  - 用户通常在复制新内容后才按热键呼出，因此 `_dataDirty` 几乎必为 `true`；结果是先展示旧卡片，几十毫秒后后台查询返回再在 UI 线程逐条执行 `_items.Insert/Move/RemoveAt`（且含 `O(N²)` 线性查找），造成肉眼可见的二次刷新与重排卡顿。

### [P1-2] `ClipboardCardModel` 构造期急切触发 200 张卡片的媒体解码与 Shell I/O

- **代码定位**：
  - `windows/Views/DockCardModels.cs:634-753`、`846-883`（构造函数立即触发 `LoadImageAsync`、`ResolveFileEntriesAsync`、`RebuildActions`）
  - `windows/Views/HighlightedTextBlock.cs:11-73`（3 个依赖属性各自独立触发 `Rebuild()`）
  - `windows/Views/DockWindow.xaml:796-824`（未悬停卡片仍实例化底栏 `Actions` 4 按钮控件树）
- **根因说明**：
  - 虽开启了 `VirtualizingStackPanel` 回收，但 `ReconcileItems` 在 UI 线程一次性为最多 200 条记录构造 `ClipboardCardModel` 并立即派发全部 200 张卡的磁盘读、PNG 解码、`SourceIconRenderer` 像素扫描与 `File.Exists`/Shell 图标提取，密集 `BeginInvoke` 回 UI 线程抢占首帧与滚动帧预算。
  - 容器复用时 `HighlightedTextBlock` 的 `Value`/`Highlight`/`IsLinkActive` 变更各自触发一次全量 `Inlines.Clear()` 与 `Run` 重建。

### [P1-3] `--background` 启动未做离屏预热 & `ToggleVisibility()` 抢跑双激活竞态

- **代码定位**：
  - `windows/App.xaml.cs:320-329`、`windows/Views/DockWindow.xaml.cs:80`、`110-120`
  - `windows/Views/DockWindow.xaml.cs:338-343`（`ToggleVisibility`）
- **根因说明**：
  - `EnsureHandle()` 仅创建 Win32 HWND，不会触发布局展开、资源字典解析与 `Loaded` 初始化，导致后台启动后的第一次热键呼出集中承受 300–600 ms 冷启动。
  - 开启 `FocusSearchOnOpen` 时，`ToggleVisibility()` 在调用异步 `ShowDock()` 后同一同步栈立刻调用 `OpenSearchAndFocus()`，此时窗口仍在屏外透明且带 `WS_EX_NOACTIVATE`，紧接着 `ShowSnapshotBackdropAsync` 完成后又会激活第二次。

### [P2] 注册表与 SQLite 样板开销

- **代码定位**：
  - `windows/Platform/WindowMaterialService.cs:67-71`、`100-104`（`IsDarkMode` / `IsTransparencyEnabled` 无缓存同步读注册表）
  - `windows/Views/UiHelpers.cs:41-46`（`FrozenBrush` 每次新建无缓存）
  - `windows/Storage/PurePasteDatabase.cs:505-511`（每次 `OpenAsync` 重复发 `PRAGMA journal_mode = WAL`）
  - `windows/Storage/WindowsUiStore.cs:165-235`（3 个相关子查询 + 默认首屏拉 200 条）

---

## 4. 分阶段根因级优化方案

### 第一阶段（P0，收益最大：立竿见影压低呼出延迟与切卡掉帧）

#### 1.1 毛玻璃呼出离主线程 + `WDA_EXCLUDEFROMCAPTURE` 零自拍秒出
- **目标文件**：`windows/Platform/Win32Native.cs`、`windows/Platform/LiquidGlassBackdrop.cs`、`windows/Views/DockWindow.xaml.cs`
- **具体改法**：
  1. 在 `Win32Native.cs` 引入 `SetWindowDisplayAffinity`（`WDA_NONE = 0x0`、`WDA_EXCLUDEFROMCAPTURE = 0x11`，Win10 19041+ 原生支持）。
  2. 呼出 `DockWindow` 时：
     - 先临时设置 `WDA_EXCLUDEFROMCAPTURE`（若系统/驱动返回失败则自动回退为先在后台采样再揭幕）；
     - **不阻塞等待截屏与模糊**，先用半透明底色 `DockGlassTintLayer` 托底，直接移回目标位置、清除 `WS_EX_NOACTIVATE | WS_EX_TRANSPARENT`、`Opacity = 1` 并执行唯一一次 `ActivateAndFocusSearch()`；彻底移除呼出路径上的同步 `UpdateLayout()` 与 `WaitForRenderedFramesAsync(1)`。
  3. 同步在后台线程（按 `_showEpoch` 校验防过期）执行背景采样与模糊：
     - 将降采样从线性 1/2 降为**线性 1/4（像素面积 1/16，计算量直降 4 倍）**（大半径柔焦下与 1/2 视觉几乎无差）；
     - 盒式模糊使用定点乘法替代整数除法、水平/垂直分块并行并复用 `ArrayPool<byte>` 消除 LOH 分配；
     - 完成后回到 UI 线程将冻结 `BitmapSource` 赋给 `DockBackdropBlurImage`，并立即恢复 `SetWindowDisplayAffinity(hwnd, WDA_NONE)`（保证用户平时截图软件可正常截取 Dock）。
  4. 调整高度或模糊滑块时沿用已捕获的 `_capturedBackdropRaw` 异步重算，不阻塞拖拽帧。

#### 1.2 彻底清除分层窗口上的 `RenderingBias="Quality"` 大半径着色器
- **目标文件**：`windows/Views/DockCardAppearance.cs`、`windows/Views/DockWindow.xaml`、`windows/Views/UiHelpers.cs`、`windows/Views/CardClipGrid.cs`
- **具体改法**：
  1. **消除选中态双 `Radius=48, Quality` 着色器**：
     - 移除 `DockCardAppearance.GlowBlur`（`BlurEffect Radius=48, Quality`），改用零 Shader 开销的多层软边径向渐变/边框叠加或预烘焙冻结 9-Slice 光晕图层呈现选中光晕；
     - 将 `LightSelected` / `DarkSelected` 的 `DropShadowEffect` 降至 `RenderingBias = RenderingBias.Performance` 且 `BlurRadius <= 16`（或统一采用预烘焙 9-Slice 阴影图彻底摆脱 `DropShadowEffect`）。
  2. **轻量化整窗阴影并移除文字阴影**：
     - 将 `DockWindow.xaml` 中 `DockDropShadow` 的 `RenderingBias` 改为 `Performance`（或 9-Slice 阴影层）；
     - 移除卡片标题与副标题上的 `HeaderTextShadow`（保留顶栏深色背景高对比度，一次性消除一屏 12–20 个离屏 Shader Target）。
  3. **共享冻结 `ContinuousRect` 几何与轻量化图像缩放**：
     - 保留 `CardShape`（外框/投影轮廓）与 `CardBody`（内缩裁剪）的职责分工，在 `UiHelpers.ContinuousRect` 中按量化后的 `(Width, Height, Radius, Inset)` 缓存共享冻结 `StreamGeometry`（上限 64 项），全屏同尺寸卡片零重复构建；
     - 将卡片内小尺寸来源图标与文件列表图标的 `RenderOptions.BitmapScalingMode` 改为 `Linear`（配合解码目标尺寸避免运行期高开销 Fant 重采样）。

---

### 第二阶段（P1，消除首次冷启动、二次闪烁与焦点竞态）

#### 2.1 隐藏态后台防抖预刷新
- **目标文件**：`windows/Views/DockWindow.xaml.cs`
- **具体改法**：
  - 当 `!_isDockOpen` 收到 `ScheduleReload` / 剪贴板捕获变更时，不再直接 `return`，而是启动一个 **350 ms 防抖定时器**在后台执行 `QueryCardsAsync` 并在低优先级（`DispatcherPriority.Background`）静默完成 `ReconcileItems` 与筛选器更新（窗口处于屏外 `Opacity = 0` 停放态，对用户无感知）。
  - 用户后续按下快捷键时 `_dataDirty` 绝大多数情况已为 `false`，揭幕即最新卡片，彻底消除二次闪烁与重排。

#### 2.2 `--background` 启动离屏静默预热
- **目标文件**：`windows/App.xaml.cs`、`windows/Views/DockWindow.xaml.cs`
- **具体改法**：
  - 在 `--background` 启动路径中，主服务就绪后延迟 1.5 秒在 `DockWindow` 上调用 `WarmupOffScreenAsync()`：先设 `Opacity = 0` + `SetParkedWindowStyles(parked: true)` + `ParkWindowOffScreen()`，调用一次 `Show()` 完成 `Loaded`、主题资源加载、首次布局测量与首批数据预热，全程携带 `WS_EX_NOACTIVATE | WS_EX_TRANSPARENT` 绝不抢占当前前台窗口焦点。

#### 2.3 修复 `ToggleVisibility()` 抢跑双激活竞态
- **目标文件**：`windows/Views/DockWindow.xaml.cs`
- **具体改法**：
  - 删除 `ToggleVisibility()` 中 `ShowDock()` 之后同步调用的 `OpenSearchAndFocus()`；将 `FocusSearchOnOpen` 的逻辑收敛到 `ShowDock()` 完成 `SetParkedWindowStyles(parked: false)` 且 `Opacity = 1` 后的单次激活收口点，保证焦点与微软拼音 IME 状态一次到位。

---

### 第三阶段（P1/P2，消除长历史列表与滚动抖动）

#### 3.1 按视口懒加载卡片媒体资源与底栏 `Actions`
- **目标文件**：`windows/Views/DockCardModels.cs`、`windows/Views/DockWindow.xaml.cs`
- **具体改法**：
  1. 将 `ClipboardCardModel` 构造函数中的 `LoadImageAsync`（来源图标、缩略图、单图文件预览）与 `ResolveFileEntriesAsync` 拆出为幂等的 `EnsureMediaLoaded()`，仅在 `CardRoot_Loaded` / `CardRoot_DataContextChanged`（卡片真正进入 `CardList` 可视区）时调用，并复用内存缓存命中同步赋值，彻底消除单次刷新 200 路并发 I/O 风暴。
  2. 当 `!AlwaysShowActions && !_isFooterHovered` 时，`ClipboardCardModel.Actions` 返回空集合 `[]`，仅在鼠标悬停底栏或开启常显操作栏时才惰性构建 4 个 `CardActionModel`，零成本砍掉未悬停卡片的按钮控件树开销。
  3. 优化 `ReconcileItems`：用 `Dictionary<string, int>` 替代内层线性扫描，消除 `O(N²)` 匹配。

#### 3.2 `HighlightedTextBlock` 快速路径与系统状态/画刷缓存
- **目标文件**：`windows/Views/HighlightedTextBlock.cs`、`windows/Platform/WindowMaterialService.cs`、`windows/Views/UiHelpers.cs`
- **具体改法**：
  1. `HighlightedTextBlock` 当 `string.IsNullOrWhiteSpace(Highlight)` 且 `!IsLinkActive` 时，直接赋值 `Text = value` 走 WPF 快速文本渲染路径，跳过 `Inlines` 与 `Run` 构造；在多属性同帧变更时合并重建。
  2. `WindowMaterialService` 缓存 `IsDarkMode` 与 `IsTransparencyEnabled`，订阅 `SystemEvents.UserPreferenceChanged` 在系统主题/透明设置变化时失效刷新，消除每次呼出十余次同步注册表读取。
  3. `UiHelpers.FrozenBrush(Color)` 使用静态缓存字典（按 ARGB uint 索引，设合理容量上限）避免重复分配冻结 `SolidColorBrush`。

#### 3.3 SQLite 初始化与首屏查询精简
- **目标文件**：`windows/Storage/PurePasteDatabase.cs`、`windows/Storage/WindowsUiStore.cs`
- **具体改法**：
  1. `PRAGMA journal_mode = WAL` 为数据库文件级持久属性，仅在库初始化时执行一次，不再于每次 `OpenAsync` 重复发送。
  2. `QueryCardsAsync` 将 3 个按行相关子查询合并为单次按 `sync_key` 分组聚合的 `LEFT JOIN`（配合 `sync_item_blobs(sync_key, optional)` 索引），并评估将首屏初始加载上限从 200 缩减至 50–60 条、滚动临近尾部时按需追加分页。

---

## 5. 预期验收指标

| 指标 | 优化前体感/现状 | 目标预期 |
| --- | --- | --- |
| 常规快捷键呼出至窗口可见且可输入中文 | 60–180+ ms（4K/HDR 更高） | **< 20 ms**（首帧秒出，背景模糊 10–25 ms 后平滑铺入，无自拍重影） |
| 后台启动后首次呼出 | 300–600 ms | **< 30 ms**（离屏静默预热完成，不抢前台焦点） |
| 复制新内容后立即呼出 | 先显示旧卡片再闪跳重排 | **零闪烁**，揭幕即最新卡片 |
| 方向键快速切卡 / 鼠标滑过卡片 | 明显掉帧、跟手迟滞 | 稳定贴近显示器刷新率（60/120fps） |
| 焦点与微软拼音 IME | 常规激活直通输入 | 100% 保持原语义且消除双激活竞态 |
