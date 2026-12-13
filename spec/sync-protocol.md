# PurePaste 同步与加密协议套件规范（Protocol Suite v3 · Per-Item State）

本规范与 `spec/schema.sql`、`spec/test-vectors.json` 共同构成 Go Hub 与 macOS、Windows、Android 客户端的唯一权威契约。

协议套件版本与密码学封包版本是三个正交维度，严禁混用：

- `protocol_version = 3`：决定 mDNS（`v=3`）、二维码（`protocol_version=3`）、配对 transcript、HTTP/WSS 路径（`/v3/*`、`/lan/v3/*`）、请求头（`X-PurePaste-Protocol: 3`）、Per-Item State 快照线格式与 7 字段 CRDT 状态机；本文所有网络接口只接受 `3`。
- `crypto_profile = 1`：决定 HKDF-SHA256、AES-256-GCM、Zstd 与 Blob ID 公式。为保持已冻结的密码学 profile，保留 label 中的 `/v1` 不等于协议套件 v1。
- `envelope_version = 0x01`：是 AES-GCM 二进制 envelope 首字节，只表示封包布局；不得据此判断协议套件版本。

旧协议套件 v1 与 v2 **不协商、不兼容、不静默降级**：`/v1/*`、`/v2/*`、`/lan/v1/*`、`/lan/v2/*` 仅保留稳定拒绝 shim，在认证、正文解析与解密前固定返回 HTTP `426` + `unsupported_protocol_version`；缺少或非 `3` 的 `X-PurePaste-Protocol` 头同样拒绝。

---

## 1. 身份、确定性键、密钥派生与密文封装

### 1.1 稳定身份与时间格式

- `space_id`：创建空间时由 CSPRNG 随机生成的规范小写 UUIDv4 或 UUIDv7；创建后固定，**不得**从 `group_key` 派生，也不得随密钥轮换改变。
- `key_epoch`：从 `1` 开始的正整数密钥代次，只能递增。
- `device_id`：设备首次初始化生成并持久化的规范小写 UUIDv4。
- 所有 `*_at` 文本固定使用 UTC RFC3339 毫秒格式 `YYYY-MM-DDTHH:MM:SS.sssZ`（24 字节）。毫秒时间戳整数字段（`*_ms`）使用 UTC Unix 毫秒无符号整数。

### 1.2 统一 `content_hash` 与确定性 UUIDv5 `sync_key`

固定 UUIDv5 命名空间常量：

```text
PUREPASTE_SYNC_KEY_NAMESPACE = 6f8c2a1d-9b4e-4c7a-8d3f-2e5b1a9c0d4e
```

按 RFC 4122 §4.3 计算 `UUIDv5(ns, name)`：`SHA-1(ns_16B || UTF8(name))` 取前 16 字节，置 `b[6] = (b[6] & 0x0f) | 0x50`、`b[8] = (b[8] & 0x3f) | 0x80`，格式化为规范小写连字符 UUID。

三端必须按完全一致的公式计算 `content_hash`（64 位小写 hex SHA-256）与 `sync_key`：

1. **文本 / HTML / RTF（`kind = "text"`）**：
   - `content_hash = lower_hex(SHA-256(UTF8("text:" + plain_text)))`（`plain_text` 为纯文本 `content`，不纳入 `rich_content`，保证 macOS HTML 与 Android 纯文本天然汇聚为同一张卡）；
   - `sync_key = UUIDv5(PUREPASTE_SYNC_KEY_NAMESPACE, "text:" + content_hash)`。
2. **图片（`kind = "image"`）**：
   - `content_hash = lower_hex(SHA-256(raw_image_bytes))`；
   - `sync_key = UUIDv5(PUREPASTE_SYNC_KEY_NAMESPACE, "image:" + content_hash)`。
3. **文件 / 目录（`kind = "files"`）**：
   - 单常规文件：`tree_sha256 = lower_hex(SHA-256(raw_file_bytes))`；
   - 多文件或目录：枚举全部相对条目（`/` 分隔、无首尾 `/`），按 `rel_path` 的 UTF-8 字节序严格升序排列，每条格式化为 `(is_dir ? "D" : "F") + "\t" + rel_path + "\t" + (is_dir ? "" : file_sha256_hex) + "\n"`，拼接后计算：
     `tree_sha256 = lower_hex(SHA-256(UTF8("files-tree-v3\n" + joined_lines)))`；
   - `content_hash = tree_sha256`，`sync_key = UUIDv5(PUREPASTE_SYNC_KEY_NAMESPACE, "files:" + content_hash)`。
   - **两阶段异步定型**：大文件/目录采集瞬间允许以临时 UUIDv7 快速落本地草稿（`sync_items.prep_state = 'pending_content', item_key = NULL`，< 1ms 秒出卡且不入待发队列）；后台准备线程流式算完 `tree_sha256` 后在单事务内原子升级或与同 `sync_key` 存活行合并。
4. **自定义分组（`entity_kind = "group"`）**：
   - `sync_key = group.id`（创建时生成的规范小写 UUIDv7）。
5. **同步空间元数据（`entity_kind = "space"`）**：
   - `sync_key = UUIDv5(PUREPASTE_SYNC_KEY_NAMESPACE, "space:" + space_id)`（每空间唯一确定性单例键，`space_id` 规范小写）。
6. **空间成员背书（`entity_kind = "member"`）**：
   - `sync_key = UUIDv5(PUREPASTE_SYNC_KEY_NAMESPACE, "member:" + space_id + ":" + target_device_id + ":" + approver_device_id)`（全部规范小写，且严格要求 `approver_device_id != target_device_id`，禁止自签自身，杜绝多端写同键互相覆写）。

### 1.3 空间密钥与用途隔离派生（HKDF-SHA256）

每个 `key_epoch` 拥有独立 32 字节 CSPRNG `group_key`。以规范小写 `space_id` 与无前导零十进制 `key_epoch` 构造：

```text
context  = space_id + ":" + decimal(key_epoch)
kdf_salt = SHA-256(UTF8("purepaste/kdf-salt/v1:" + space_id))

enc_key         = HKDF-SHA256(group_key, kdf_salt, UTF8("purepaste/enc/v1:" + context), 32)
lan_auth_key    = HKDF-SHA256(group_key, kdf_salt, UTF8("purepaste/lan-auth/v1:" + context), 32)
blob_id_key     = HKDF-SHA256(group_key, kdf_salt, UTF8("purepaste/blob-id/v1:" + context), 32)
item_key_secret = HKDF-SHA256(group_key, kdf_salt, UTF8("purepaste/item-key/v3:" + context), 32)
```

