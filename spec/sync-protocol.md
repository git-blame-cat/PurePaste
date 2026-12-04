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

### 2.3 跨空间 6 位短码 HTTP 配对契约

本节端点仅由目标设备的 LAN 服务暴露，不经过 Go Hub。由于申请设备尚未持有目标空间的 `lan_auth_key`，`/lan/v1/pair/*` **不使用** 4.1 节的 LAN 认证头，而使用本节的临时 X25519 + HMAC 证明。所有 Base64URL 字段均不带填充。

#### 2.3.1 临时密钥与比对码

1. 双方为每个 `request_id` 各生成一对临时 X25519 密钥和 16 B 随机 nonce，私钥不落盘；
2. `shared_secret = X25519(local_private_key, remote_public_key)`；
3. `pair_key = HKDF-SHA256(shared_secret, salt=SHA-256(applicant_nonce || approver_nonce), info=UTF8("purepaste/pair/v1:" + request_id), length=32)`；
4. 将 `HMAC-SHA256(pair_key, UTF8("compare:" + request_id))` 的前 4 字节按大端无符号整数取模 `1000000`，左补零为 6 位 `comparison_code`。两台设备必须各自计算并由用户核对，网络对端返回的显示值不能代替本地计算。

#### 2.3.2 创建配对申请

`POST /lan/v1/pair/request`

请求体：

```json
{
  "version": 1,
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "device_id": "550e8400-e29b-41d4-a716-446655440000",
  "device_name": "MacBook",
  "platform": "macos",
  "app_version": "1.0.0",
  "ephemeral_public_key": "<Base64URL X25519 32B>",
  "applicant_nonce": "<Base64URL 16B>",
  "replace_existing_space": true
}
```

`202 Accepted` 响应：

```json
{
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "state": "pending",
  "approver_device_id": "36ff9ed1-a794-4c76-90f4-909e884e3c3f",
  "approver_device_name": "Windows PC",
  "approver_platform": "windows",
  "approver_ephemeral_public_key": "<Base64URL X25519 32B>",
  "approver_nonce": "<Base64URL 16B>",
  "expires_at": "2026-12-05T12:01:00.000Z",
  "approval_timeout_seconds": 60,
  "poll_after_ms": 1000,
  "rate_limit": {
    "scope": "source_ip",
    "max_requests": 5,
    "window_seconds": 120,
    "min_interval_seconds": 5
  }
}
```

- 相同 `request_id` + 相同请求体的重试幂等返回原会话；同 ID 不同请求返回 `409 request_id_conflict`。
- 单一来源 IP 每 120 秒最多创建 5 个申请、两次创建至少间隔 5 秒；超限返回 `429 rate_limited` 并带整数秒 `Retry-After`。
- 申请 TTL 固定 60 秒。每个申请设备同时只允许一个未完成会话；已加入其它空间但 `replace_existing_space=false` 时返回 `409 space_replacement_not_confirmed`。
- 其它状态码：`400 invalid_request` / `unsupported_version` / `invalid_public_key`，`503 lan_pairing_disabled`。

#### 2.3.3 双端批准与加密引导包

目标设备的用户在本机 UI 选择「批准」或「拒绝」；该本机动作不暴露为无保护的远程审批接口。申请设备的用户也确认六码一致后，申请设备调用：

`POST /lan/v1/pair/approve`

```json
{
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "applicant_proof": "<Base64URL HMAC-SHA256(pair_key, 'approve:' + request_id)>"
}
```

- 目标端尚未操作时返回 `202`：

  ```json
  {
    "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
    "state": "pending",
    "expires_at": "2026-12-05T12:01:00.000Z",
    "poll_after_ms": 1000
  }
  ```

- 目标端已拒绝时返回 `403 pair_rejected`。
- 双端均批准后返回 `200`：

  ```json
  {
    "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
    "state": "approved",
    "encrypted_bootstrap": "<Base64URL AES-256-GCM envelope>",
    "confirm_timeout_seconds": 10
  }
  ```

`encrypted_bootstrap` 使用 `pair_key` 与 1.2 节相同的 `version=0x01, flags=0x00, nonce, ciphertext, tag` 封包，AAD 为 `UTF8("pair:" + request_id + ":bootstrap")`。解密后 JSON 仅包含 `space_name` / `group_key` / 可选 `hub_url` / 可选 `hub_token` / `approver_device_id` / `approver_device_name` / `approver_platform`；密钥与 Token 不得出现在明文响应、日志或普通 JSON 持久化中。

