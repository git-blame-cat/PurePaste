# PurePaste

面向 **macOS、Windows、Android** 的三端纯原生、本地优先剪贴板管理器，配套轻量自建 **Go Hub**，支持纯局域网高速直连与跨公网端到端加密同步（Protocol Suite v3）。

## 核心特性

- **三端纯原生体验**：零 WebView、零 Rust、零 Node、零自研 C/JNI；桌面端提供 Paste 风格横向 Dock 卡片流与快速预览，Android 端提供原生悬浮窗与主页共用卡片，全端原生跟随系统浅色 / 深色模式。
- **全格式采集与中文检索**：支持纯文本、HTML / RTF 富文本、图片、文件与目录采集；内置 SQLite FTS5 `trigram` 中文全文搜索、CSS 颜色 / 渐变实时预览、来源应用识别与主色提取、自定义分组、收藏 / 置顶 / 备注以及全套键盘快捷键。
- **隐私保护与防回环**：支持来源应用黑名单、高置信敏感密钥识别（私钥、API Token、JWT 等）与脱敏展示，默认关闭敏感内容跨端同步；内置三层防回环（兼容 RDP / RustDesk），同步密钥采用系统硬件级托管（macOS `vault.enc` / Windows DPAPI / Android Keystore）。
- **双模端到端加密同步（Protocol Suite v3）**：
  - **局域网直连（无需服务器）**：基于 mDNS + HTTPS / mTLS + SPKI Pinning，支持 1-RTT 双向同步与大文件 4 路流式分块满速直传。
  - **自建 Go Hub（可选跨公网中转）**：基于 Per-Item State + 7 字段 CRDT 同步模型，支持 WebSocket 实时通知、Blob 秒传去重、4 MiB 分块续传、只读端到端解密云端记录与配额管理，以及空间重置与密钥轮换。

## 支持平台与技术栈

| 模块 | 目录 | 技术栈 | 系统要求 |
| --- | --- | --- | --- |
| **macOS** | `macos/` | Swift 6 + SwiftUI + AppKit + SQLite FTS5 | macOS 26.0+（Apple Silicon） |
| **Windows** | `windows/` | C# + WPF（.NET 10 单文件 x64）+ SQLite FTS5 | Windows 10 (19041+) / Windows 11 |
| **Android** | `android/` | Kotlin + Jetpack Compose + Room / `sqlite-bundled` | Android 15+（`minSdk 35`，`arm64-v8a`） |
| **Go Hub** | `server/` | Go 1.27+ 单静态二进制（`CGO_ENABLED=0`）+ `modernc.org/sqlite` | Linux Docker（`amd64` / `arm64`） |

## 下载与安装

前往本仓库的 **Releases** 页面下载对应平台安装包：

- **macOS**：`.dmg` 安装包（支持固定自签证书覆盖升级保留辅助功能权限）
- **Windows**：x64 安装程序（支持开机自启、接管 `Win+V` 与管理员提权选项）
- **Android**：`arm64-v8a` `.apk`（支持应用内检查更新与系统安装器直装）

## 自建 Go Hub（可选）

若仅在局域网内使用，可跳过本节直接通过扫码或 6 位短码完成设备配对；如需跨公网同步与离线中转，可通过 Docker Compose 一键部署 `server/docker-compose.yml`：

```bash
cd server
export PUREPASTE_HUB_TOKEN="替换为你自己的高强度随机密钥"
docker compose up -d
```

常用环境变量说明（详见 [`server/docker-compose.yml`](server/docker-compose.yml)）：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PUREPASTE_HUB_TOKEN` | 必填 | 客户端连接 Hub 的鉴权 Token |
| `PUREPASTE_LISTEN_ADDR` | `:8787` | 服务监听地址 |
| `PUREPASTE_TLS_CERT_FILE` / `PUREPASTE_TLS_KEY_FILE` | 空 | 自定义证书路径；留空时自动在 `/data/tls/` 生成持久化 P-256 自签证书并打印 SPKI 指纹 |
| `PUREPASTE_ALLOW_INSECURE_HTTP` | `false` | 前置 Nginx / Caddy / Cloudflare Tunnel 终结 TLS 时设为 `true` |
| `MAX_BLOB_STORAGE_GB` | `20` | 云端大文件存储配额上限（GB） |
| `MAX_ITEMS` | `50000` | 云端同步条目上限 |
| `ENABLE_CLOUD_TTL` | `false` | 是否开启按天自动过期清理（默认关闭，仅受容量与条数配额约束） |

## 本地构建

### macOS

```bash
# 快速 Debug 打包
PUREPASTE_FAST=1 ./macos/scripts/package_macos.sh

# Release 打包（输出位于 artifacts/macos/）
./macos/scripts/package_macos.sh
```

### Windows

```powershell
# 开发运行
dotnet run --project windows/PurePaste.csproj

# 发布单文件 x64 Release
dotnet publish windows/PurePaste.csproj -c Release -r win-x64
```

### Android

```bash
cd android
./gradlew :app:assembleDebug
# 或构建 Release
./gradlew :app:assembleRelease
```

### Go Hub

```bash
cd server
CGO_ENABLED=0 go build -o purepaste-hub ./cmd/hub
```

## 目录结构

```text
PurePaste/
├── macos/          # macOS 客户端（Swift 6 / SwiftUI / AppKit）
├── windows/        # Windows 客户端（C# / WPF / .NET 10）
├── android/        # Android 客户端（Kotlin / Jetpack Compose）
├── server/         # Go Hub 同步中转服务与 Docker 配置
├── spec/           # Protocol Suite v3 协议规范、权威 SQL Schema 与跨端测试向量
├── docs/           # 总体架构设计与三端功能对齐文档
├── scripts/        # 发布与 CI 辅助脚本
└── VERSION         # 三端统一版本号
```

## 相关文档

- [总体架构设计（Protocol Suite v3 · Per-Item State）](docs/architecture.md)
- [三端功能全量对齐与 UI 约束清单](docs/feature-parity.md)
- [同步协议规范](spec/sync-protocol.md) · [数据库 Schema](spec/schema.sql)