匿名跨端键与确定性分块 Nonce：

```text
item_key = Base64URL_NoPad(HMAC-SHA256(item_key_secret, UTF8(sync_key)))               -- 43 ASCII
blob_id  = lower_hex(HMAC-SHA256(blob_id_key, UTF8("blob-id:" + plaintext_sha256_hex))) -- 64 hex

chunk_nonce(i) = HKDF-SHA256(
  enc_key,
  salt = hex_decode(blob_id),  -- 32 raw bytes
  info = UTF8("purepaste/blob-chunk-nonce/v3:" + space_id + ":" + decimal(key_epoch) +
              ":" + blob_id + ":" + decimal(i) + ":" + decimal(chunk_count)),
  12
)
```

- **安全前提**：使用 `chunk_nonce(i)` 加密第 `i` 块前，发送端**必须**重新计算读出明文块的 SHA-256 并与 `sync_blobs.chunk_hashes_json[i]` 精确比对；若源文件在准备后被改动导致摘要不匹配，必须立即中止上传并将 `cloud_blob_policy` 标为 `blocked`，绝对禁止用同一 `chunk_nonce(i)` 加密不同明文。
- `group_key` 与 `hub_token` 严禁明文落盘普通 JSON 或 SQLite，必须使用 macOS 硬件 `IOPlatformUUID` 绑定 AES-256-GCM 密文库 `vault.enc`（`0600`）/ Windows DPAPI / Android Keystore 硬件托管。

### 1.4 统一二进制 AES-256-GCM Envelope 与 v3 AAD

v3 所有密文（条目/分组快照、Blob 分块、来源应用图标 Blob、配对引导包、LAN 密钥轮换）统一使用同一 30 字节开销的二进制布局；JSON 传输时用 Base64URL 无填充编码：

```text
+------------+-----------+------------------+---------------------------+----------------+
| version(1B)| flags(1B) | nonce (12B)      | ciphertext (N bytes)      | gcm_tag (16B)  |
+------------+-----------+------------------+---------------------------+----------------+
```

- `version = 0x01`；`flags bit0 = 1` 表示加密前经 Zstd（level 3 单线程、无字典、仅在压缩后严格变小时启用）压缩，其余保留位必须为 `0`。
- **条目/分组快照 AAD**（nonce 为每次重封随机 CSPRNG 12 字节；LF `0x0A` 分隔，末尾无 LF）：

  ```text
  UTF8("purepaste-item-aad-v3\n" +
       "3\n1\n" +
       space_id + "\n" +
       decimal(key_epoch) + "\n" +
       item_key + "\n" +
       entity_kind + "\n" +       -- "item" | "group" | "space" | "member"
       deleted_0_or_1 + "\n" +    -- "0" | "1"
       protected_0_or_1 + "\n" +  -- "0" | "1"
       decimal(envelope_version) + "\n" +
       decimal(flags))
  ```

  客户端必须在 `sync_item_payloads` 持久化 `(key_epoch, sealed_deleted, sealed_protected)`，解密永远以 `sealed_*` 重建 AAD。

- **Blob 分块 AAD**（含图片、文件、多文件 ZIP 与 `source_icon`；nonce 使用 1.3 节 `chunk_nonce(i)`）：

  ```text
  UTF8("purepaste-blob-aad-v3\n" +
       "3\n1\n" +
       space_id + "\n" +
       decimal(key_epoch) + "\n" +
       blob_id + "\n" +
       decimal(chunk_index) + "\n" +
       decimal(chunk_count) + "\n" +
       decimal(envelope_version) + "\n" +
       decimal(flags))
  ```

- **LAN 密钥轮换 AAD**（`POST /lan/v3/key-rotate`，固定 `flags = 0`）：

  ```text
  UTF8("purepaste-key-rotate-aad-v3\n" +
       "3\n1\n" +
       space_id + "\n" +
       decimal(from_key_epoch) + "\n" +
       decimal(to_key_epoch) + "\n" +
       rotation_id + "\n" +
       sender_device_id + "\n" +
       created_at + "\n" +
       decimal(envelope_version) + "\n" +
       decimal(flags))
  ```

### 1.5 TLS 身份、SPKI Pinning 与稳定端口

- 每台设备持久化 P-256 私钥及自签叶证书，配对绑定 `Base64URL_NoPad(SHA-256(SPKI DER))`。
- LAN 仅允许 **HTTPS HTTP/1.1 Keep-Alive**（TLS ≥ 1.2，支持时自动协商 TLS 1.3），彻底取消 LAN WebSocket。
- Go Hub 默认首次启动在 `<DataDir>/tls/` 生成 10 年期 P-256 自签证书并打印 SPKI 指纹与一键连接串；支持外置证书与 `PUREPASTE_ALLOW_INSECURE_HTTP=true` 反向代理模式；客户端配置 Hub 支持可选 `hub_tls_spki_sha256`（留空走系统 CA 链，填写 32 字节 Base64URL 时强制常量时间 SPKI 固定，并随配对引导包与密钥轮换自动透传）。
- 稳定 LAN 端口：`23000 + (uint16_be(SHA-256("purepaste-port:" + device_id)[0:2]) % 26001)`，范围 `[23000, 49000]`。

---

## 2. 7 字段 CRDT 合并语义与明文快照结构

### 2.1 Lamport 向量比较与时钟推进

每个字段版本为 `{ "seq": uint64, "device_id": string }`：

- `compareVersion(a, b)`：先比 `seq`（大者胜），再按 ASCII/UTF-8 字节序比 `device_id`（大者胜），全等返回 `0`。
- **时钟推进**：任意入站快照合并前，必须执行 `lamport_high_water = max(lamport_high_water, max_of_remote_versions.seq)`；本地变更分配 `(lamport_high_water + 1, local_device_id)` 并自增 `local_seq_high_water`。
- **全等平局（可交换、可结合）**：
  - `presence` 平局：墓碑（`is_present = false`）胜出；
  - `favorite` / `pinned` / `sensitive` 平局：`true` 胜出（`local || remote`）；
  - `note` / `group_ref` 平局：非 `null` 胜于 `null`，均非 `null` 时 UTF-8 字节序更大者胜出；
  - `content` 平局（在富文本优先规则之后）：UTF-8 字节序更大的 `(sub_kind ?? "", rich_content ?? "")` 胜出。