其它状态码：`400 invalid_request`，`403 invalid_proof`，`404 pair_request_not_found`，`409 invalid_pair_state`，`410 pair_request_expired`，`429 poll_rate_limited`（带 `Retry-After`）。

#### 2.3.4 申请端落库确认与最终提交

申请端验证引导包后必须暂停同步引擎。Keychain / DPAPI / Keystore 中的密钥以派生出的 `space_id` 作为稳定别名，SQLite `sync_state.space_id` 是唯一活动空间指针；不存在额外的「活动密钥槽」或跨存储补偿切换：

1. 从新 `group_key` 派生 `new_space_id`，先将 `group_key` 写入 `new_space_id` 对应的系统密钥托管别名；只有引导包携带非空 `hub_token` 时才写入该 `new_space_id` 的 Token 别名，纯 LAN 空间不创建 Token 别名。新别名不得覆盖旧 `space_id` 的任何密钥。
2. 新密钥全部写入成功后，使用**单个 SQLite 事务**原子完成：将 `sync_state.space_id` / `space_name` 切换为新空间，将 `hub_last_seq` / `hub_min_available_seq` 重置为 `0`，并清理旧空间 Outbox 与 peer 路由。事务提交前 `sync_state.space_id` 仍指向旧别名；提交后新指针引用的密钥已完整存在，队列和路由清理也与指针切换同时生效。
3. 若在 SQLite 事务提交前失败或崩溃，旧 `sync_state.space_id` 与旧队列/路由仍然有效，最多留下一个未被引用的新空间密钥别名；客户端在下次启动时可安全回收不被 `sync_state.space_id` 引用且配对会话已过期的孤立别名。SQLite 事务返回失败时应立即删除新别名并提交 `accepted=false`；即使别名删除再次失败，它也只是不可达的孤立数据，不会改变活动空间。
4. 只有该 SQLite 事务成功提交后才允许提交 `accepted=true`。目标端返回 `200 committed` 后，再安全回收不再被引用的旧空间 `group_key` / 可选 `hub_token` 别名；确认请求超时或结果未知时保留旧别名并幂等重试，不得猜测结果后提前删除。

本地切换完成后调用：

`POST /lan/v1/pair/confirm`

```json
{
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "accepted": true,
  "error": null,
  "confirm_proof": "<Base64URL HMAC-SHA256(pair_key, 'confirm:' + request_id + ':true')>"
}
```

`accepted=false` 时 proof 的最后一段改为 `:false`，`error` 只能是不含密钥的简短本地失败码。响应：

```json
{
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "state": "committed",
  "peer_device_id": "550e8400-e29b-41d4-a716-446655440000"
}
```

- `accepted=true` 且 proof 有效时，目标端才在一个事务中落库 peer 并返回 `200 committed`；`accepted=false` 清理会话并返回 `200 aborted`。
- 批准后的确认窗口为 10 秒。超时或流程结束必须清理临时私钥、`pair_key`、引导包和待处理状态。
- 相同确认请求重试幂等返回原结果；相反 `accepted` 或不同 proof 返回 `409 confirm_conflict`。其它状态码为 `400 invalid_request`、`403 invalid_proof`、`404 pair_request_not_found`、`409 pair_not_approved`、`410 confirm_expired`。

---

## 3. 三通道同步架构与防拥塞设计

| 通道 | 承载内容 | 传输方式 | 优先级与并发 |
| --- | --- | --- | --- |
| **Lane 1：实时通道** | 新复制文本、元数据变更、≤ 512 KiB 小图内联 | WebSocket 长连接实时推送 | 最高优先级；接收端先 ACK 再写回系统剪贴板 |
| **Lane 2：历史回补通道** | 离线重连后的增量游标拉取（Backfill） | HTTP 分页 `GET /v1/events?after=<seq>&limit=100` | 中优先级，与 Lane 1 独立并发并上报回补进度 |
| **Lane 3：大文件 Blob 通道** | > 512 KiB 图片与全部文件附件 | 独立 HTTP **4 MiB 分块流式加密** | 低优先级；**局域网 4 路并发 / 公网 Go Hub 2 路并发** |

