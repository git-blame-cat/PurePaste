# PurePaste 总体架构设计

## 1. 产品定位与边界锁定

PurePaste 是面向 **macOS、Windows、Android** 的三端纯原生、本地优先剪贴板管理器，配套轻量自建 **Go Hub**。目标是在 100% 保留核心高频剪贴板体验的前提下，彻底摆脱跨端 WebView 与重型编译链（零 Rust、零 Node、零 NDK）。

### 1.1 完整保留的核心能力（明细见 `docs/feature-parity.md`）

- **剪贴板核心**：监听、写回、模拟粘贴、三层防回环（含 RustDesk/RDP 场景）、SQLite + `trigram` FTS5 中文毫秒级搜索、收藏/置顶/备注、敏感内容与密码管理器保护开关（可配忽略收录/脱敏展示/禁止同步）、自动过期与配额清理。
- **体验与管理**：Paste 风格桌面横向 Dock 卡片流 + 预览气泡 + 窗口置顶 Pin、富文本（HTML / RTF / Markdown）预览、复制音效、来源应用识别/图标缓存/渐变色与筛选、自定义分组、窗口定位模式、Windows 管理员提权支持、Android 原生悬浮窗毛玻璃/主页合一/手势唤起/系统分享接收。
- **双模端到端加密同步**：
  - **纯局域网一等支持**：无需部署或配置 Hub，仅靠 mDNS 自动发现 + 稳定派生端口直连即可完成全功能同步与高速直传大文件；
  - **自建 Go Hub（零账号注册）**：通过 `hub_token` 鉴权与 `lan_space_id` 隔离空间，跨公网或对端离线时通过 HTTPS/WSS 同步元数据，并通过与局域网一致的 **4 MiB 分块流式加密接口** 中转大文件；
  - **大文件默认策略**：文本与 ≤ 512 KiB 图片自动同步；大文件默认仅推送元数据卡片，点击时优先局域网直连拉取并支持回退 Go Hub（支持用户配置局域网自动下载阈值）。
- **轻量化更新**：按平台拆分独立更新清单 JSON，检测到新版本后自动下载安装包并直接唤起系统打开（macOS 打开 `.dmg`、Windows 启动安装程序、Android 经 `FileProvider` 拉起系统安装器）。

### 1.2 明确砍掉的冗余能力

- **零 Rust / 零 WebView 常驻 / 零 Node / 零 Android NDK & JNI**。
- **砍掉 P2P 公网打洞（Iroh/STUN/Relay）**：跨公网统一走自建 Go Hub，局域网走纯直连。
- **砍掉自定义主题系统**：三端直接跟随操作系统浅色/深色模式与原生材质。
- **砍掉多语言 i18n**：纯中文界面。
- **砍掉自定义右键菜单弹窗**：三端全部使用系统原生右键菜单 / 长按菜单。
- **砍掉 `.ecopastebak` 定制加密归档、旧版自动探测迁移向导、OS 级拖出（`drag_out`）与复杂静默自更新器**。

---

## 2. 四端技术栈与最低系统版本

| 端 | 语言与最低系统 | 存储与搜索 | 加密、密钥与网络 | 平台核心原生能力 |
| --- | --- | --- | --- | --- |
| **Go Hub (`server/`)** | Go 1.27+（Linux Docker `amd64`/`arm64`） | `modernc.org/sqlite`（零 CGO）+ 磁盘分块 Blob | 标准库 `crypto/aes` & `crypto/hkdf`、`coder/websocket`、Zstd | 单静态二进制，Docker 镜像 ~15–20 MB，数据卷 `purepaste-sync-data`，支持 `--dev` 本机联调 |
| **macOS (`macos/`)** | Swift 6 + SwiftUI + AppKit（**macOS 26+**，Apple Silicon） | GRDB.swift (`trigram` FTS5) + WebP 缩略图 | `CryptoKit`、**Keychain**、`Network.framework` (mDNS/WS)、`URLSession` | 原生 Liquid Glass（仅导航/浮层）、`NSPanel` (`nonactivatingPanel` + `canJoinAllSpaces` + `fullScreenAuxiliary`)、`NSPasteboard` 私有 Marker、`CGEvent`、原生 `NSMenu` |
| **Windows (`windows/`)** | C# + WPF（**Windows 10+ / Windows 11**，.NET 10 LTS 单文件 x64） | `Microsoft.Data.Sqlite` (`trigram` FTS5) + WebP 缩略图 | `AesGcm`、**DPAPI**、`ClientWebSocket`、`HttpClient`、纯 C# mDNS（过滤虚拟网卡） | Win32 P/Invoke（私有格式 Marker、低级键鼠钩子、`SendInput`、托盘、Win11 `ThemeMode="System"` Fluent / Win10 降级、搜索态临时激活支持中文 IME、UAC 提权） |
| **Android (`android/`)** | Kotlin + Jetpack Compose（**Android 15+ / `minSdk = 35`**, `targetSdk = 36`, `arm64-v8a`） | Room (`trigram` FTS5) + WebP 缩略图 | `javax.crypto`、**Android Keystore**、OkHttp (HTTP/WS)、新版 `NsdManager` | **主页与悬浮窗共用同一套 Compose 卡片**、原生悬浮窗模糊、前台服务保活、个人热点监听、`ACTION_SEND` 分享、ML Kit 扫码、`FileProvider` APK 直装 |