### 2.2 墓碑复活全向量重置与 HTML/纯文本无损合并

1. **墓碑复活（修复旧版带回旧收藏/旧备注缺陷）**：
   本地重新采集的内容命中 `sync_items(is_present = 0)` 时，分配一个新 `next_seq = lamport_high_water + 1`，将**全部 7 组 CRDT 向量**（`content`、`presence`、`favorite`、`pinned`、`note`、`group_ref`、`sensitive`）同步置为 `(next_seq, local_device_id)`，并将 `is_present = 1`、`is_favorite = auto_favorite_default`、`is_pinned = 0`、`note = NULL`、`group_id = NULL`、`is_sensitive = detected_sensitive`、`use_count = 0`、`created_at = now`、`updated_at = now` 显式重置。
2. **HTML/RTF 与纯文本无损可交换合并**：
   当本地与远端合并后仍存活（`is_present = true`）且 `kind = "text"`：
   - 定义 `hasRich(x) = (x.sub_kind IN ("html", "rtf") && len(x.rich_content) > 0)`；
   - 若仅一方 `hasRich` 为真，**无条件保留该方的 `(sub_kind, rich_content)`**，且合并后的 `content_version = max(local.content_version, remote.content_version)`；
   - 若双方均 `hasRich` 或均无富文本，按 `content_version` LWW 决出；
   - 其它时间与归属字段：`created_at = min(local, remote)`、`updated_at = max(local, remote)`、`use_count = max(local, remote)`、`content_device_id / content_device_name / platform / source_app` 取 `created_at` 更早方（`created_at` 相等时取字典序更小的 `content_device_id`）。
3. **保护标记 `is_protected` 推导**：
   - `entity_kind = "group"`、`"space"` 或 `"member"`：恒为 `1`（且 `history_backfill = 0`）；
   - `entity_kind = "item"`：当 `is_present = 1 && (is_pinned = 1 || is_favorite = 1)` 时为 `1`，否则为 `0`。

### 2.3 AEAD 明文快照 JSON（`payload_version = 3`）

明文 JSON 上限 **1 MiB（1,048,576 字节）**；单个正文/富文本/备注字段上限 **512 KiB（524,288 字节）**；超限条目直接切为 `sync_items.prep_state = 'failed'` 并写入 `prep_error`（双向 `CHECK` 强绑定），彻底退出待发队列。

**条目存活快照（`entity_kind = "item"`, `is_present = true`）**：

```json
{
  "payload_version": 3,
  "entity_kind": "item",
  "sync_key": "<uuidv5>",
  "is_present": true,
  "versions": {
    "content":   { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" },
    "presence":  { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" },
    "favorite":  { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" },
    "pinned":    { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" },
    "note":      { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" },
    "group_ref": { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" },
    "sensitive": { "seq": 10, "device_id": "550e8400-e29b-41d4-a716-446655440000" }
  },
  "item": {
    "kind": "text",
    "sub_kind": "html",
    "group_id": null,
    "source_app": {
      "id": "com.example.notes",
      "name": "备忘录",
      "platform": "macos",
      "icon_hash": null,
      "accent_start": "#4A90E2",
      "accent_end": "#7B61FF"
    },
    "content_device_id": "550e8400-e29b-41d4-a716-446655440000",
    "content_device_name": "MacBook",
    "updated_by_device_id": "550e8400-e29b-41d4-a716-446655440000",
    "content": "你好 PurePaste",
    "search_text": "你好 PurePaste",
    "rich_content": "<p><b>你好</b> PurePaste</p>",
    "content_hash": "<64-hex>",
    "summary": "你好 PurePaste",
    "text_char_count": 12,
    "file_types": null,
    "size_bytes": 16,
    "width": null,
    "height": null,
    "use_count": 0,
    "is_favorite": false,
    "is_pinned": false,
    "is_sensitive": false,
    "note": null,
    "platform": "macos",
    "created_at": "2026-12-05T12:00:00.000Z",
    "updated_at": "2026-12-05T12:00:00.000Z",
    "meta_updated_at": "2026-12-05T12:00:00.000Z"
  },
  "blobs": [
    {
      "blob_id": "<64-hex>",
      "role": "image",
      "optional": false,
      "plaintext_sha256": "<64-hex>",
      "plaintext_bytes": 123456,
      "ciphertext_bytes": 123486,
      "chunk_size": 4194304,
      "chunk_count": 1,
      "is_zip": false,
      "file_name": "image.png"
    }
  ]
}
```