- **单帧上限预拦截**：Lane 1 单条控制帧明文上限 `1 MiB`（文本/备注 ≤ 512 KiB，小图内联 ≤ 512 KiB）；超限内容转存为 Blob 走 Lane 3 或本地预拦截标记单条失败，绝不阻塞后续 Outbox。
- **来源应用图标异步拉取**：事件仅携带 `source_app_id`、`source_app_name`、`icon_hash` 与渐变色；缺失图标走低优 `/v1/assets/app-icon/{icon_hash}` 延迟补齐。

### 3.1 文本与富文本事件载荷

`upsert_item` 事件解密后的文本字段示例：

```json
{
  "sync_key": "01940000-0000-7000-8000-000000000001",
  "kind": "text",
  "sub_kind": "html",
  "content": "你好 PurePaste",
  "search_text": "你好 PurePaste",
  "rich_content": "<p><b>你好</b> PurePaste</p>"
}
```

- `sub_kind=html|rtf` 时 `rich_content` 必须是非空原始 HTML / RTF 字符串，`content` 与 `search_text` 必须是系统剪贴板同时提供的纯文本回退；其它 `sub_kind` / `kind` 的 `rich_content` 必须为 `null` 或省略。
- `rich_content` 仅存在于 AES-GCM 事件密文内，Hub 不解密、不索引。列表搜索与纯文本粘贴不得从原始富文本临时提取。
- 是否压缩及 Lane 1 明文上限必须按 `content + search_text + rich_content + note` 的 UTF-8 总字节数计算，不得只计算纯文本回退。

---

## 4. 统一 Go Hub 与 LAN 直连 HTTP/WS 契约

Go Hub 与局域网对端暴露一致的同步数据 `/v1/*` 接口，客户端仅切换 `baseURL`。`/lan/v1/pair/*` 是未配对设备专用的 LAN-only 接口；4.3–4.4 的设备/云端记录管理是 Hub-only 接口。

### 4.1 认证头

- **Go Hub**：`Authorization: Bearer <hub_token>` + `X-Device-Id: <device_id>` + `X-Space-Id: <lan_space_id>`
- **LAN 直连**：`X-Device-Id` + `X-Timestamp` + `X-Lan-Signature: HMAC-SHA256(lan_auth_key, method + path + timestamp)`（±30 秒防重放窗）
- 除特别说明的 `204 No Content` 外，错误统一返回 `{"error":{"code":"<stable_code>","message":"<Chinese message>"}}`；客户端仅依赖 `code` 分支逻辑。

### 4.2 核心端点

| 接口 | 方法 | 说明 |
| --- | --- | --- |
| `/v1/ws` | `GET (WS)` | 实时双向通道；**连接建立后服务端首帧立即下发 `{ "type": "hello", "latest_seq": N, "min_available_seq": M }`**，客户端无落后时零额外 HTTP 拉取；心跳保活（蜂窝 2–5s / Wi-Fi 15s） |
| `/v1/events` | `POST` | 批量提交加密事件（幂等去重，返回服务端单调 `seq`） |
| `/v1/events?after={seq}&limit=100` | `GET` | 按游标增量拉取事件，返回 `events[]`、`next_seq`、`has_more`、`min_available_seq` |
| `/v1/devices/current` | `PUT` | Hub-only：幂等注册/刷新当前认证设备的展示元数据 |
| `/v1/devices` | `GET` | Hub-only：列出已见设备、在线状态与配额摘要 |
| `/v1/devices/{device_id}` | `DELETE` | Hub-only：逻辑撤销指定设备 |
| `/v1/events/records?before={seq}&limit=30` | `GET` | Hub-only：云端记录管理分页，不推进同步游标 |
| `/v1/events/{seq}` | `DELETE` | Hub-only：删除单条中转事件，不产生本地删除墓碑 |
| `/v1/events/clear` | `POST` | Hub-only：以 `through_seq` 为并发边界清空云端中转副本 |
| `/v1/blobs/{blob_id}` | `HEAD` | 秒传与断点续传查询：`200`（已完整）或 `206` + **`X-Uploaded-Ranges: 0-15,18`**（范围压缩避免大文件撑爆 Header）或 `404` |
| `/v1/blobs/{blob_id}/chunks/{index}` | `PUT` | 上传单个 4 MiB AES-256-GCM 密文分块，附 `X-Chunk-Sha256` 校验 |
| `/v1/blobs/{blob_id}/complete` | `POST` | 校验全部分块完整并原子生效（`blob_id` 为原始明文 SHA-256） |
| `/v1/blobs/{blob_id}/chunks/{index}` | `GET` | 按块流式下载密文分块，优先 LAN 对端，失败无缝切 Go Hub |
| `/v1/assets/app-icon/{icon_hash}` | `PUT / GET` | 加密的来源应用图标 PNG 存取（上限 128 KiB） |
| `/v1/health` | `GET` | 健康检查、协议版本协商与 Hub 存储配额摘要 |

