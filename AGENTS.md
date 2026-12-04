# PurePaste AGENTS.md

> 本文件是 PurePaste 项目的**单一真相源**。所有 AI 编码工具与协作者均须遵守本规范。

PurePaste 是一款面向 **macOS + Windows + Android** 的三端纯原生、本地优先剪贴板管理器，配套极简 **Go 自建同步服务（Hub）**，支持**纯局域网直连（含大文件满速）**与**跨公网端到端加密同步**。

## 核心技术原则

- **三端纯原生，零 WebView 常驻 / 零 Rust / 零 Node**：
  - `macos/`：Swift 6 + SwiftUI + AppKit（最低 **macOS 26+**，Apple Silicon，全原生 Liquid Glass 零回退分支；`NSPanel`、GRDB SQLite FTS5、CryptoKit、`Network.framework`、Keychain）
  - `windows/`：C# + WPF（**Windows 10+ / Windows 11**，.NET 10 LTS 单文件 x64；`Microsoft.Data.Sqlite` FTS5、`AesGcm`、DPAPI、Win32 P/Invoke）
  - `android/`：Kotlin + Jetpack Compose（最低 **Android 15+ / `minSdk = 35`**, `targetSdk = 36`, `arm64-v8a`；Room SQLite FTS5、OkHttp、新版 `NsdManager`、`javax.crypto`、Android Keystore；**主页与悬浮窗共用同一套 Compose 卡片组件，零 NDK / 零 JNI**）
  - `server/`：Go 1.27+ 单静态二进制（`CGO_ENABLED=0`、`modernc.org/sqlite` + 分块密文磁盘存储、Docker 镜像 ~15–20 MB，零账号注册、`hub_token` 鉴权）
- **应用标识与数据隔离**：统一使用 `com.purepaste.app`（与旧 EcoPaste 彻底隔离、支持并存）；数据目录为 `PurePaste`（macOS / Windows）与 Docker 卷 `purepaste-sync-data`。
- **仅支持 macOS + Windows + Android**：不新增 Linux 桌面或 iOS 客户端代码与承诺（`server/` 运行于 Linux Docker）。
- **纯中文 + 跟随系统外观**：不做多语言 i18n，不做自定义主题色系统；三端直接跟随操作系统浅色/深色模式与原生材质。
- **契约先行（Spec-First）**：任何数据结构、加密格式、同步状态机与 API 变更必须先更新 `spec/`（`schema.sql`、`sync-protocol.md`、`test-vectors.json`），再同步修改 `server/` 与三端客户端。
- **功能与 UI 红线**：
  - 全部保留功能见 `docs/feature-parity.md`，一项不得遗漏；
  - 设置页可按各端原生设计语言重排版，**唤出剪贴板卡片页必须严格保持现有视觉结构与交互手感**。
- **砍掉 P2P 公网打洞，纯局域网作为一等模式**：不配 Hub 时纯局域网即可完整使用（含大文件）；配置 Hub 后无缝叠加跨公网与离线中转，两端共用同一套 4 MiB 分块密文 Blob 协议。
- **硬件级密钥托管**：`group_key` 与 `hub_token` 严禁明文落盘普通 JSON，统一使用 macOS Keychain / Windows DPAPI / Android Keystore。
- **敏感内容与密码管理器保护可配置**：保留用户开关控制（忽略密码管理器/系统敏感标记、敏感条目脱敏展示、敏感条目禁止同步）。
- **按端独立 CI**：GitHub Actions 按 `server/`、`macos/`、`windows/`、`android/` 路径独立触发构建与发布各自更新清单，避免三端陪跑。
- **AI 默认不打包运行**：除非用户明确要求，否则不在本机执行正式安装包打包、安装或启动服务。

## 架构硬约束（继承自历史 147 次实战坑点，禁止违背）