- `source_app.id` 在 Windows 端必须规范化为去用户名/去本地绝对路径的稳定标识（如 `win:<可执行文件名小写>`），禁止泄露 `C:\Users\<name>\...`；Windows 采集 HTML 时须剥离 `CF_HTML` 头部仅存标准 HTML 片段，写回 `DataFormats.Html` 时按 UTF-8 字节偏移封装规范 `CF_HTML` 头；
- `blobs` 最多含 1 个内容 Blob（`role: "image" | "file", optional: false`）与最多 1 个可选来源图标 Blob（`role: "source_icon", optional: true`）；图片字节不再以 Base64 塞入 `envelope`，LAN 走 `sync-bundle-v3` 零 Base64 旁路、Hub 走 1-chunk Blob 秒传去重。
- **条目墓碑快照（`is_present = false`）**：保留完整 7 组 `versions`，`item = null`，`blobs = []`，外层 `deleted = true`。
- **分组快照（`entity_kind = "group"`）**：`versions` 仅含 `content` 与 `presence`；存活时携带 `group: { id, name, icon, is_hidden, sort_order, created_at, updated_at }`，墓碑时 `group = null`；外层 `protected = true`。
- **空间元数据快照（`entity_kind = "space"`）**：`versions` 仅含 `content` 与 `presence`；恒存活（`is_present = true`，外层 `deleted = false`、`protected = true`、`blobs = []`），携带 `space: { space_id, name, updated_at }`（`name` 裁空 `1..80` 字符）；按 `content` Lamport 向量 LWW 合并并更新 `sync_state.space_name`，天然复用 LAN + Hub + WSS + Epoch Cutover 链路且不计入云端条数配额或 `/v3/records`。
- **空间成员背书快照（`entity_kind = "member"`）**：`versions` 仅含 `content` 与 `presence`；恒存活（`is_present = true`，外层 `deleted = false`、`protected = true`、`blobs = []`，不计入云端条数配额或 `/v3/records`），携带 `member: SignedMemberRecord`（含 `space_id`、`key_epoch`、`device_id`、`device_name`、`platform`、`tls_spki_sha256`、`approver_device_id`、`approver_spki_der`、`signature`、`updated_at`）。
  - 签名算法：批准方使用其既有 P-256 TLS 私钥对下列规范 UTF-8 串（LF `0x0A` 分隔，无尾换行）执行 `ECDSA-P256-SHA256`（RFC 3279 ASN.1 DER），Base64URL 无填充编码为 `signature`；`approver_spki_der` 为批准方 91 字节 P-256 SPKI DER 的 Base64URL 无填充编码：
    ```text
    "purepaste-member-admission-v3\n3\n" +
    space_id_lower + "\n" +
    decimal(key_epoch) + "\n" +
    target_device_id_lower + "\n" +
    target_tls_spki_sha256 + "\n" +
    approver_device_id_lower + "\n" +
    approver_tls_spki_sha256
    ```
  - 唯一验签规则（同时适用于 `entity_kind = "member"` 入站合并、`encrypted_bootstrap.members[]` 与 `X-Member-Ticket`）：要求 `space_id == active_space_id`、`key_epoch == active_key_epoch`、`approver_device_id != device_id`、`approver_device_id` 存在于本机有效 `sync_peers` 且未处于活跃撤销态、`Base64URL_NoPad(SHA-256(approver_spki_der)) == sync_peers[approver].tls_spki_sha256`、ECDSA 验签通过、`device_id` 未处于活跃撤销态（`sync_removed_peers` 永远压制成员记录），且不得静默覆盖本地已有但 `tls_spki_sha256` 不同的记录。
  - 明文真相表对称：本地 `sync_items(entity_kind = "member")` 仅存本机为自己有效 `sync_peers` 签发的背书记录；收到他端 `member` 快照验签通过后直接写入 `sync_peers`（并由本机为新入库成员生成自身背书），绝不留存无法重封的第三方密文。
- **已配对设备名实时刷新**：三端收到 mDNS 发现、入站 `/lan/v3/sync`（`sender_device_name`）、出站 `/lan/v3/sync` 响应（可选 `peer_device_name`）及 Hub `/v3/devices` 中的最新非空 `device_name` 时，自动刷新本地 `sync_peers.device_name`。

---

## 3. 发现、配对与 Epoch Cutover 密钥轮换

### 3.1 mDNS 与二维码

- mDNS 服务类型 `_purepaste._tcp.local.`，TXT 固定包含 `v=3`、`sid=<space_id>`、`did=<device_id>`、`name`、`plat`、`port`；忽略 `v != 3` 的记录。
- 二维码载荷携带 `protocol_version: 3`、`request_id`、`device_id`、`tls_spki_sha256`、`host`、`port`、可选 `hub_url` 与可选 `hub_tls_spki_sha256`（绝不含明文 `group_key` 或 `hub_token`）。

### 3.2 P-256 ECDH + SAS 承诺/揭示（`/lan/v3/pair/*`）

接口：`POST /lan/v3/pair/{request,reveal,approve,confirm}`。算法沿用 P-256 未压缩 65 字节临时公钥 + 双端承诺/揭示 + 6 位 SAS + 持久化最小提交记录（10 分钟 pending 窗、24 小时幂等保留），所有域分离串升级为 `v3`：

```text
binding =
  "3\n" + role + "\n" + request_id + "\n" + device_id + "\n" +
  ephemeral_public_key_b64url + "\n" + nonce_b64url + "\n" + tls_spki_sha256_b64url

commitment      = SHA-256(UTF8("purepaste/pair-commit/v3") || 0x00 || UTF8(binding))
transcript_hash = SHA-256(UTF8("purepaste/pair-transcript/v3") || 0x00 ||
                          UTF8(applicant_binding) || 0x00 || UTF8(approver_binding))
pair_salt       = SHA-256(applicant_nonce || approver_nonce)
pair_key        = HKDF-SHA256(shared_secret, pair_salt,
                    UTF8("purepaste/pair/v3:" + request_id + ":" + transcript_hash_hex), 32)
sas_code        = printf("%06d", uint32_be(HMAC-SHA256(pair_key, UTF8("sas:" + transcript_hash_hex))[0:4]) % 1000000)
applicant_proof = HMAC-SHA256(pair_key, UTF8("possess:applicant:" + transcript_hash_hex))
approver_proof  = HMAC-SHA256(pair_key, UTF8("possess:approver:" + transcript_hash_hex))
confirm_proof   = HMAC-SHA256(pair_key, UTF8("confirm:" + request_id + ":" + transcript_hash_hex + ":" + ("true"|"false")))
bootstrap_aad   = UTF8("pair:3:" + request_id + ":" + transcript_hash_hex + ":bootstrap")
```

`encrypted_bootstrap` 明文包含：`space_id`、`space_name`、`key_epoch`、`group_key`、可选 `hub_url`、可选 `hub_token`、可选 **`hub_tls_spki_sha256`**、批准方设备元数据、`approver_tls_spki_sha256`，以及可选的成员互信扩展字段：`members`（批准方为当前全部未撤销成员签发的 `SignedMemberRecord[]`）、`self_ticket`（批准方为申请方签发的 `SignedMemberRecord`，申请方持久化于 `sync_state.admission_ticket`）与 `removed_devices`（当前 `sync_removed_peers` 快照）。申请方提交加入时必须区分空间归属：跨空间切换（`bootstrap.space_id != current.space_id`）清空旧 `sync_peers`、`sync_removed_peers` 及 `entity_kind IN ('space', 'member')` 后原子写入批准方、验签通过的 `bootstrap.members` 与 `removed_devices`；同空间重新配对（`bootstrap.space_id == current.space_id`）**不得清空其他有效成员与同步进度**，仅更新目标指纹并增量合并 `members` 与 `removed_devices`。任一方拒绝 SAS（申请方发 `POST /lan/v3/pair/approve` 置 `sas_confirmed = false`，或审批方本地点击拒绝）时，审批方必须统一返回 HTTP `403` + `pair_rejected` 并清理会话；审批方持久化提交重放时必须校验 `state != "aborted"`、未过期及 `applicant_proof`。重新配对曾被撤销的设备时，批准方写入 `sync_removed_peers.restored_at_ms = now_ms`（`> removed_at_ms`）并随同步恢复全空间信任。三端附近设备首次探测 SPKI 的 TLS 连接必须与正式连接共用本机客户端证书配置，避免强制 mTLS 服务端在 SAS 前握手失败。