### 4.3 Go Hub 云端设备管理

`PUT /v1/devices/current` 使用 4.1 节的 Hub 认证头，以 `X-Device-Id` 作为唯一键，客户端在 Hub 启用/配置变更后调用。请求体：

```json
{
  "device_name": "MacBook",
  "platform": "macos",
  "app_version": "1.0.0"
}
```

相同内容的重试与重复注册均幂等返回 `200`；展示元数据变化时原子更新同一设备记录：

```json
{
  "device_id": "550e8400-e29b-41d4-a716-446655440000",
  "device_name": "MacBook",
  "platform": "macos",
  "app_version": "1.0.0",
  "last_seen_at": "2026-12-05T12:00:00.000Z"
}
```

- `device_name` 去除首尾空白后必须为 `1..80` 个 Unicode 字符，`platform` 必须是 `macos|windows|android`，`app_version` 必须为 `1..32` 个可打印 ASCII 字符；违反时返回 `400 invalid_device_metadata`。
- Token / `X-Space-Id` 无效或 `X-Device-Id` 已撤销时分别返回 `403 unauthorized` / `403 space_mismatch` / `403 device_revoked`，不创建或更新记录。
- Hub 的每个成功认证 HTTP 请求和 WebSocket 帧均刷新对应设备的 `last_seen_at`（服务端可合并频繁持久化，但对外时间不得倒退）；`online` 仅由该 `device_id` 是否存在已认证的活跃 WebSocket 连接推导，不由 `last_seen_at` 阈值猜测。

`GET /v1/devices` 成功返回 `200`：

```json
{
  "devices": [
    {
      "device_id": "550e8400-e29b-41d4-a716-446655440000",
      "device_name": "MacBook",
      "platform": "macos",
      "app_version": "1.0.0",
      "online": true,
      "current": true,
      "last_seen_at": "2026-12-05T12:00:00.000Z"
    }
  ],
  "hub_status": {
    "used_bytes": 1048576,
    "max_bytes": 10737418240,
    "event_count": 245,
    "blob_count": 12,
    "oldest_event_at": "2026-11-05T12:00:00.000Z",
    "retention_days": 30
  }
}
```

`DELETE /v1/devices/{device_id}` 规则：

- 撤销成功或相同 `device_id` 已撤销均返回 `204`；目标不存在返回 `404 device_not_found`。
- 不允许删除当前 `X-Device-Id`，返回 `409 current_device`。成功后 Hub 持久化 `device_id` 撤销墓碑、关闭该设备的 WebSocket，后续相同 ID 的请求返回 `403 device_revoked`；恢复必须重新走 LAN 配对审批。
- 当前 v1 只有空间共享 `hub_token`，因此这是按 `device_id` 的**逻辑撤销**，不是密码学设备身份吊销；持有 Token 的恶意客户端仍可伪造新 UUID。v1 不因此隐式引入每设备证书或新身份体系。

### 4.4 Go Hub 云端记录管理

管理查询与 Lane 2 增量拉取严格分离：`GET /v1/events/records?before={seq}&limit={limit}` 按 `seq` 倒序返回，`limit` 默认 30、范围 `1..100`，`before` 省略时从当前 `latest_seq + 1` 开始。打开、翻页或刷新云端记录页都**不得**修改 `sync_state.hub_last_seq`。

`200` 响应：

```json
{
  "records": [
    {
      "seq": 123,
      "sync_key": "01940000-0000-7000-8000-000000000001",
      "op_type": "upsert_item",
      "device_id": "550e8400-e29b-41d4-a716-446655440000",
      "envelope": "<Base64URL AES-256-GCM envelope>",
      "created_at": "2026-12-05T12:00:00.000Z"
    }
  ],
  "next_before_seq": 100,
  "has_more": true,
  "total": 245
}
```

