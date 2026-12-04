# PurePaste 同步与加密协议规范（v1）

本规范与 `spec/schema.sql`、`spec/test-vectors.json` 共同构成 `server/`（Go Hub）与 `macos/`、`windows/`、`android/` 三端客户端的**唯一契约**。

---

## 1. 密码学、密钥托管与身份模型

### 1.1 空间密钥与子密钥派生

每个同步空间由一台基准设备生成 32 字节（256-bit）随机主密钥 `group_key`。四端统一使用 **HKDF-SHA256**（salt 为固定 UTF-8 串 `"purepaste-v1"`）派生用途隔离的密钥与标识：

| 派生项 | HKDF `info` | 长度 | 用途 |
| --- | --- | --- | --- |
| `enc_key` | `"purepaste/enc/v1"` | 32 B | 所有事件负载与 Blob 分块的 **AES-256-GCM** 加密密钥 |
| `lan_auth_key` | `"purepaste/lan-auth/v1"` | 32 B | 局域网直连 HMAC-SHA256 挑战-响应认证密钥 |
| `lan_space_id` | `"purepaste/lan-space/v1"` | 16 B (hex) | 匿名空间标识，用于 mDNS TXT 广播匹配同空间设备（**严禁泄露 `group_key` 或 `hub_token`**） |

- **硬件级密钥托管**：`group_key` 与 `hub_token` 严禁明文落盘普通 JSON，统一托管于 macOS Keychain、Windows DPAPI、Android Keystore。

### 1.2 统一 AES-256-GCM 密文封包格式（支持可选 Zstd 压缩）

所有跨网络传输的业务负载（WebSocket 帧负载、HTTP JSON 体、单个 Blob 分块）统一采用以下二进制封包（JSON 场景下经 Base64URL 无填充编码）：

```text
+------------+-----------+------------------+---------------------------+----------------+
| version(1B)| flags(1B) | nonce (12B)      | ciphertext (N bytes)      | gcm_tag (16B)  |
+------------+-----------+------------------+---------------------------+----------------+
```

- `version`：固定 `0x01`。
- `flags`：位掩码；`bit 0 (0x01)` = 明文在加密前已经过 Zstd 压缩（对 > 1 KiB 的文本/HTML/RTF 及未压缩文本类文件启用；图片、ZIP、视频、APK 等已压缩 MIME 自动跳过以节省 CPU）。
- `nonce`：每次加密由 CSPRNG 生成的 12 字节随机数，严禁复用。
- `AAD`（关联认证数据，同时绑定 `flags` 防篡改）：
  - 事件封包：`UTF8("event:" + space_id + ":" + sync_key + ":" + op_type + ":" + flags)`
  - Blob 分块：`UTF8("blob:" + blob_id + ":" + chunk_index + ":" + flags)`

### 1.3 设备身份与局域网稳定端口

- `device_id`：每台设备首次初始化生成的 UUIDv4，持久化存储。
- **稳定局域网端口**：取 `SHA-256("purepaste-port:" + device_id)` 前 2 字节（大端无符号整数）对 `26001` 取模加 `23000`（映射到 `[23000, 49000]`）作为优先监听端口；仅当端口被本机占用时顺延递增并广播实际端口。

---

## 2. 配对、发现与空间切换

### 2.1 纯局域网一等支持与二维码配对

- **无 Hub 也可完整使用**：`hub_url` 与 `hub_token` 均为可选字段；不填时仅启用局域网直连（含大文件高速直传）。
- 生成二维码的一方为目标空间基准，载荷（JSON + Base64URL）：
  ```json
  {
    "v": 1,
    "space_name": "我的同步空间",
    "group_key": "<base64url 32B>",
    "hub_url": "https://hub.example.com",
    "hub_token": "<optional bearer token>",
    "lan_hint": { "device_id": "...", "ip": "192.168.x.x", "port": 28412 }
  }
  ```
- **空间冲突**：扫码设备若已属于其它空间，必须由用户显式选择「加入二维码所在空间」或「保留本机空间」；切换空间清空旧 Outbox、旧 peer 路由与游标，**保留本地剪贴板历史**。

### 2.2 局域网自动发现与 6 位短码批准

- mDNS 服务类型：`_purepaste._tcp.local.`（Windows 端实现必须过滤 WSL / Hyper-V / Docker / VPN 虚拟网卡）。
- TXT 记录仅包含：`v=1`、`sid=<lan_space_id>`、`did=<device_id>`、`name=<device_name>`、`plat=<macos|windows|android>`、`port=<actual_port>`。
- 同空间设备直接用 `lan_auth_key` 完成挑战-响应认证并刷新直连路由；跨空间申请走 `/lan/v1/pair/request`，双方核对由临时 ECDH 派生的 **6 位短码**，60 秒超时 + IP 限流，经申请端落库确认与最终 ACK 后结束连接。
- 关闭「局域网同步」开关时，立即停止 mDNS 广播、监听端口与配对审批入口。

---

## 3. 三通道同步架构与防拥塞设计

| 通道 | 承载内容 | 传输方式 | 优先级与并发 |
| --- | --- | --- | --- |
| **Lane 1：实时通道** | 新复制文本、元数据变更、≤ 512 KiB 小图内联 | WebSocket 长连接实时推送 | 最高优先级；接收端先 ACK 再写回系统剪贴板 |
| **Lane 2：历史回补通道** | 离线重连后的增量游标拉取（Backfill） | HTTP 分页 `GET /v1/events?after=<seq>&limit=100` | 中优先级，与 Lane 1 独立并发并上报回补进度 |
| **Lane 3：大文件 Blob 通道** | > 512 KiB 图片与全部文件附件 | 独立 HTTP **4 MiB 分块流式加密** | 低优先级；**局域网 4 路并发 / 公网 Go Hub 2 路并发** |