### 3.3 密钥轮换与 Epoch Cutover（Hub-First 原子顺序）

因为 `item_key` 与 `blob_id` 均绑定 `key_epoch`，轮换密钥必须执行 **Hub-First Epoch Cutover**（杜绝“Peer 已升代次但 Hub 失败”的脑裂）：

1. 发起端先生成并持久化待执行轮换计划与新 `group_key`（同时保留旧纪元 `from_key_epoch` 的 `enc_key`/`lan_auth_key`）；
2. 已配置 Hub 时，**先调用 `POST /v3/space/cutover`**（携带 `from_key_epoch`、`to_key_epoch` 与本次轮换的 UUIDv7 `rotation_id`）：Hub 校验请求头 `X-Key-Epoch` 为 `from_key_epoch` 或 `to_key_epoch`（否则返 `409 key_epoch_mismatch`），若服务端通过 `PUREPASTE_KEY_EPOCH` 静态钉死纪元且 `to_key_epoch != configured` 则返 `409 key_epoch_pinned` 拒绝切换；若空间已处于 `to_key_epoch`，仅当 `last_rotation_id == rotation_id` 才返回 `200 already_committed`，不同 `rotation_id` 严格返回 `409 key_epoch_conflict` 杜绝并发轮换双主脑裂；通过后单事务确保空间记录就绪、清空 `key_epoch < to_key_epoch` 的 `hub_items_v3`/`hub_blobs_v3`/磁盘分块，推进 `pruned_through_seq = latest_seq`（`latest_seq` 不归零），更新 `hub_space_meta_v3.key_epoch = to_key_epoch, last_rotation_id = rotation_id`（保留 `space_reset_generation` 不归零），广播 WSS `epoch_cutover` 并主动断开旧代次 WS 连接；若 Hub 返回错误，发起端立即中止并清理未提交计划，零设备受影响；
3. Hub 成功（或纯 LAN 模式未配 Hub）后，发起端在单事务内提交新 epoch：写入新密钥槽 → 更新 `sync_state.key_epoch`（保持 `space_reset_generation` 不归零，并清空 `sync_state.admission_ticket`）→ 清空 `sync_item_targets`、`sync_target_cursors`、`sync_item_payloads`、旧墓碑（`is_present = 0`）与旧纪元 `entity_kind = 'member'` 行 → 将全部已定型存活 `sync_items` 置 `hub_rev = 0, prep_state = 'pending_state', prep_error = NULL`（保留 `pending_content` 未定型草稿且分组保持 `history_backfill = 0`）→ 按新 epoch 先写入新 `sync_blobs`、再重写 `sync_item_blobs`、最后清理旧无引用 `sync_blobs`，重算 `item_key` 并为全部未撤销 `sync_peers` 按新 `key_epoch` 重签生成 `entity_kind = 'member'` 背书重加密推云；**不得重置 `lamport_high_water` 与 `local_seq_high_water`，不得删除本地历史**；
4. 最后使用保留的旧 epoch `lan_auth_key` 签名、`enc_key(from_key_epoch)` 加密（1.4 节 AAD），向在线 LAN 对端推送 `POST /lan/v3/key-rotate`（明文携带 `space_id`、`to_key_epoch`、`group_key`、可选 `hub_url`/`hub_token`/`hub_tls_spki_sha256`、`rotated_by_device_id`）；离线对端不阻塞本次轮换，保留待补发计划并在重连或收到旧代次已配对设备敲门时自动补发；接收端持久化 `rotation_id` 幂等记录并允许 `X-Key-Epoch == from_key_epoch` 的精确重试放行（`already_committed` 幂等重放不重启引擎）。其余设备收到 `epoch_cutover` 或 `409 key_epoch_mismatch` 后进入暂停等待新代次态（停止重试旧代次 Hub、触发 LAN 发现等待新密钥推送）。

---

## 4. Go Hub v3 契约（`/v3/*`）

### 4.1 公共认证头与错误处理

- 所有 `/v3/*` 请求与响应必须携带 `X-PurePaste-Protocol: 3`（`/v3/health` 兼容反代/容器无头探针，未带协议头时仍返回 `200` + `X-PurePaste-Protocol: 3`，若显式携带非 `3` 则返回 `426`）。
- 业务接口需携带 `Authorization: Bearer <hub_token>`、`X-Device-Id`、`X-Space-Id`、`X-Key-Epoch`。
- 错误体统一为 `{"protocol_version":3,"error":{"code":"<stable_code>","message":"<Chinese>"}}`，并同时返回 `X-PurePaste-Error: <stable_code>` 响应头（便于 WS 握手失败时零歧义识别错误码）。
- **认证失败与设备撤销严格隔离**：`invalid_hub_token`、`invalid_hub_identity` 返回 HTTP **`401`**；`space_mismatch` 与 `device_revoked` 返回 HTTP **`403`**。客户端**仅当**明确识别 `code == "device_revoked"` 时才允许触发 `leave_after_removal`，严禁将 Token 输错或普通 `403` 误判为撤销。

### 4.2 服务端 4 张核心表与淘汰不变式

1. `hub_space_meta_v3(space_id PK, key_epoch, latest_seq, pruned_through_seq, space_reset_generation, latest_removed_at_ms, last_rotation_id, updated_at)`
   - `latest_removed_at_ms` 覆盖 `removed_at_ms` 与 `restored_at_ms` 双向事件，使在线端实时感知设备撤销与重新配对恢复。