Hub 不解密 `envelope`，管理页的文本/图片预览由客户端解密生成。

`DELETE /v1/events/{seq}` 成功返回 `204`，不存在返回 `404 event_not_found`。该操作只删除 Hub 中转密文，不广播 `delete_item`、不删除任何客户端本地历史；`seq` 永不复用，增量拉取必须允许跳号。因 Blob 引用位于 E2E 密文内，单条删除不猜测或立即删除 Blob，由 TTL / LRU 回收。

清空云端中转副本前，客户端先获取当前 `latest_seq`，再调用 `POST /v1/events/clear`：

```json
{
  "through_seq": 1234,
  "confirm_space_id": "66c16fe8f6629ff190786dd4c9fb8c65",
  "delete_blobs": true
}
```

服务端以空间级事务校验 `confirm_space_id`，且 `through_seq` 必须等于事务开始时的 `latest_seq`；不匹配分别返回 `409 space_confirmation_mismatch` / `409 events_advanced`，防止误删用户确认后新到达的事件。成功返回 `200`：

```json
{
  "deleted_events": 245,
  "deleted_blobs": 12,
  "cleared_through_seq": 1234,
  "latest_seq": 1234,
  "min_available_seq": 1235
}
```

- `delete_blobs=false` 只删事件；`true` 在同一空间级排他操作中删除当前 Blob 中转缓存。
- 清空后所有在线客户端收到 `{"type":"records_cleared","cleared_through_seq":1234,"min_available_seq":1235}` 控制帧，将 `hub_last_seq` 至少推进到 `cleared_through_seq`，但不删除本地历史。

---

## 5. 状态机、冲突合并、防回环与存储治理

### 5.1 正交状态与冲突规则

- **归属分离**：`content_device_id` 首次创建后永不改写；收藏/置顶/备注/分组变更仅更新 `updated_by_device_id` 与 `meta_updated_at`，**不修改 `updated_at`**。
- **LWW 冲突合并**：同一 `sync_key` 先按 `(meta_updated_at, updated_by_device_id)` 字典序较大者胜出。软删除必须同时写入 `deleted_at = meta_updated_at` 与删除设备的 `updated_by_device_id`；当两个比较字段完全相同时墓碑胜出，保证合并的交换律且不意外复活已删除条目。
- **独立确认**：LAN ACK 仅写 `lan_acked_peers`；Hub ACK 仅写 `hub_acked_seq`，两条路径严禁交叉覆盖。

### 5.2 三层防回环规则（含 RustDesk / RDP 叠加场景）

1. **第 1 层（0ms）**：写回剪贴板附带私有 Marker（`com.purepaste.origin` / `PurePasteOrigin` / `ClipDescription.extras`）并记录系统序列号，监听命中直接跳过。
2. **第 2 层（5 秒兜底）**：当外部工具（如 RustDesk / RDP / 虚拟机共享剪贴板）剥离 Marker 并重编码内容时，5 秒窗口内比对近期同步/本机记录的文本精确哈希或图片 **64-bit `dHash`（汉明距离 ≤ 2）**，命中即静默抑制，不生成重复卡片也不反向推送。

### 5.3 网络切换、大文件超时与存储配额

- **入站取消旧拨号竞态**：收到已配对设备的入站 LAN 连接后，立刻刷新 `(lan_host, lan_port)` 并取消正在等待旧端口超时的拨号任务。
- **指数退避**：Hub 离线按 `2/5/15/30/60/300` 秒退避；真实网络变化或手动重连立即重置退避。
- **大文件按块活跃超时**：禁用整文件总超时；单分块 30 秒无字节进展才判超时并仅重试该块。
- **24 小时淘汰宽限期 & Hub LRU**：客户端本地配额清理跳过 24 小时内仍有未完成 Outbox/Blob 任务的记录；Go Hub 通过 `MAX_BLOB_STORAGE_GB`、`BLOB_TTL_DAYS` 与 `MAX_EVENT_DAYS` 按 LRU 自动淘汰中转密文缓存，并用 `min_available_seq` 通知长期离线客户端安全跳过已淘汰历史。