- **单帧上限预拦截**：Lane 1 单条控制帧明文上限 `1 MiB`（文本/备注 ≤ 512 KiB，小图内联 ≤ 512 KiB）；超限内容转存为 Blob 走 Lane 3 或本地预拦截标记单条失败，绝不阻塞后续 Outbox。
- **来源应用图标异步拉取**：事件仅携带 `source_app_id`、`source_app_name`、`icon_hash` 与渐变色；缺失图标走低优 `/v1/assets/app-icon/{icon_hash}` 延迟补齐。

---

## 4. 统一 Go Hub 与 LAN 直连 HTTP/WS 契约

Go Hub 与局域网对端暴露完全一致的 `/v1/*` 接口，客户端仅切换 `baseURL`：

### 4.1 认证头

- **Go Hub**：`Authorization: Bearer <hub_token>` + `X-Device-Id: <device_id>` + `X-Space-Id: <lan_space_id>`
- **LAN 直连**：`X-Device-Id` + `X-Timestamp` + `X-Lan-Signature: HMAC-SHA256(lan_auth_key, method + path + timestamp)`（±30 秒防重放窗）

### 4.2 核心端点

| 接口 | 方法 | 说明 |
| --- | --- | --- |
| `/v1/ws` | `GET (WS)` | 实时双向通道；**连接建立后服务端首帧立即下发 `{ "type": "hello", "latest_seq": N, "min_available_seq": M }`**，客户端无落后时零额外 HTTP 拉取；心跳保活（蜂窝 2–5s / Wi-Fi 15s） |
| `/v1/events` | `POST` | 批量提交加密事件（幂等去重，返回服务端单调 `seq`） |
| `/v1/events?after={seq}&limit=100` | `GET` | 按游标增量拉取事件，返回 `events[]`、`next_seq`、`has_more`、`min_available_seq` |
| `/v1/blobs/{blob_id}` | `HEAD` | 秒传与断点续传查询：`200`（已完整）或 `206` + **`X-Uploaded-Ranges: 0-15,18`**（范围压缩避免大文件撑爆 Header）或 `404` |
| `/v1/blobs/{blob_id}/chunks/{index}` | `PUT` | 上传单个 4 MiB AES-256-GCM 密文分块，附 `X-Chunk-Sha256` 校验 |
| `/v1/blobs/{blob_id}/complete` | `POST` | 校验全部分块完整并原子生效（`blob_id` 为原始明文 SHA-256） |
| `/v1/blobs/{blob_id}/chunks/{index}` | `GET` | 按块流式下载密文分块，优先 LAN 对端，失败无缝切 Go Hub |
| `/v1/assets/app-icon/{icon_hash}` | `PUT / GET` | 加密的来源应用图标 PNG 存取（上限 128 KiB） |
| `/v1/health` | `GET` | 健康检查、协议版本协商与 Hub 存储配额摘要 |

---

## 5. 状态机、冲突合并、防回环与存储治理

### 5.1 正交状态与冲突规则

- **归属分离**：`content_device_id` 首次创建后永不改写；收藏/置顶/备注/分组变更仅更新 `updated_by_device_id` 与 `meta_updated_at`，**不修改 `updated_at`**。
- **LWW 冲突合并**：同一 `sync_key` 按 `(meta_updated_at, updated_by_device_id)` 字典序较大者胜出；软删除 `deleted_at` 产生墓碑并参与合并。
- **独立确认**：LAN ACK 仅写 `lan_acked_peers`；Hub ACK 仅写 `hub_acked_seq`，两条路径严禁交叉覆盖。

### 5.2 三层防回环规则（含 RustDesk / RDP 叠加场景）

1. **第 1 层（0ms）**：写回剪贴板附带私有 Marker（`com.purepaste.origin` / `PurePasteOrigin` / `ClipDescription.extras`）并记录系统序列号，监听命中直接跳过。
2. **第 2 层（5 秒兜底）**：当外部工具（如 RustDesk / RDP / 虚拟机共享剪贴板）剥离 Marker 并重编码内容时，5 秒窗口内比对近期同步/本机记录的文本精确哈希或图片 **64-bit `dHash`（汉明距离 ≤ 2）**，命中即静默抑制，不生成重复卡片也不反向推送。

### 5.3 网络切换、大文件超时与存储配额

- **入站取消旧拨号竞态**：收到已配对设备的入站 LAN 连接后，立刻刷新 `(lan_host, lan_port)` 并取消正在等待旧端口超时的拨号任务。
- **指数退避**：Hub 离线按 `2/5/15/30/60/300` 秒退避；真实网络变化或手动重连立即重置退避。
- **大文件按块活跃超时**：禁用整文件总超时；单分块 30 秒无字节进展才判超时并仅重试该块。
- **24 小时淘汰宽限期 & Hub LRU**：客户端本地配额清理跳过 24 小时内仍有未完成 Outbox/Blob 任务的记录；Go Hub 通过 `MAX_BLOB_STORAGE_GB`、`BLOB_TTL_DAYS` 与 `MAX_EVENT_DAYS` 按 LRU 自动淘汰中转密文缓存，并用 `min_available_seq` 通知长期离线客户端安全跳过已淘汰历史。