2. `hub_items_v3(space_id, item_key PK, seq, entity_kind, key_epoch, hub_rev, deleted, protected, blob_ids_json, required_blob_ids_json, envelope, envelope_sha256, updated_at)`
3. `hub_devices_v3(space_id, device_id PK, device_name, platform, app_version, tls_spki_sha256, last_seen_at, removed_at_ms, restored_at_ms)`
4. `hub_blobs_v3(space_id, key_epoch, blob_id PK, status, chunk_count, ciphertext_total_bytes, manifest_sha256, created_at, last_accessed_at)` + `hub_blob_chunks_v3(space_id, key_epoch, blob_id, chunk_index PK, chunk_sha256, chunk_length)`

- **前缀安全 `pruned_through_seq` 不变式**：淘汰过期或超配额的 `hub_items_v3` 时，`pruned_through_seq` 只能推进至 **`MIN(存活 hub_items_v3.seq) - 1`**（空表时推进至 `latest_seq`），严禁越过任何存活行。
- **云端时间过期默认关闭（开关可控）**：Hub 通过 `ENABLE_CLOUD_TTL` 控制是否启用基于时间的过期淘汰，**默认 `false`（关闭）**。关闭时 `retention_days = 0`、`blob_ttl_days = 0`，云端记录与已冻结附件均不按时间过期（仅受容量/条数配额 LRU 与 24 小时未冻结上传残片清理约束）；显式开启 `ENABLE_CLOUD_TTL=true` 后按 `MAX_ITEM_DAYS` / `BLOB_TTL_DAYS` 执行时间过期淘汰。
- **90%→70% 分批滞回清理**：每次按 100 行小事务淘汰非 `protected` 行（优先淘汰旧墓碑与旧普通项），先提交 SQLite 事务再删除磁盘分块文件，避免长事务锁单连接 SQLite。
- **Blob 变更通知不变式**：`POST /v3/blobs/{id}/complete` 冻结（响应附 `latest_seq`）与 Blob TTL/LRU 淘汰均在同事务内 bump 所有引用该 `blob_id` 的存活 `hub_items_v3.seq`（**不修改 `hub_rev`**）并推送 WSS `hub_changed`。
- **权威状态覆写 vs CRDT 合并**：
  - `hub_rev`、`sync_blobs.cloud_available` 与 `latest_removed_at_ms` 属于 Hub 权威元数据而非 CRDT 字段：合并来自 Hub 的响应时直接权威覆写 `hub_rev = wire.hub_rev`（不做 `MAX`），`space_reset` 时同步清零 `sync_items.hub_rev = 0`；
  - 当 Hub 权威同步将某 Blob 的 `cloud_available` 由 `1→0`（或已确认 `complete` 的条目在云端 `available_blob_ids` 中缺失该主 Blob）时，客户端原子将关联条目 `cloud_blob_policy` 降级为 `'defer'`（防止淘汰后自动全网重传复活风暴，仅保留用户手动再次上云），远端入站项默认 `cloud_blob_policy = 'defer'`；
  - `POST /v3/sync` 响应 `has_more == false && catchup_before == null` 闭合窗口时，客户端推进 `synced_seq = window_high = max(synced_seq, latest_seq)`（避免每次自推后打断 WS 内联加速及回读自身快照）；若因并发或 LAN 收到本机 `is_present=1 && is_sensitive=1 && sync_eligible=0` 的同版本敏感墓碑回声，禁止物理删除本机敏感卡片；
  - WS 与 HTTP 对 `sync_target_cursors('hub')` 的更新必须串行互斥；除下述 4.4 节「对端序列号回退自愈」与切换 Hub 地址清游标外，严禁回退 `synced_seq`；`blob_ids` 外层列表三端统一按 `blob_id ASC` 排序。
- **可选来源图标隔离（`optional = 1`）**：`source_icon` 图标 Blob 仅做独立后台有限次数补齐，绝不参与主条目 `sync_item_targets` 状态降级、`needs_blob_pull` 复活、`remote_file_state='failed'` 标记或自动写回触发。
- **边沿触发事件纪律**：mDNS 发现与入站连接仅在状态跃迁（离线→在线、IP/端口变化）时唤醒出站同步；落库 `pending_complete_ack=1` 或合并产出 `needRepush=true` 后必须立刻发一次对应通道边沿唤醒。

### 4.3 端点一览

| 端点 | 方法 | 契约说明 |
| --- | --- | --- |
| `/v3/health` | GET | 返回 `protocol_version:3`、`crypto_profile:1`、`envelope_version:1`、`server_version`、限额与能力（含 `space_entity:true`、`member_entity:true`） |
| `/v3/sync` | POST | 双向 CAS 推送 + 三元滑动窗口倒序拉取（上限截断于 `pre_write_latest_seq`；未携带 `X-PurePaste-Capabilities: member_entity` 的旧端自动过滤 `entity_kind='member'`）+ `removed_devices` 合并 + `space_reset_generation` 校验 |
| `/v3/ws` | GET (WS) | 首帧 `hello(latest_seq, pruned_through_seq, space_reset_generation, latest_removed_at_ms)`；推送 `hub_changed(cursor_from_seq, latest_seq, pruned_through_seq, items[])`（对未声明 `member_entity` 能力的旧连接不内联 `entity_kind='member'`） / `space_reset` / `epoch_cutover`；30s Ping / 10s Pong 保活 |
| `/v3/records` | GET | `?before=<seq>&limit=30`，仅查 `entity_kind='item' AND deleted=0 ORDER BY seq DESC`，客户端只读端到端解密渲染 |
| `/v3/devices` | GET | 返回设备列表（`online` 仅由活跃 WS 推导）+ 配额统计（`used_bytes/max_bytes/item_count/max_items/blob_count/oldest_item_at/retention_days`） |
| `/v3/devices/current` | PUT | 幂等刷新本机元数据与 `tls_spki_sha256` |
| `/v3/devices/{id}` | DELETE | 逻辑撤销写 `removed_at_ms`、断开其 WS 并通知全空间；不可撤销本机（`409 current_device`） |
| `/v3/space/reset` | POST | 二次确认逃生阀：清空该空间全部 `hub_items_v3`/`hub_blobs_v3`/磁盘文件，递增 `space_reset_generation`，推进 `pruned_through_seq = latest_seq` 并推送 WSS `space_reset` |
| `/v3/space/cutover` | POST | Epoch Cutover：校验 `from_key_epoch` 与 `to_key_epoch > from_key_epoch`，清空旧 epoch 数据并广播 WSS `epoch_cutover` |
| `/v3/blobs/check` | POST | 批量检测最多 100 个 `blob_id` 的云端冻结状态，实现跨端秒传 |
| `/v3/blobs/{id}` | HEAD | `200` 已冻结 / `206` 部分已验（`X-Uploaded-Ranges: 0-15,18`）/ `404` 不存在 |
| `/v3/blobs/{id}/chunks/{i}` | PUT / GET | 上传/下载单个 4 MiB 密文分块；未冻结同索引异摘要返 `409 chunk_conflict`，已冻结返 `409 blob_frozen` |
| `/v3/blobs/{id}/complete` | POST | 校验连续块与总长、原子冻结、bump 引用项 `seq` 并广播 WSS |