---

## 3. 性能、搜索与防回环专项设计

### 3.1 中文搜索与列表 120fps 渲染
- **SQLite DDL 单一真相源**：三端共用 `spec/schema.sql`，FTS5 统一使用内置 `tokenize = 'trigram'`，原生支持中英文与代码任意 3 字符以上子串毫秒级命中；1–2 字符短中文关键词自动回退 `LIKE` 查询。
- **主列表懒加载大文本**：主列表查询绝不拉取完整 `content`，只读 `summary`（≤ 256 字符）+ `text_char_count`，预览或复制时按 `id` 按需读取。
- **WebP 缩略图**：原图保留无损格式用于写回，卡片缩略图统一生成 WebP（长边 ≤ 480px），体积比 PNG 缩略图小 70%–85%。
- **复杂 HTML 预览**：Markdown / RTF 走原生富文本组件（`AttributedString` / `FlowDocument` / `AnnotatedString`）；仅复杂 HTML 预览弹窗按需懒加载轻量解析，主进程绝不常驻 WebView。

### 3.2 三层递进防回环（含 RustDesk / RDP 叠加场景）
1. **第 1 层（0ms 精准拦截，覆盖 99.9% 场景）**：
   - macOS：写入 `NSPasteboardItem` 时附带私有类型 `com.purepaste.origin` 并记录 `changeCount`；
   - Windows：写入时附带 `RegisterClipboardFormatW("PurePasteOrigin")` 并记录 `GetClipboardSequenceNumber()`（配合 `GetClipboardOwner()`）；
   - Android：写入 `ClipData` 时在 `ClipDescription.extras` 写入 `com.purepaste.origin`。
2. **第 2 层（外部进程剥离 Marker 兜底，专治 RustDesk / RDP / 虚拟机共享剪贴板）**：
   - 当远程桌面剥离私有 Marker 并重编码图片再次写入剪贴板时，在 **5 秒去重窗** 内用文本精确哈希或图片 **64-bit `dHash`**（缩至 `9×8` 灰度，< 0.2ms，汉明距离 ≤ 2）比对近期同步/本机记录，命中即静默抑制。
3. **第 3 层（淘汰保护）**：
   - 本地配额清理跳过 24 小时内仍有未完成 Outbox / Blob 任务的记录，防止清理删掉待传源文件。

---

## 4. 原 EcoPaste 全量 147 次提交深坑 → PurePaste 原生最优解核查矩阵