1. **字段归属隔离**：`content_device_id`（内容/文件原始归属设备）与 `updated_by_device_id`（修改收藏/置顶/备注的设备）独立存储；元数据更新不刷新 `updated_at`（`updated_at` 仅表示内容重用时间）。
2. **跨设备稳定键**：同步关联统一使用 `sync_key`，禁止用随本地路径变化的 `content_hash` 作为跨设备主键。
3. **三通道隔离**：实时文本与 ≤ 512 KiB 小截图走高优控制帧内联直达；历史回补（Backfill）与大文件 Blob 分块（局域网 4 路 / 公网 2 路）走独立低优并发队列。
4. **单条失败隔离**：超长文本/备注或异常条目在入队前拦截并仅标记该条失败，绝不堵死整条同步 Outbox 队列。
5. **正交状态推导**：本地落盘 / LAN 已送达 / Hub 已确认 / Blob 本地就绪拆为独立事实，**严禁 LAN 送达覆盖或误标 Hub 确认状态**。
6. **Outbox 持久化与零轮询**：待发同步队列持久化落 SQLite；离线按 `2/5/15/30/60/300` 秒指数退避，打开状态页只读快照不触发重连或轮询；WebSocket 握手直接返回 `latest_seq`。
7. **局域网网络与热点边界**：基于 `device_id` 派生稳定端口（冲突时回退）；收到入站连接立刻刷新对端路由并取消旧端口拨号超时竞态；Windows/macOS/Android 严格过滤虚拟/无效网卡；Android 额外监听个人热点广播并做有界延迟复查，按需短时持有 `MulticastLock`。
8. **大文件按块活跃超时与压缩**：禁用整文件总超时，按单分块 30s 活跃读写超时判死；进度绑定 `(sync_key, transfer_id)`；`HEAD` 断点查询采用范围压缩头（如 `0-15,18`）；可压缩大文本/文件加密前走轻量 Zstd。
9. **三层防回环（含 RustDesk/RDP 兜底）**：① 系统序列号（`changeCount` / `GetClipboardSequenceNumber`）+ 私有隐藏 Marker（`com.purepaste.origin` / `PurePasteOrigin` / `ClipDescription.extras`）0ms 拦截自身写回；② 外部远程桌面剥离 Marker 时，5 秒窗口 + 文本哈希 / 图片 64-bit `dHash`（汉明距离 ≤ 2）静默去重；③ 本地配额淘汰保留 24 小时未同步宽限期。
10. **中文搜索与列表性能**：FTS5 统一采用内置 `trigram` 分词器（1–2 字短中文回退 `LIKE`）；主列表查询禁止拉取完整 `content`，缩略图统一 WebP（长边 ≤ 480px）；来源应用图标异步延迟拉取。
11. **三端原生平台约束**：
    - macOS：`NSPanel` 必须 `nonactivatingPanel` + `canJoinAllSpaces` + `fullScreenAuxiliary`；Liquid Glass 仅用于顶栏/导航/浮层，禁止直接套在滚动内容卡片本体；休眠唤醒自动恢复；
    - Windows：默认 `WS_EX_NOACTIVATE` 不抢焦点，进入搜索态时记录 `foregroundHWND` 临时激活以完整支持中文 IME 输入法，粘贴前切回原窗口再 `SendInput`；`Alt` 全局快捷键抑制菜单栏激活；截图锁剪贴板短重试；
    - Android：遵循 Android 15+ 前台服务类型规范，保留悬浮窗/手势/分享菜单等成熟采集入口、分享冷启动大文件保护与 `FileProvider` APK 直装；
    - 更新：三端各自独立更新清单 JSON，自动下载安装包后直接唤起系统打开。

## 仓库目录约定

```text
PurePaste/
├── AGENTS.md                # 本文件：项目单一规范入口
├── docs/
│   ├── architecture.md      # 总体架构、数据模型、全量避坑映射与开发路线
│   └── feature-parity.md    # 全量功能对齐清单与唤出卡片页 UI 强约束
├── spec/
│   ├── schema.sql           # 三端共享权威 SQLite DDL（trigram FTS5）
│   ├── sync-protocol.md     # 加密、配对、三通道同步与分块大文件协议规范
│   └── test-vectors.json    # 跨端加解密、签名、端口派生与 LWW 测试向量
├── server/                  # Go 1.27+ 自建同步 Hub（单二进制 + Dockerfile）
├── macos/                   # macOS 26+ SwiftUI + AppKit 原生客户端
├── windows/                 # Windows 10/11 C# + WPF (.NET 10 LTS) 原生客户端
├── android/                 # Android 15+ Kotlin + Jetpack Compose 原生客户端
└── .github/workflows/       # 按端独立触发的 CI 构建与发布工作流
```