### 4.4 三元滑动拉取窗口（`SyncWindowCursor`）

客户端为每个目标维护 `(synced_seq, window_high, catchup_before)`：

1. **发起拉取**：`catchup_before != null` 时传 `(after_seq = synced_seq, before_seq = catchup_before)`；否则传 `(after_seq = synced_seq, before_seq = null)`。
2. **提交响应**：
   - **对端序列号回退（游标倒挂）自愈**：若 `synced_seq > 0 && pre_write_latest_seq < synced_seq`（如 Hub 换库/重建卷，或 LAN 对端重装导致序列号重新从低位涨起），立即将游标复位为 `baseline = max(0, min(pruned_through_seq, pre_write_latest_seq))`（`synced_seq = window_high = baseline`、`catchup_before = null`），并立刻继续下一轮拉取补齐对端全量存活条目（v3 CRDT 合并天然幂等）；
   - 先用 `pruned_through_seq` 抬高底线：`synced_seq = max(synced_seq, pruned_through_seq)`；
   - 若启动新窗口（`catchup_before == null`），设 `window_high = max(synced_seq, pre_write_latest_seq)`；
   - 原子落库 `pull_items`；
   - 若 `has_more && next_before_seq != null && next_before_seq > synced_seq`：保持 `synced_seq` 与 `window_high` 不变，设 `catchup_before = next_before_seq`；
   - 否则窗口闭合：若 `window_high >= pre_write_latest_seq`（即本窗口覆盖期间无他端并发新写入，`pre_write_latest_seq..latest_seq` 仅含本次自推写入），则推进 `synced_seq = max(synced_seq, window_high, latest_seq)`；否则仅推进 `synced_seq = max(synced_seq, window_high)` 并在本轮继续拉取 `(window_high, latest_seq]`；统一设 `window_high = synced_seq`、`catchup_before = null`。
3. **WSS `hello` / `hub_changed` 内联加速与倒挂纠偏**：
   - 收到 `hello` 时，若 `synced_seq > 0 && latest_seq < synced_seq`，立即将 `hub` 游标复位为 `max(0, min(pruned_through_seq, latest_seq))` 并唤醒 HTTP 补拉；
   - 收到 `hub_changed` 后立即合并内联 `items`；若 `synced_seq > 0 && latest_seq < synced_seq`，同样复位 `hub` 游标并强制触发 `POST /v3/sync` 补拉；否则仅当 `pruned_through_seq <= synced_seq && catchup_before == null && cursor_from_seq <= synced_seq && items 非空 && max(items.seq) == latest_seq` 时直接推进 `synced_seq = window_high = latest_seq`，否则立即触发 `POST /v3/sync` 补洞。
   - **切换 Hub 地址清游标**：修改 `hub_url` 时主动将 `sync_target_cursors('hub')` 归零，避免旧服务器游标污染新 Hub。
4. **`space_reset` 响应**：收到 WSS `space_reset` 或 `POST /v3/sync` 返回 `reset_required = true` 时，客户端原子更新 `sync_state.space_reset_generation`、重置 `sync_target_cursors('hub') = (synced_seq=latest_seq, window_high=latest_seq, catchup_before=null)`、清零 `sync_blobs.cloud_available = 0`，并将既有全部 `entity_kind = 'item'` 的 `sync_item_targets('hub')` 置为 `confirmed_content='none', pushed_local_seq=sync_items.local_seq`（阻止旧剪贴板历史自动回推，允许后续新复制或手动点击上云），同时将 `entity_kind IN ('space', 'member')` 的 `hub` 目标置为待重推（`confirmed_content='none', pushed_local_seq=0`），确保清云后空间名与成员目录仍保持可恢复。

---

## 5. LAN v3 契约（5 组纯 HTTP/1.1 Keep-Alive mTLS 端点）

1. `GET /lan/v3/health`（返回 `capabilities: {"member_entity": true}` 及 `X-PurePaste-Capabilities: member_entity` 响应头）
2. `POST /lan/v3/pair/{request,reveal,approve,confirm}` & `POST /lan/v3/key-rotate`
3. `POST /lan/v3/sync`：1-RTT 双向交换，必带 `X-PurePaste-Protocol: 3`、`X-Device-Id`、`X-Space-Id`、`X-Key-Epoch`、`X-Timestamp`（Unix 秒，±30s 窗口）、`X-Lan-Signature`、`X-Lan-Port`，新端附带 `X-PurePaste-Capabilities: member_entity`（仅向声明该能力的对端推送或返回 `entity_kind = "member"`）。当发送方持有本机 `sync_state.admission_ticket` 且尚未从该对端获得成功同步响应时，附带 `X-Member-Ticket: <Base64URL_NoPad(UTF8(SignedMemberRecord JSON))>`；接收方本地无该 `sync_peers` 记录且未撤销时，校验 `X-Space-Id`、`X-Key-Epoch`、`X-Lan-Signature`、实测 `req.tlsPeerPin == ticket.tls_spki_sha256` 并执行 2.3 节唯一验签规则，通过后原子写入 `sync_peers` 并生成本机背书，在同一请求内直接完成业务同步。推送条目与拉取条目均须携带 `available_blob_ids`（仅填发送方 `local_available = 1` 的 Blob ID），接收方按真实可用性写入 `sync_item_targets.confirmed_content`（`complete` 或 `metadata`），杜绝多设备中转时假报本地持有文件。
   - 签名原文：`method + "\n" + path_and_query + "\n" + timestamp + "\n" + device_id + "\n" + space_id + "\n" + decimal(key_epoch)`，以 `lan_auth_key` 做 HMAC-SHA256 小写 hex。
   - 含 ≤ 512 KiB 小图或 `source_icon`（单批附加密文 ≤ 2 MiB）时，请求/响应使用 `Content-Type: application/vnd.purepaste.sync-bundle-v3`，二进制格式为 `[4B uint32_be json_len][UTF-8 JSON][blob_0_raw_bytes][blob_1_raw_bytes]...`（与 JSON `inline_blobs[]` 逐一对应）；无内联 Blob 时使用 `application/json`。
   - 接收严格顺序：单事务提交入站项/内联 Blob/ACK/撤销表 → 立即写回并 flush HTTP 响应（含 `acks(metadata|complete)` 与本端待推 `pull_items`）→ 再按策略执行剪贴板写回与 UI 刷新。