| 领域 | 原 EcoPaste 踩过的历史深坑 | PurePaste 原生最优解 | 是否有剩余注意点 |
| --- | --- | --- | --- |
| **同步归属** | B 收藏 A 的文件后，C 找 B 拉文件报源设备不可达（`1.1.254`） | `content_device_id` 与 `updated_by_device_id` 物理分离；Blob 供源按原始设备 + LAN 副本多源解析 | 无，已结构性根除 |
| **通道阻塞** | 大文件或历史回补卡死当前复制文本（`1.1.233` / `1.1.244`） | 三通道物理隔离：实时 + ≤ 512 KiB 小图内联 / 历史回补 / 独立 4 MiB 分块 Blob 池 | 无，已结构性根除 |
| **队列卡死** | 单条超长文本超帧上限堵死后续全部同步（`1.1.239`） | 入队前预拦截超帧条目，仅标单条失败，允许缩短后恢复，不阻塞 Outbox | 无 |
| **状态错乱** | LAN 误确认 Cloud、状态页轮询泄漏内存（`1.1.237` / `1.1.245` / `e3f771f5`） | `sync_item_facts` 拆分 `lan_acked_peers` 与 `hub_acked_seq`；事件驱动零轮询；WS 握手直返 `latest_seq` | 无 |
| **局域网与热点** | 重启换端口、旧拨号超时误标离线、虚拟网卡干扰、Android 热点失联（`1.1.241` / `1.1.247` / `1.1.258`） | `device_id` 稳定派生端口 + 入站取消旧拨号 + 物理网卡白名单过滤 + Android `WIFI_AP_STATE_CHANGED` 延迟复查 | **Windows 端 mDNS 需严格过滤 WSL/Hyper-V/VPN 虚拟网卡** |
| **大文件传输** | 慢网触发整文件超时、重传进度跳变、大文件 Header 过长（`1.1.239`） | 单 4 MiB 分块 30s 活跃超时 + `(sync_key, transfer_id)` 归属绑定 + `HEAD` 范围压缩头 + LAN 4 路/公网 2 路 + Zstd 压缩 | 无 |
| **图片死循环** | 跨端 PNG/DIB/Bitmap 重编码导致哈希变化，RustDesk 双同步打架（`477a8e6f`） | 系统序列号 + 私有 Marker 0ms 拦截 + 5 秒窗口 64-bit `dHash` 兜底 | 无 |
| **macOS 面板** | 全屏弹窗闪烁、抢焦点粘贴失败、WebView 冷启动卡顿、休眠假死（`00310ff7` / `7bb8d672` / `a3bd083e`） | 纯原生 `NSPanel` + macOS 26 Liquid Glass，彻底消灭 WebView 冷启动卡顿与假死 | **Liquid Glass 仅用于顶栏/浮层，禁止直接套在滚动卡片本体** |
| **Windows 焦点** | 无焦点窗搜索输入困难、`Alt` 激活原应用菜单栏、截图锁剪贴板（`4d6425d6` / `00343e5c` / `303c2ad0`） | 平时 `WS_EX_NOACTIVATE`；**搜索态记下 `foregroundHWND` 临时激活以完整支持中文 IME**，粘贴前切回原窗再 `SendInput`；`Alt` 钩子抑制；读剪贴板短重试 | 完美解决原版中文 IME 痛点 |
| **Android 后台** | 后台剪贴板限制、冷启动分享大文件误删、APK 跳转目录、两套 UI 分裂（`522b8c1e` / `1.1.239` / `1.1.254`） | Android 15+ 前台服务保活 + 分享导入保护锁 + `FileProvider` 直装 APK + **主页与悬浮窗共用同一套 Compose 卡片** | **Android 15+ 仍需依赖悬浮窗/手势/分享入口采集，不可静默后台读剪贴板** |
| **更新与 CI** | 单端构建失败阻塞全部更新、Rust 编译慢且缓存膨胀（`1.1.251` / `1.1.253`） | 按目录 `server/` `macos/` `windows/` `android/` 独立触发 CI + 分平台独立更新清单 + 自动下载唤起系统打开 | 无，彻底告别三端陪跑 |

---

## 5. 分阶段开发路线（逐端闭环）

1. **Phase 0：契约与测试向量冻结**
   - 定稿 `spec/schema.sql`、`spec/sync-protocol.md`、`spec/test-vectors.json`。
2. **Phase 1：Go Hub 服务端（`server/`）**
   - 实现 `hub_token` 鉴权、WebSocket 实时推送（握手带 `latest_seq`）、游标增量拉取、4 MiB 分块密文 Blob 存储（含范围断点续传与秒传）、磁盘配额 LRU 清理、`--dev` 本地联调模式与多架构 Docker CI。
3. **Phase 2：macOS 纯原生端（`macos/`，macOS 26+）**
   - 跑通横向 Dock `NSPanel`（Liquid Glass）、三层防回环剪贴板引擎、`trigram` FTS5、来源应用图标与分组、富文本预览、复制音效、LAN + Go Hub 双向大文件同步。
4. **Phase 3：Android 纯原生端（`android/`，Android 15+）**
   - 搭建共享 Compose 卡片体系（主页 + 原生悬浮窗合一）、Room + OkHttp 同步引擎、热点/分享监听、ML Kit 扫码与 APK 直装，完成 **macOS ↔ Android** 完整真机闭环。
5. **Phase 4：Windows 纯原生端（`windows/`，Windows 10/11 .NET 10 LTS）+ 发布 CI**
   - 照定型交互与协议落地 WPF 客户端，配齐四条按路径独立触发的 CI 发布流水线与分平台更新清单。