4. `POST /lan/v3/acks`：接收端下载大文件落盘后立即补发 `confirmed_content = "complete"` ACK；对端离线时置 `sync_item_targets.pending_complete_ack = 1`，下次建连顺带补交。
5. `HEAD /lan/v3/blobs/{blob_id}` & `GET /lan/v3/blobs/{blob_id}/chunks/{index}`：HTTP/1.1 Keep-Alive 4 路并发按块 `seek` 流式加密直供。

---

## 6. 两段纯函数卡片状态投影（四端强一致）

卡片右下角正交展示 LAN 图标与 Hub 图标，由同一套两段纯函数推导：

- **Stage 1（持久化 DB 事实）**：产出 `(status: idle|queued|metadata|complete|error, action: none|upload|download|retry)`；
- **Stage 2（内存活跃传输表覆盖）**：若该 `(sync_key, channel)` 存在活跃上传/下载任务，覆盖为 `(status: syncing, action: none)`（蓝脉动，传输中不可重复点击触发）；
- **三条硬红线**：
  1. **单条事实稳态（`ANY` 语义）**：任一未撤销 LAN peer 已确认 `complete` 且追平当前 `local_seq`（且本地必需 Blob 已就绪）时，卡片 LAN 图标即为 `complete` 绿态并保持稳定，绝不因其他设备上下线或新上线补拉历史而倒退回 `queued`；从未被任何 LAN peer 确认的条目在无在线设备时显示 `idle` 灰态，绝不假性滞留 `queued`；
  2. **远端未下载大文件保护**：远端未下载大文件在本地落盘前始终仅统计当前在线 LAN peer 持源情况，有在线持源时显示可下载蓝态（`(metadata, download)`），绝不提前变绿；
  3. **按动作可点**：仅当 `action != none` 时图标可点击，分别触发手动上传（将 `cloud_blob_policy` 设为 `requested` 或手动推云）、手动下载或清除错误重试。
- **LAN 在线判定边界**：具备系统级 mDNS 退网逐出机制的平台（macOS Bonjour `NWBrowser` / Android 15 `NsdManager`）可随系统发现与失联回调维护在线态；无系统级 mDNS 缓存逐出的平台（Windows）仅将 mDNS 发现作为候选地址线索唤醒探测，对端必须经真实 mTLS 握手（入站 `/lan/v3/*` 验签通过，或出站 `/lan/v3/health` / `/lan/v3/sync` 经 SPKI Pin + `device_id` 双校验成功）才进入在线路由表，避免休眠设备的缓存广播污染在线态。

---

## 7. 大文件流式传输、设备撤销、防回环与平台契约

- **分块直传与归档分离**：4 MiB 分块、LAN 4 路 / Hub 2 路并发、单块 30 秒活跃超时（禁用整文件总超时）；多文件/目录流式打包单 ZIP（相对路径安全校验 + ZIP64 检查 + 条目数/体积/压缩比上限与临时目录原子解压，外层禁止再 Zstd）；`sync_item_blobs.local_path` 永远指向常规文件（多文件下载保留 `received/<sync_key>/archive.zip`，解压输出至同级 `extracted/` 目录供展示与粘贴）；`clipboard_items.remote_file_state` 仅允许 `NULL / 'available' / 'failed'`（下载中严格由内存 Stage 2 投影，禁止落盘 `'downloading'`）；`sync_items.needs_blob_pull = 1` 严格表示此刻需自动拉取队列（超 `autoDownloadMaxMB` 的远端大文件入站置 `0`）；Android `external` SAF URI 校验 `S_ISREG`，不可 `seek` 自动降级单路顺序流式切块；下载遇 `404` 原子降级源 `confirmed_content='metadata'`（Hub 同步置 `sync_blobs.cloud_available=0`）并无可用源时清 `needs_blob_pull=0`。
- **敏感同步隔离**：`sync_items.sync_eligible = 0` 标记关闭敏感同步期间本地采集或转敏的条目；已同步项关闭敏感同步时切敏感发墓碑并置 `sync_eligible = 0`；后续开启敏感同步永不追溯回推 `sync_eligible = 0` 的历史敏感条目；手动点击同步统一置 `sync_eligible = 1`。
- **设备撤销 CRDT**：`sync_removed_peers` 双向随 LAN/Hub 播散；拒收来自已撤销设备的 `removed_devices` 列表防反噬；被撤销设备立即执行 `leave_after_removal`（清密钥槽与 7 张同步表、关同步开关、100% 保留本地历史与文件）。
- **三层防回环与本地淘汰边界**：新安装 `autoWriteClipboard = false`；系统序列号（macOS `changeCount`、Windows 写前采样多槽令牌、Android `persistCapture` 串行锁）+ 私有 Marker 0ms 拦截；RDP/RustDesk 剥离兜底（5 秒近因候选 + 文本精确哈希或 17×16 256-bit dHash 汉明 ≤ 8 且归一化灰度 MAE ≤ 0.02）；本地过期/配额淘汰保留 24 小时未同步宽限期且仅删 `local_state = 'managed'` 文件，并直接删除 `sync_items`（级联清理子表与无引用 `sync_blobs`），绝不残留 `is_present=1, item_id=NULL` 幽灵行。
- **v2 → v3 本地无损升级**：首次以 v3 打开既有本地库时，自动按统一 `content_hash` 合并重复历史条目、为文本/图片重算确定性 UUIDv5 `sync_key`、重建 `clipboard_items`（无 `group_id` FK）与 `clipboard_items_fts`、删除旧 v2 同步表并初始化 7 张 v3 同步表，100% 保留全部历史卡片、分组、来源应用与本地文件。
