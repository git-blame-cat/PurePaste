# PurePaste 同步与加密协议套件规范（Protocol Suite v2）

本规范与 `spec/schema.sql`、`spec/test-vectors.json` 共同构成 Go Hub 与 macOS、Windows、Android 客户端的唯一契约。

协议套件版本与密码学封包版本是两个独立维度：

- `protocol_version = 2`：决定 mDNS/二维码、配对 transcript、HTTP/WSS 路径、请求头、事件线格式、ACK 与状态机；本文所有网络接口只接受 2。
- `crypto_profile = 1`：决定 HKDF label、AES-256-GCM、Zstd 与 Blob ID 公式。为保持已冻结的密码学 profile，label 中的 `/v1` 不等于协议套件 v1。
- `envelope_version = 0x01`：是 AES-GCM 二进制 envelope 首字节，只表示封包布局；不得据此判断协议套件版本。

旧协议套件 v1 **不协商、不兼容、不静默降级**：v1 没有业务处理路由，仅保留稳定 426 拒绝 shim；缺少/不匹配 v2 标识时在解析业务正文或尝试解密前拒绝，不能靠 GCM 解密失败猜版本。

---

## 1. 身份、时间、密钥与密文

### 1.1 稳定身份与时间格式

- `space_id`：创建空间时由 CSPRNG 随机生成的 UUIDv4 或 UUIDv7，小写连字符规范格式；创建后固定，**不得**从 `group_key` 派生，也不得随密钥轮换改变。
- `key_epoch`：从 `1` 开始的正整数密钥代次，只能递增。事件、Outbox、Blob、配对引导包和密钥托管别名都必须携带它。
- `device_id`：设备首次初始化生成并持久化的 UUIDv4。
- `event_id`：每次业务操作生成的 UUIDv7。新建卡片的本地 `id` 与 `sync_key` 使用同一个 UUIDv7；历史 UUID 原样保留。
- 所有协议与数据库 `*_at` 字段固定使用 UTC RFC3339 毫秒格式 `YYYY-MM-DDTHH:MM:SS.sssZ`。不接受省略毫秒、超过三位小数或时区偏移的等价写法。

### 1.2 空间密钥与用途隔离派生

每个 epoch 有独立的 32 字节 CSPRNG `group_key`。以规范小写 `space_id` 和十进制无前导零 `key_epoch` 构造：

```text
context  = space_id + ":" + decimal(key_epoch)
kdf_salt = SHA-256(UTF8("purepaste/kdf-salt/v1:" + space_id))

enc_key      = HKDF-SHA256(group_key, kdf_salt,
                  UTF8("purepaste/enc/v1:" + context), 32)
lan_auth_key = HKDF-SHA256(group_key, kdf_salt,
                  UTF8("purepaste/lan-auth/v1:" + context), 32)
blob_id_key  = HKDF-SHA256(group_key, kdf_salt,
                  UTF8("purepaste/blob-id/v1:" + context), 32)
```

- HKDF 按 RFC 5869 执行 Extract + Expand；三个输出不可互换。
- `group_key`、各 epoch 的派生密钥与 `hub_token` 只存 macOS Keychain、Windows DPAPI、Android Keystore 保护的密钥槽。普通 JSON/SQLite 只能存 `space_id`、`key_epoch` 和非秘密状态。
- 密钥槽别名至少绑定 `space_id + key_epoch + purpose`，不能只用空间名或当前活动指针。

### 1.3 AES-256-GCM 封包与 AAD

业务负载统一使用下列封包；JSON 字段使用 Base64URL 无填充：

```text
+------------+-----------+------------------+---------------------------+----------------+
| version(1B)| flags(1B) | nonce (12B)      | ciphertext (N bytes)      | gcm_tag (16B)  |
+------------+-----------+------------------+---------------------------+----------------+
```

- envelope 首字节 `version=0x01`，对应 `envelope_version`，与 `protocol_version=2` 无关。
- `flags bit0=1` 表示加密前 Zstd 压缩。>1 KiB 的文本/HTML/RTF 与适合压缩的单文件可启用；图片、视频、APK、ZIP 以及其它已压缩格式跳过。多文件/目录临时 ZIP 的外层固定不再 Zstd。
- `nonce` 为每次加密新生成的 12 字节 CSPRNG 值；同一 `enc_key` 下不得复用。
- 事件 AAD（每项用 LF `0x0A` 分隔，末尾无 LF）：

  ```text
  UTF8("purepaste-event-aad-v2\n" +
       protocol_version + "\n" + crypto_profile + "\n" +
       space_id + "\n" + key_epoch + "\n" + event_id + "\n" +
       sync_key + "\n" + op_type + "\n" + sender_device_id + "\n" +
       sender_seq + "\n" + source_revision + "\n" + created_at + "\n" + flags)
  ```

- Blob 分块 AAD（同样以 LF 分隔）：

  ```text
  UTF8("purepaste-blob-aad-v2\n" +
       protocol_version + "\n" + crypto_profile + "\n" +
       space_id + "\n" + key_epoch + "\n" + blob_id + "\n" +
       chunk_index + "\n" + chunk_count + "\n" + flags)
  ```

- 来源应用图标固定使用当前 epoch 的 `enc_key`，禁止 Zstd。为让不持有密钥的 Hub 也能在解密前校验 epoch，图标资产使用带明文 epoch 的专用 envelope 头：

  ```text
  +------------+-----------+-----------------------+------------------+----------------------+----------------+
  | version(1B)| flags(1B) | key_epoch (4B, BE)    | nonce (12B)      | ciphertext (N bytes) | gcm_tag (16B)  |
  +------------+-----------+-----------------------+------------------+----------------------+----------------+
  ```

  `version=0x01`、`flags=0x00`，`key_epoch` 是 `1..2147483647` 的无符号大端整数，且必须等于 AAD 与请求头 `X-Key-Epoch` 中的十进制值。`key_epoch` 是明文路由头但同时进入 AAD，因此客户端解密时仍须用它重建 AAD 并完成 GCM 认证；Hub 只检查头部，不解密正文。图标 envelope 固定开销为 34 字节、总长 `34..131072` 字节。图标 AAD 为：

  ```text
  UTF8("purepaste-app-icon-aad-v2\n" +
       protocol_version + "\n" + crypto_profile + "\n" +
       space_id + "\n" + key_epoch + "\n" + icon_hash + "\n" + flags)
  ```

所有整数均用无前导零十进制。已提交封包及其 AAD 不可因收藏、置顶、备注或重试而改写。

### 1.4 设备 TLS 身份与强制 LAN 加密

- 每台设备生成并持久化 P-256 私钥及自签叶证书；证书公钥必须是该 P-256 密钥。
- LAN 只允许 **HTTPS/WSS + HTTP/1.1**。TLS 最低版本 1.2，双方支持时自动协商 TLS 1.3；不得回退 HTTP、裸 TCP 或只靠 `lan_auth_key` 的明文连接。
- 配对绑定 `Base64URL(SHA-256(SPKI DER))`。后续连接必须先通过专用 LAN 信任管理器校验已配对设备的 SPKI pin，再进行 4.1 节请求认证；不能把“任意自签证书可用”当作信任。
- macOS 使用 `SecKey + swift-certificates + NWListener(NWProtocolTLS) + SwiftNIO`；引入 Swift 包后的正式打包入口改为 `swift build`。Windows 使用 .NET 10 `CertificateRequest` 与 `Microsoft.AspNetCore.App` 内置 Kestrel。Android 使用 Keystore P-256、OkHttp SPKI Pinning 与 `SSLServerSocket` 轻量 HTTP/1.1/WS 服务端。
- 首次跨空间配对可以只在该配对会话中临时接受现场证书，但必须把现场 SPKI pin 纳入 SAS 承诺/揭示 transcript；会话未提交前不得把它提升为普通已配对信任。

### 1.5 稳定 LAN 端口

取 `SHA-256(UTF8("purepaste-port:" + device_id))` 前 2 字节（大端无符号整数）对 `26001` 取模后加 `23000`，得到 `[23000,49000]` 的首选端口。端口占用时顺延并广播实际值。

---

## 2. 发现、配对、空间切换与轮换

### 2.1 mDNS 与二维码

- Hub 完全可选；未配置 `hub_url/hub_token` 时仍启用完整 LAN 同步与大文件传输。加入其它 `space_id` 前必须让用户明确选择切换或保留本机空间；切换空间不删除本地历史。
- mDNS 服务类型为 `_purepaste._tcp.local.`。TXT 仅包含 `v=2`、`sid=<space_id>`、`did=<device_id>`、`name`、`plat`、`port`；发现端忽略 `v` 缺失或不等于 `2` 的记录，Windows 必须过滤 WSL/Hyper-V/Docker/VPN 虚拟网卡。
- 同空间设备在校验证书 pin 后用当前 `lan_auth_key` 请求认证。关闭 LAN 同步时立即停止广播、监听与配对入口。
- 二维码**不得**携带明文 `group_key` 或 `hub_token`。它必须携带整数 `protocol_version=2`、一次性 `request_id`、目标 `device_id`、目标 P-256 TLS SPKI pin、可达地址/端口和可选 Hub URL；缺失或不是 2 立即拒绝，不尝试旧流程。扫码后仍完整执行本节 P-256 ECDH + SAS 流程。二维码预置的 pin 与现场证书不一致时立即终止。

### 2.2 P-256 ECDH + SAS 承诺/揭示

配对接口是目标设备 LAN-only HTTPS 端点。所有 Base64URL 无填充；临时 P-256 公钥采用 SEC1/X9.62 未压缩 65 字节编码 `0x04 || X(32B) || Y(32B)`。

双方各生成临时 P-256 密钥和 32 字节 nonce。角色固定为 `applicant`、`approver`。对每一方定义：

```text
binding =
  decimal(protocol_version) + "\n" +
  role + "\n" +
  request_id + "\n" +
  device_id + "\n" +
  ephemeral_public_key_b64url + "\n" +
  nonce_b64url + "\n" +
  tls_spki_sha256_b64url

commitment = SHA-256(
  UTF8("purepaste/pair-commit/v2") || 0x00 || UTF8(binding)
)
```

双方先交换不含 nonce 的身份、公钥、SPKI pin 与 `commitment`，两边 commitment 都固定后才按“申请方先揭示、批准方验证后再揭示”的顺序交换 nonce。收到 nonce 后重建 binding 并验证 commitment，禁止边看对方 nonce 边更换自己的 nonce。

```text
transcript_hash = SHA-256(
  UTF8("purepaste/pair-transcript/v2") || 0x00 ||
  UTF8(applicant_binding) || 0x00 || UTF8(approver_binding)
)

shared_secret = P-256-ECDH(local_private, remote_public)
pair_salt     = SHA-256(applicant_nonce || approver_nonce)
pair_key      = HKDF-SHA256(
  shared_secret,
  pair_salt,
  UTF8("purepaste/pair/v2:" + request_id + ":" + transcript_hash_hex),
  32
)
```

SAS 为 `HMAC-SHA256(pair_key, UTF8("sas:" + transcript_hash_hex))` 的前 4 字节按大端无符号整数模 `1000000`，左补零成 6 位。两端只能展示本地计算值。

私钥持有证明：

```text
applicant_proof = HMAC-SHA256(
  pair_key, UTF8("possess:applicant:" + transcript_hash_hex))
approver_proof  = HMAC-SHA256(
  pair_key, UTF8("possess:approver:" + transcript_hash_hex))
```

双方必须验证对端 proof，并各自在本机确认 SAS 一致，之后才允许交付引导包。commitment、nonce、临时公钥、proof、confirm proof 任一验证失败都给该会话的 `verification_failures` 加一；累计 3 次立即销毁会话并对源 IP 退避。用户明确拒绝或 SAS 不一致立即终止本次会话，不继续尝试。

### 2.3 配对 HTTP 状态机

#### 2.3.1 创建申请

`POST /lan/v2/pair/request`

```json
{
  "protocol_version": 2,
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "device_id": "550e8400-e29b-41d4-a716-446655440000",
  "device_name": "MacBook",
  "platform": "macos",
  "app_version": "1.0.0",
  "ephemeral_public_key": "<Base64URL P-256 SEC1 65B>",
  "nonce_commitment": "<Base64URL SHA-256 32B>",
  "tls_spki_sha256": "<Base64URL SHA-256 32B>",
  "replace_existing_space": true
}
```

`202` 响应包含目标设备对应字段、`approver_nonce_commitment`、`expires_at`、`poll_after_ms=1000`，但不含 nonce。相同 `request_id` + 相同请求体幂等；同 ID 不同请求返回 `409 request_id_conflict`。

申请 TTL 为 60 秒；每个申请设备仅一个未完成会话。单 IP 每 120 秒最多 5 个申请、创建间隔至少 5 秒；超限返回 `429 rate_limited` 与 `Retry-After`。其它稳定错误码：`invalid_request`、`unsupported_protocol_version`、`invalid_public_key`、`space_replacement_not_confirmed`、`lan_pairing_disabled`。所有配对响应 JSON 顶层同样必带 `protocol_version: 2`。

#### 2.3.2 揭示与私钥证明

`POST /lan/v2/pair/reveal`

```json
{
  "protocol_version": 2,
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "applicant_nonce": "<Base64URL 32B>"
}
```

目标端先验证申请方 commitment，再返回 `approver_nonce` 与 `approver_proof`。申请方验证目标 commitment、计算 transcript/pair_key 并验证 proof。任何一方不得在验证前展示可确认的 SAS。

#### 2.3.3 双端批准与引导包

目标用户的批准/拒绝是本机动作，不暴露无保护远程审批接口。申请用户确认 SAS 后调用：

`POST /lan/v2/pair/approve`

```json
{
  "protocol_version": 2,
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "sas_confirmed": true,
  "applicant_proof": "<Base64URL HMAC-SHA256 32B>"
}
```

目标尚未确认时返回 `202 pending`；拒绝返回 `403 pair_rejected`。双方批准且 proof 有效后，目标端先持久化 2.3.4 的最小提交记录，再返回：

```json
{
  "protocol_version": 2,
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "state": "approved",
  "transcript_hash": "<hex SHA-256>",
  "encrypted_bootstrap": "<Base64URL AES-256-GCM envelope>",
  "commit_expires_at": "2026-12-05T12:10:00.000Z"
}
```

`encrypted_bootstrap` 使用 `pair_key`、1.3 节 `envelope_version=0x01`、`flags=0`，AAD 为 `UTF8("pair:2:" + request_id + ":" + transcript_hash_hex + ":bootstrap")`。明文仅包含：

- `space_id`、`space_name`、`key_epoch`、`group_key`；
- 可选 `hub_url`、当前 `hub_token`；
- 批准方设备元数据和 TLS SPKI pin。

这些秘密不得出现在明文响应、日志或普通持久化中。

#### 2.3.4 持久化最小提交结果

禁止“10 秒后清掉内存状态，确认稍晚即永远失败”。在返回引导包前，目标端必须持久化最小记录：

- `request_id`、`transcript_hash`、申请设备身份/平台/SPKI pin；
- 加密后的 bootstrap 原字节及其 SHA-256；
- `SHA-256(expected_confirm_true_proof)` 与 `SHA-256(expected_confirm_false_proof)`，不保存 `pair_key`；
- `pending|committed|aborted`、过期时间与最终 peer ID。

两个 expected proof 分别把末尾布尔串固定为 `:true` 与 `:false`：`HMAC-SHA256(pair_key, UTF8("confirm:" + request_id + ":" + transcript_hash_hex + ":" + accepted))`。pending 提交窗固定 10 分钟；最终结果最少保留 24 小时供幂等重试。持久化成功后可销毁临时私钥与 `pair_key`；相同 approve 通过已保存密文幂等返回。

#### 2.3.5 申请端原子切换与确认

申请端先暂停同步引擎：

1. 以 `space_id/key_epoch` 写入新的系统密钥槽；仅引导包有非空 Token 时写 Hub Token。
2. 单个 SQLite 事务切换 `sync_state.space_id/space_name/key_epoch`，把 Hub observed/applied/min 游标置 0，并清理旧空间 Outbox 与 peer 路由。**不得重置 `sender_seq_high_water`，不得删除本地历史。**
3. 事务前失败时旧空间仍有效；孤立新密钥槽可在会话过期后回收。事务提交后才发送确认。

`POST /lan/v2/pair/confirm`

```json
{
  "protocol_version": 2,
  "request_id": "2f3ad6f0-7ac8-4d8f-a5d0-91f61375250f",
  "accepted": true,
  "confirm_proof": "<Base64URL HMAC-SHA256 32B>"
}
```

目标端以常量时间比较提交 proof 的 SHA-256 与持久记录，单事务写 peer 和 `committed`，返回 `200`。相同确认幂等返回；相反结果返回 `409 confirm_conflict`。未知网络结果时申请端保留旧别名并重试，不得猜测成功后提前删旧密钥。稳定错误码包括 `invalid_proof`、`pair_request_not_found`、`pair_not_approved`、`confirm_expired`。

申请端在密钥槽或 SQLite 事务提交前失败时发送 `accepted=false`、非秘密简短错误码及对应 `:false` proof；目标端把会话原子标为 `aborted` 且不写 peer。申请端旧空间仍保持活动，相同 abort 幂等返回。

### 2.4 密钥轮换、撤销与离线设备

- 轮换生成新 `group_key`，令 `to_key_epoch > from_key_epoch`；`space_id` 不变。已配置 Hub 时同时生成并启用新 `hub_token`，旧 Token 撤销后，被撤销设备不得仅伪造新 `device_id` 继续访问。
- 新密钥和 Token 只通过已固定 SPKI、已认证且未撤销的 LAN 会话，或重新执行 2.2–2.3 配对交付；不得用旧共享 Hub 通道向所有设备广播新秘密。
- 旧 epoch 事件/Blob 可按明确保留策略只读解密；Hub 拒绝用旧 epoch 新增事件或覆盖 Blob。离线设备错过轮换窗口后必须重新配对，不能仅凭旧 `group_key` 自助恢复。
- 撤销成员、分发新密钥、切换 Hub Token 与记录轮换边界必须具备可恢复顺序；任一步失败不能产生“Hub 已拒绝所有授权设备但本地已删除新密钥”的死状态。

跨设备轮换固定使用 `POST /lan/v2/key-rotate`，**严禁走 Hub**。该请求只能在已固定对端 SPKI pin、TLS 1.2/1.3、发送设备未撤销的 LAN 会话中发送；必须按 4.1 节用当前旧 epoch 的 `lan_auth_key` 签名，且 `X-Key-Epoch == from_key_epoch`、`X-Device-Id == sender_device_id`。请求体为：

```json
{
  "protocol_version": 2,
  "crypto_profile": 1,
  "space_id": "018f0f3d-8e7a-7b2e-8c4d-6a5b4c3d2e1f",
  "from_key_epoch": 7,
  "to_key_epoch": 8,
  "sender_device_id": "550e8400-e29b-41d4-a716-446655440000",
  "rotation_id": "01940000-0000-7000-8000-000000000301",
  "created_at": "2026-12-05T12:00:02.000Z",
  "encrypted_payload": "<Base64URL 无填充 AES-256-GCM envelope>"
}
```

- `protocol_version=2`、`crypto_profile=1`；`space_id` 必须等于认证空间；`from_key_epoch` 必须是接收端当前 epoch 且等于 `X-Key-Epoch`；`to_key_epoch > from_key_epoch`。
- `sender_device_id` 必须等于 `X-Device-Id`；`rotation_id` 是规范小写 UUIDv7；`created_at` 固定为 UTC RFC3339 毫秒。
- `encrypted_payload` 是 Base64URL 无填充的 1.3 节 envelope，固定 `version=0x01`、`flags=0`，禁止 Zstd；使用 `enc_key(space_id, from_key_epoch)` 加密。AAD 为：

  ```text
  UTF8("purepaste-key-rotate-aad-v2\n" +
       protocol_version + "\n" + crypto_profile + "\n" +
       space_id + "\n" + from_key_epoch + "\n" + to_key_epoch + "\n" +
       rotation_id + "\n" + sender_device_id + "\n" + created_at + "\n" + flags)
  ```

解密明文是 JSON（字段顺序不参与语义）：

```json
{
  "space_id": "018f0f3d-8e7a-7b2e-8c4d-6a5b4c3d2e1f",
  "to_key_epoch": 8,
  "group_key": "<Base64URL 无填充 32B>",
  "hub_url": "https://hub.example.test",
  "hub_token": "<非空字符串>",
  "rotated_by_device_id": "550e8400-e29b-41d4-a716-446655440000"
}
```

`space_id/to_key_epoch` 必须等于外层字段，`group_key` 解码后必须恰为 32 字节，`rotated_by_device_id` 必须等于已认证的 `sender_device_id`。`hub_url` 为可选字符串，`null` 或省略表示不变；`hub_token` 为可选非空字符串，仅在存在且非空时轮换本地 Hub Token，空字符串非法。

接收端完成外层字段、设备身份、SPKI 信任、LAN 签名、AAD/GCM 和明文一致性校验后，必须先将新 `group_key` 写入 `space_id + to_key_epoch` 的受保护密钥槽，再用单个 SQLite 事务更新 `sync_state.key_epoch` 及必要的非秘密轮换边界。不得重置 `sender_seq_high_water`、删除历史或在事务提交前回应成功；新密钥槽写入后而事务失败时，当前旧 epoch 仍为活动状态，孤立新槽可延后回收。

成功首次提交返回 `200 {"protocol_version":2,"status":"committed","to_key_epoch":8}`；同一 `rotation_id` 的同一轮换幂等重放可返回 `status="already_committed"`。除已记录的完全相同幂等重放外，复用 `rotation_id` 但请求不同、`from_key_epoch` 已非当前旧 epoch、或当前状态与目标 epoch 冲突时返回 `409 key_epoch_conflict`。Go Hub 不实现该路由；配置了 Hub 时，运维必须配合将 Hub 配置中的 `HUB_TOKEN` 更新为新 Token。

---

## 3. 事件、三通道与严格提交顺序

### 3.1 两种独立单调序号

- `sender_seq`：每台设备独立、持久、严格递增，从 1 开始；分配与业务记录、Outbox 逻辑事件及初始路线投递同事务提交，不因空间切换、路由清理、重启或密钥轮换归零。
- Hub `seq`：Hub 对每个空间独立分配的服务端严格递增游标。其 `latest_seq` 存在独立元数据行中，事件 TTL/用户清理后仍不倒退、不复用。
- Hub 以 `(space_id, sender_device_id, sender_seq)` 幂等去重：同 `key_epoch + event_id + envelope_sha256` 是重放并返回原 seq；同 sender_seq 下任一字段不同返回 `409 sender_seq_conflict`。
- 一个业务操作只生成一个 `event_id/sender_seq` 和一份不可变 AES-GCM envelope。`sync_outbox` 保存逻辑事件，`sync_outbox_deliveries` 以 `(outbox_id, target_scope)` 分别保存 `hub` 与各 `peer:<device_id>` 的状态、退避、错误和 ACK；同一 envelope 跨路线复用，禁止为路线重试重新加密或生成新事件，也禁止把多路线状态藏进 JSON 列表。
- 接收端把 `(space_id, sender_device_id, sender_seq, key_epoch, event_id, envelope_sha256, committed_at)` 写入持久入站收据。主键命中且 `key_epoch/event_id/envelope_sha256` 全部相同才是幂等重放；任一不同都是协议冲突。并发插入碰到唯一约束时必须回读收据后按同一规则判定。suite v2 收据体积固定且不随历史、Hub 或 Blob 清理删除，避免重启或治理后失去判定依据。
- 接收端区分 `hub_observed_latest_seq`、`hub_applied_seq`、`hub_min_available_seq`。只有已验证并持久提交，或 Hub 明确以保留边界证明不可再取得的连续范围，才能推进 applied。

### 3.2 三通道

| 通道 | 内容 | 传输 | 隔离规则 |
| --- | --- | --- | --- |
| Lane 1 实时 | 新文本、元数据、≤512 KiB 小图 | WSS | 最高优先；编码、加密、ACK 都有独立容量 |
| Lane 2 回补 | Hub/LAN 增量事件 | HTTPS 分页 | 从已提交游标续拉，不被实时上界跳过 |
| Lane 3 Blob | >512 KiB 图片及文件/目录 | HTTPS 4 MiB 分块 | LAN 4 路、Hub 2 路；单块活跃超时 |

Lane 1 单事件解密后 JSON 上限 1 MiB；文本/备注各 ≤512 KiB，小图内联 ≤512 KiB。预检必须包含 `content + search_text + rich_content + note` 的 UTF-8 字节、JSON/AEAD/Base64 开销。永久超限只标该 `sync_key + source_revision` 失败，不得占据队首；内容版本变化后才重新准备。

来源图标只随事件携带 ID、名称、hash 与渐变色，缺失图标低优异步补齐，不阻塞卡片。

### 3.3 EventRecord 外层线格式

所有事件在 HTTPS/WSS/回补中复用同一个 JSON `EventRecord`。以下字段全部必填，未知字段在 suite v2 中必须忽略，但已知字段缺失、类型不符或超限必须以 `invalid_event_record` 拒绝：

| 字段 | JSON 类型 | 格式与上限 |
| --- | --- | --- |
| `protocol_version` | integer | 固定 `2` |
| `crypto_profile` | integer | 固定 `1` |
| `event_id` | string | 规范小写 UUIDv7，36 ASCII |
| `space_id` | string | 规范小写 UUIDv4/UUIDv7，36 ASCII，必须等于认证空间 |
| `key_epoch` | integer | `1..2147483647`，必须等于 envelope 使用的 epoch |
| `sender_device_id` | string | 规范小写 UUIDv4，36 ASCII，必须等于认证发送设备 |
| `sender_seq` | integer | `1..9223372036854775807`，设备命名空间内单调 |
| `sync_key` | string | 规范小写 UUID；新卡片为 UUIDv7，36 ASCII |
| `op_type` | string | `upsert_item \| update_meta \| delete_item \| upsert_group \| delete_group` |
| `source_revision` | string | 规范小写 UUIDv7，36 ASCII；标识该操作所基于/产生的内容版本 |
| `created_at` | string | UTC RFC3339 毫秒，固定 24 ASCII |
| `envelope` | string | Base64URL 无填充的完整二进制 AEAD envelope |
| `envelope_sha256` | string | 对 Base64URL 解码后的**原始 envelope 字节**做 SHA-256，64 位小写 hex |

解码后 envelope 最大 `1,048,606` 字节（1 MiB 明文上限 + 30 字节 envelope 开销），Base64URL 最大 `1,398,142` ASCII；单个 EventRecord 的紧凑 UTF-8 JSON 最大 `1,500,000` 字节。先检查外层字段、摘要和上限，再按 1.3 节 AAD 解密。除 `envelope/envelope_sha256` 外，表中所有**已定义**外层字段均进入 AAD；未知扩展字段不进入 v2 AAD 且不得影响语义。外层 metadata 不是 Hub 可改写提示。

外层只承载路由、幂等、版本和密文完整性信息。`hub_seq`、route 和 ACK 状态不属于 EventRecord：Hub 推送/回补时在包装层另加 `hub_seq`。业务内容、归属、元数据与条目时间都在 AEAD 明文中，Hub 不可见。

### 3.4 AEAD 明文业务载荷

`op_type` 决定解密后 JSON schema，顶层均含整数 `payload_version: 2`。完整 `upsert_item` 示例：

```json
{
  "payload_version": 2,
  "item": {
    "id": "01940000-0000-7000-8000-000000000001",
    "kind": "text",
    "sub_kind": "html",
    "group_id": null,
    "source_app": {
      "id": "com.example.notes",
      "name": "备忘录",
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
    "content_hash": "<64 lower-case hex>",
    "summary": "你好 PurePaste",
    "text_char_count": 12,
    "file_types": null,
    "size_bytes": 16,
    "width": null,
    "height": null,
    "blob": null,
    "use_count": 0,
    "is_favorite": false,
    "is_pinned": false,
    "is_sensitive": false,
    "note": null,
    "platform": "macos",
    "created_at": "2026-12-05T12:00:00.000Z",
    "updated_at": "2026-12-05T12:00:00.000Z",
    "meta_updated_at": "2026-12-05T12:00:00.000Z",
    "deleted_at": null
  }
}
```

- `item.id` 必须等于外层 `sync_key`；内容版本使用外层、已被 AAD 认证的 `source_revision`，不在明文重复一份可分歧字段。
- `sub_kind=html|rtf` 时 `rich_content` 必须非空，`content/search_text` 是同次剪贴板的纯文本回退；其它 kind/sub_kind 的 `rich_content` 必须为 `null`。
- `blob` 非空时包含 `blob_id/plaintext_sha256_hex/plaintext_bytes/chunk_size/chunk_count/is_zip`，只存在密文内。大文件卡片的 `content` 只含不泄露本地绝对路径的展示清单。
- `source_app.accent_start` / `accent_end` 发送端必须填写非空颜色字符串。为读取已产生的历史过渡载荷，客户端可对 `text_char_count: null`、`size_bytes: null`、`update_meta.changes.use_count`、省略的 `group.deleted_at`、无嵌套 `group` 的旧版精简 `delete_group` 以及 `source_app` 颜色值为 `null`/省略做确定、受控的向后兼容解码转换；新载荷仍必须遵守本节权威形状。
- `item.text_char_count` 是必填、非 `null` 的非负 JSON 整数。`kind=text` 时它保存采集端用于界面展示的字符计数；图片、文件等所有非文本条目固定发送 `0`。缺失、负数或 `null` 都以 `invalid_event_payload` 拒绝。
- `update_meta` 明文权威形状如下；`changes` 必须是至少含一个成员的稀疏对象，允许字段集合严格为 `is_favorite`、`is_pinned`、`is_sensitive`、`note`、`group_id`：

  ```json
  {
    "payload_version": 2,
    "updated_by_device_id": "550e8400-e29b-41d4-a716-446655440000",
    "meta_updated_at": "2026-12-05T12:00:01.000Z",
    "changes": {
      "is_sensitive": true,
      "note": null
    }
  }
  ```

  字段省略表示不修改；只有可空字段 `note/group_id` 可显式发送 `null`，表示清空该字段；非空值表示覆盖。`is_favorite/is_pinned/is_sensitive` 只接受 JSON boolean，`note` 只接受字符串或 `null`，`group_id` 只接受规范 UUID 字符串或 `null`。三端编解码器都必须保留“缺失”和“显式 null”的区别，不得用带默认值的全量对象把缺失字段解码为 `false/0/null`，并且必须接受 `is_sensitive`。`use_count` 不属于 `update_meta.changes`；内容重用通过 `upsert_item` 表达。
- `delete_group` 采用完整 group 墓碑，权威形状如下；禁止只发送零散顶层 `group_id/updated_at/deleted_at`：

  ```json
  {
    "payload_version": 2,
    "group": {
      "id": "01940000-0000-7000-8000-000000000010",
      "name": "工作",
      "icon": "#007AFF",
      "is_hidden": false,
      "sort_order": 0,
      "created_at": "2026-12-05T11:00:00.000Z",
      "updated_at": "2026-12-05T12:00:02.000Z",
      "deleted_at": "2026-12-05T12:00:02.000Z"
    },
    "deleted_at": "2026-12-05T12:00:02.000Z"
  }
  ```

  `group.id` 必须等于外层 `sync_key`；`group.deleted_at`、顶层 `deleted_at` 与 `group.updated_at` 必须相等。`upsert_group` 复用同一 `group` 结构但 `group.deleted_at` 与顶层 `deleted_at` 均为 `null`。保留完整墓碑可让尚未见过该 group 的设备稳定提交删除。
- `delete_item` 含修改者、`meta_updated_at/deleted_at`，且两时间相等。任何 op 的明文结构与 `op_type` 不匹配都返回 `invalid_event_payload`。
- 条目所有时间同样固定 RFC3339 毫秒。Hub 只持久化外层 EventRecord 和密文，不解密、不索引业务载荷。

### 3.5 EventAck 线格式

所有路线 ACK 复用以下字段；单个 ACK 紧凑 JSON 最大 4096 字节：

| 字段 | 规则 |
| --- | --- |
| `protocol_version` | 必填整数 `2` |
| `event_id`、`sender_device_id`、`sender_seq`、`sync_key`、`source_revision` | 必填，必须逐项等于原 EventRecord |
| `route` | `hub_ingest \| hub_apply \| peer_lan` |
| `status` | `committed \| already_committed`；失败使用 HTTP/WS error，不伪造 ACK |
| `committed_at` | 必填 RFC3339 毫秒时间 |
| `hub_seq` | `hub_ingest` 与 `hub_apply` 必填 int64；`peer_lan` 禁止出现 |
| `peer_device_id` | `peer_lan` 与 `hub_apply` 必填 UUID；`hub_ingest` 禁止出现 |

`hub_ingest` 只证明 Hub 已持久化 EventRecord；`hub_apply` 证明指定接收设备已提交业务变更与入站收据；`peer_lan` 证明直连 peer 已提交。三者不能互相替代。

### 3.6 接收、ACK 与系统写回

每条入站事件必须执行：

1. 验证 TLS pin、请求认证、epoch、事件 AAD/GCM、字段上限、`sender_seq` 幂等关系与业务合并规则；
2. 在单个本地事务中提交历史/墓碑、同步事实、必要 Outbox 与入站收据；只有业务变更成功时才插入收据，事务失败不留下“已处理”记录、不推进游标、不回 ACK；
3. 提交成功后发送**对应路线** ACK：发送端收到 `hub_ingest` 时只把 Hub delivery 行标为已确认并更新 `sync_item_facts.hub_acked_seq`；`peer_lan` 按单个 peer 更新 `sync_item_peer_facts.lan_acked_sender_seq`；`hub_apply` 按单个 peer 更新 `hub_applied_sender_seq/hub_applied_hub_seq`。禁止维护 JSON peer 列表，Blob 就绪仍单独确认；
4. 最后按用户策略写系统剪贴板。写回失败不得撤销已持久事件或伪造未收到状态。

固定顺序即：**验证并持久提交业务变更与入站收据 → 发对应路线 ACK → 按策略写系统剪贴板**。ACK 必须携带 `event_id`、发送设备、`sender_seq`、`sync_key`、`source_revision` 与 route，不能只按最大序号粗略确认；任一路线失败或重试不得改写逻辑事件 envelope，也不得覆盖其它路线事实。

---

## 4. HTTPS/WSS 统一契约

Go Hub 与 LAN 对端暴露相同的同步数据 `/v2/*`；`/lan/v2/pair/*` 仅用于未配对 LAN。

### 4.1 认证

- 所有 `/v2/*`、`/lan/v2/*` HTTP 请求与 WS Upgrade 都必须携带 `X-PurePaste-Protocol: 2`；所有响应也返回该头。缺失返回 HTTP `426` + `protocol_version_required`，值不为十进制 `2` 返回 `426` + `unsupported_protocol_version`。所有非空 JSON 请求与响应还必须有顶层整数 `protocol_version: 2`，头/正文不一致同样拒绝。
- 任何 `/v1/*` 或 `/lan/v1/*` 请求只进入拒绝 shim，固定返回 HTTP `426` + `unsupported_protocol_version`，不得进入认证、正文解析、解密或业务处理。WS Upgrade 在握手阶段返回 HTTP 426，不建立 WebSocket。
- Hub：上述版本头 + `Authorization: Bearer <hub_token>`、`X-Device-Id`、`X-Space-Id`、`X-Key-Epoch`。
- LAN：通过 SPKI pin 后发送上述版本头 + `X-Device-Id`、`X-Space-Id`、`X-Key-Epoch`、`X-Timestamp`、`X-Lan-Signature`。
- `X-Timestamp` 固定为当前 UTC **Unix 秒**的无前导零十进制 ASCII（例如 `1796342400`）；禁止 RFC3339、毫秒、符号和前导零。服务端解析为有符号 64 位整数并执行 ±30 秒窗口。
- LAN 签名输入精确定义为：

  ```text
  method + "\n" + path_and_query + "\n" + timestamp + "\n" +
  device_id + "\n" + space_id + "\n" + key_epoch
  ```

  使用当前 `lan_auth_key` 做 HMAC-SHA256，输出小写 hex。`path_and_query` 是 HTTP/1.1 request-target 的 origin-form 原始 ASCII（如 `/v2/events?batch=1`），服务端不得 URL 解码或重排后再验签；需要请求体的端点还必须在事件 AEAD 或分块摘要中认证正文。

除 `204` 外，错误统一为 `{"protocol_version":2,"error":{"code":"<stable_code>","message":"<Chinese message>"}}`，客户端只按 `code` 分支。

### 4.2 WS 首帧、订阅交接与上限

- 服务端在同一同步边界内完成：创建订阅 → 读取 `latest_seq/min_available_seq` 快照 → 把 `hello` 放入该连接队列首位 → 才允许后续广播入队。首帧必须是：

  ```json
  {
    "type": "hello",
    "protocol_version": 2,
    "crypto_profile": 1,
    "latest_seq": 1234,
    "min_available_seq": 1000,
    "server_time": "2026-12-05T12:00:00.000Z"
  }
  ```

- `hello.latest_seq=N` 之后的实时广播只发 seq > N；客户端并行回补 `hub_applied_seq+1..N`，实时事件可暂存但不能越过缺口推进 applied。
- 每端 WS 库的读取上限必须 **≥2 MiB**，足以容纳 1 MiB 明文加 envelope/Base64/JSON；应用仍按解密后 1 MiB 限制拒绝超限。
- 发送队列满、无法保证连续性或订阅代次失效时，服务端不得静默丢帧，必须以可识别原因关闭（建议 1013 + `resume_required`）。客户端从 `hub_applied_seq` 重新拉取。
- 心跳建议蜂窝网络 2–5 秒、Wi-Fi/LAN 15 秒；只有收到有效 hello/心跳响应才判业务会话健康。
- 在线只由已认证且完成 hello/心跳的活跃连接推导；Socket 对象存在不等于业务订阅健康。切网由连接管理器换代，附件失败不得自行关闭共享 WS。

### 4.3 事件提交、推送、回补与 ACK

#### 4.3.1 HTTP 批量提交

Hub 与 LAN 都使用 `POST /v2/events`。请求最多 100 个 EventRecord，紧凑 JSON 正文最大 8 MiB，二者先到者为限：

```json
{
  "protocol_version": 2,
  "events": [
    { "protocol_version": 2, "crypto_profile": 1, "event_id": "...", "space_id": "...", "key_epoch": 7, "sender_device_id": "...", "sender_seq": 42, "sync_key": "...", "op_type": "upsert_item", "source_revision": "...", "created_at": "2026-12-05T12:00:00.000Z", "envelope": "...", "envelope_sha256": "..." }
  ]
}
```

Hub 只有在 EventRecord 与幂等键持久提交并分配单调 `hub_seq` 后，才返回 `hub_ingest` ACK：

```json
{
  "protocol_version": 2,
  "acks": [
    {
      "protocol_version": 2,
      "event_id": "01940000-0000-7000-8000-000000000101",
      "sender_device_id": "550e8400-e29b-41d4-a716-446655440000",
      "sender_seq": 42,
      "sync_key": "01940000-0000-7000-8000-000000000001",
      "source_revision": "01940000-0000-7000-8000-000000000201",
      "route": "hub_ingest",
      "status": "committed",
      "committed_at": "2026-12-05T12:00:00.100Z",
      "hub_seq": 1235
    }
  ],
  "rejected": []
}
```

LAN 对端只有在本地业务与入站收据事务提交后返回同一响应包装，但 ACK 的 `route=peer_lan`，必带自己的 `peer_device_id`、禁止 `hub_seq`。批次允许部分成功；`rejected[]` 每项固定为 `event_id/sender_device_id/sender_seq/code/message`，被拒项不得产生 ACK。

#### 4.3.2 WS 事件与 ACK

hello 之后的 Hub 事件帧：

```json
{"type":"event","protocol_version":2,"hub_seq":1235,"record":{...EventRecord...}}
```

Hub 向原发送端转发已持久化 apply ACK：

```json
{"type":"ack","protocol_version":2,"ack":{...EventAck with route=hub_apply...}}
```

所有 WS 消息都必须有顶层 `protocol_version=2`。未知 `type` 可忽略；缺失/不匹配版本立即以 1002 + `unsupported_protocol_version` 关闭。

#### 4.3.3 HTTP 回补

`GET /v2/events?after={seq}&limit={limit}` 的 `limit` 为 `1..100`，成功响应：

```json
{
  "protocol_version": 2,
  "events": [
    { "hub_seq": 1235, "record": { "protocol_version": 2, "crypto_profile": 1, "event_id": "...", "space_id": "...", "key_epoch": 7, "sender_device_id": "...", "sender_seq": 42, "sync_key": "...", "op_type": "upsert_item", "source_revision": "...", "created_at": "2026-12-05T12:00:00.000Z", "envelope": "...", "envelope_sha256": "..." } }
  ],
  "next_seq": 1235,
  "has_more": false,
  "latest_seq": 1235,
  "min_available_seq": 1000,
  "trimmed": false
}
```

`min_available_seq` 是 Hub 已完成**前缀裁剪到（含）**的 applied 边界，不是“第一条仍可读取事件”的 seq；因此有效回补记录始终满足 `hub_seq > min_available_seq`。当请求 `after < min_available_seq` 时，Hub 返回 `trimmed=true`，查询从 `hub_seq > min_available_seq` 开始，且同一页仍按序返回该边界之后尚存活的事件；客户端必须先把本地 `hub_applied_seq` 原子推进到**恰好** `min_available_seq`，再逐条提交响应事件。不得推进到 `min_available_seq - 1`（否则下一次请求仍会得到 `trimmed=true` 并死循环），也不得直接越过响应中尚未提交的事件。`after >= min_available_seq` 时 `trimmed=false`。

`next_seq` 是本页最后一个实际返回的 Hub seq；空页等于请求 `after`，包括被裁剪且边界后没有存活事件的情形。客户端只按 3.6 的本地提交结果推进 applied，不能仅复制 `next_seq`。管理接口单条删除会形成合法、永久且允许跳过的 seq 间隙：Hub 不为间隙生成占位记录，也不推进 `min_available_seq`；回补自然按升序返回 `after` 之后剩余的有效事件，客户端提交相邻返回事件时可以跨过这种间隙。

#### 4.3.4 Hub apply ACK

从 Hub 收到事件的设备在本地提交成功后调用 `POST /v2/events/apply-acks`：

```json
{
  "protocol_version": 2,
  "acks": [
    {
      "protocol_version": 2,
      "event_id": "01940000-0000-7000-8000-000000000101",
      "sender_device_id": "550e8400-e29b-41d4-a716-446655440000",
      "sender_seq": 42,
      "sync_key": "01940000-0000-7000-8000-000000000001",
      "source_revision": "01940000-0000-7000-8000-000000000201",
      "route": "hub_apply",
      "status": "committed",
      "committed_at": "2026-12-05T12:00:01.000Z",
      "hub_seq": 1235,
      "peer_device_id": "36ff9ed1-a794-4c76-90f4-909e884e3c3f"
    }
  ]
}
```

Hub 要求 `peer_device_id` 等于当前认证设备，并逐项核对 `hub_seq + EventRecord` 身份；持久化后返回 `{"protocol_version":2,"accepted":[{...原 EventAck...}]}`，重复提交返回 `already_committed`。随后通过 WS `type=ack` 转发给原发送设备；原发送端只更新 Hub apply 对应事实，不能把它当 LAN ACK。

### 4.4 核心端点

| 接口 | 方法 | 说明 |
| --- | --- | --- |
| `/v2/ws` | GET (WS) | 实时双向通道，首帧 hello，心跳与 resume_required |
| `/v2/events` | POST | 批量提交密文事件，按 sender_seq 幂等并返回 Hub seq |
| `/v2/events/apply-acks` | POST | Hub-only，接收设备提交持久 apply ACK，Hub 持久化并转发给原发送端 |
| `/v2/events?after={seq}&limit=100` | GET | 游标回补，返回 events、next_seq、has_more、latest_seq、min_available_seq、trimmed |
| `/v2/devices/current` | PUT | Hub-only，幂等刷新当前认证设备元数据 |
| `/v2/devices` | GET | Hub-only，设备在线状态与配额摘要 |
| `/v2/devices/{device_id}` | DELETE | Hub-only，逻辑撤销；安全撤销还须执行 2.4 轮换 |
| `/v2/events/records?before={seq}&limit=30` | GET | Hub-only 云端记录管理，不推进 applied |
| `/v2/events/{seq}` | DELETE | 只删 Hub 中转密文，不生成本地墓碑 |
| `/v2/events/clear` | POST | 以 through_seq 并发边界清理中转副本 |
| `/v2/blobs/{blob_id}` | HEAD | 完成状态或仅已验证的范围压缩续传信息 |
| `/v2/blobs/{blob_id}/chunks/{index}` | PUT/GET | 上传/下载单个密文分块 |
| `/v2/blobs/{blob_id}/complete` | POST | 验证清单、实际总长并原子冻结 |
| `/v2/assets/app-icon/{icon_hash}` | PUT/GET | Hub/LAN 一致的加密来源图标路由，密文正文 34..131072 字节 |
| `/lan/v2/key-rotate` | POST | LAN-only 跨设备密钥轮换，禁止 Hub |
| `/v2/health` | GET | 可执行的 suite/profile/上限与能力响应 |

`PUT /v2/assets/app-icon/{icon_hash}` 的请求正文与 `GET /v2/assets/app-icon/{icon_hash}` 的成功响应正文都是 1.3 节图标专用 envelope 的原始二进制字节，总长固定限制为 `34..131072` 字节。PUT 和 GET 都必须显式携带规范正整数 `X-Key-Epoch`；不得根据 Hub 当前 epoch 隐式补值。PUT 还必须携带可解析为 `application/octet-stream` 的 `Content-Type`，缺失或其它媒体类型返回 `415 unsupported_media_type`。服务端在读写存储前检查 envelope 的 `version=0x01`、`flags=0x00`、最小长度及明文大端 `key_epoch`，头部 epoch 与 `X-Key-Epoch` 不同返回 `400 key_epoch_mismatch`；Hub 绝不解密正文。GET 成功响应同时回显 `X-Key-Epoch` 与 `Content-Type: application/octet-stream`。

Hub 按 `(space_id, key_epoch, icon_hash)` 隔离图标密文与文件路径。相同三元组采用 first-write-wins 幂等语义：首次合法 PUT 冻结该份密文字节并返回 `200 status=committed`；后续 PUT 无论字节是否与首份相同，都保留首份并返回 `200 status=already_committed`。不同设备为同一明文图标独立生成随机 nonce 因而得到不同合法密文是正常并发，不得返回永久 `409`。不同 epoch 是不同资产，互不覆盖。空间清理中 `delete_blobs=true` 时一并删除该空间所有 epoch 的图标资产；图标也按 Blob TTL/LRU 参与过期与配额清理。

Hub 与 LAN 使用同一 `/v2` 路径和字节格式：LAN 按 4.1 节的 SPKI pin + LAN 签名鉴权，Hub 按 `Authorization` 与 `X-Device-Id/X-Space-Id/X-Key-Epoch` 身份头鉴权。`icon_hash` 必须是图标明文的 SHA-256 小写 hex；下载端按响应 epoch 解密后必须重算明文 SHA-256 并与路径 `icon_hash` 精确比较，不一致立即丢弃，不得入库或写入图标缓存。

`POST /lan/v2/key-rotate` 的请求、AAD、密文明文、原子提交和响应格式以 2.4 节为准。该路由不属于 Hub 与 LAN 共享的 `/v2/*` 数据面；Hub 收到同名或转发请求时必须拒绝，不解密 `encrypted_payload`。

### 4.5 Hub 设备与记录管理

`PUT /v2/devices/current` 请求体包含 `protocol_version=2` 与 `device_name/platform/app_version`。名称去空白后为 1..80 Unicode 字符，platform 为 `macos|windows|android`，版本为 1..32 可打印 ASCII；以认证头 device ID 为唯一键幂等更新。Token、空间、epoch 或设备撤销不匹配分别返回稳定 403 错误，不得创建记录。每个成功认证的 HTTP 请求和 WS 帧可合并刷新 `last_seen_at`，但对外时间不得倒退。

`GET /v2/devices` 返回 `devices[]`（`device_id/device_name/platform/app_version/online/current/last_seen_at`）与 `hub_status`（`used_bytes/max_bytes/event_count/blob_count/oldest_event_at/retention_days`）。`online` 只由已认证的活跃 WS 推导，不按 `last_seen_at` 猜测。

`DELETE /v2/devices/{id}` 对已撤销目标幂等返回 204，目标不存在返回 `404 device_not_found`；不允许删除当前请求设备，返回 `409 current_device`。成功后写撤销墓碑、关闭该设备 WS，后续请求返回 `403 device_revoked`。该逻辑墓碑不能抵御持有共享旧 Token 的恶意端；用户要求安全撤销时必须轮换 group key、epoch 与 Hub Token。

记录管理按 seq 倒序、limit 1..100，返回 `records[]`（`seq/sync_key/op_type/device_id/key_epoch/envelope/created_at`）、`next_before_seq/has_more/total`；打开/翻页/刷新不得修改 `hub_applied_seq`。单条删除只物理删除指定 Hub 中转事件及关联 apply ACK，不广播 `delete_item`，不删除持久入站收据，不推进前缀裁剪线 `min_available_seq`；seq 永不复用，形成的间隙由回补自然跳过。Blob 由 TTL/LRU 回收。

`POST /v2/events/clear` 请求携带 `through_seq`、`confirm_space_id`、`delete_blobs`。事务内要求 `through_seq == latest_seq`；空间或游标不匹配分别返回 `space_confirmation_mismatch` / `events_advanced`。`delete_blobs=false` 只删事件，`true` 在同一空间排他操作中删除中转 Blob 及该空间所有 epoch 的来源图标。清理提交与 `min_available_seq` 推进原子，但 `latest_seq` 保持原单调值；响应返回 `deleted_events/deleted_blobs/cleared_through_seq/latest_seq/min_available_seq`。在线端收到 `records_cleared` 后把 applied 推进到**恰好** `min_available_seq`，不使用 `min_available_seq - 1`，也不删除本地历史。

### 4.6 Health 与能力确认

`GET /v2/health` 不要求空间鉴权，但仍强制 `X-PurePaste-Protocol: 2`。成功响应是可执行约束，不是降级协商：

```json
{
  "protocol_version": 2,
  "supported_protocol_versions": [2],
  "crypto_profile": 1,
  "envelope_version": 1,
  "tls_min": "1.2",
  "transports": ["https", "wss"],
  "limits": {
    "event_plaintext_bytes": 1048576,
    "event_record_json_bytes": 1500000,
    "event_batch_json_bytes": 8388608,
    "event_batch_count": 100,
    "ws_read_limit_min_bytes": 2097152,
    "blob_chunk_bytes": 4194304
  },
  "capabilities": {
    "hub_apply_ack": true,
    "frozen_blob_complete": true,
    "pairing_commit_reveal": true
  },
  "server_time": "2026-12-05T12:00:00.000Z"
}
```

客户端必须确认 `protocol_version=2`、`crypto_profile=1`、`envelope_version=1` 及所需 capability；任何不匹配都终止连接并提示升级，禁止选择较旧版本继续。

---

## 5. Blob 内容寻址、ZIP 与冻结分块

### 5.1 Blob ID 与不可变快照

对实际要分块加密的完整明文字节计算：

```text
plaintext_sha256_hex = lower_hex(SHA-256(plaintext_bytes))
blob_id = lower_hex(HMAC-SHA256(
  blob_id_key,
  UTF8("blob-id:" + plaintext_sha256_hex)
))
```

单文件的明文字节是文件快照；多文件/目录的明文字节是 5.2 生成的 ZIP 快照。必须先完成快照与摘要，才能得到 `blob_id`。LAN、Hub、重试和断点续传都从同一不可变快照读取，不得重新遍历目录生成“看似同一”Blob。

快照生成前预留配额并建立租约；租约覆盖 ZIP/复制、摘要、Outbox/历史引用事务与分块任务注册，引用可见后才释放。无可用配额时返回明确状态，不能先写满磁盘再清理。

### 5.2 多文件/目录 ZIP

- 流式写入配额保护的临时 ZIP；可压缩条目用 Deflate，已压缩或适合原样保存且已知 size/CRC 的条目可用 STORED。未知长度流不能使用 STORED，可用 Deflate level 0。ZIP 外层固定跳过 Zstd。
- 条目名统一 UTF-8、`/` 分隔、相对路径；保留空目录。禁止绝对路径、盘符/UNC、NUL、规范化后 `..` 越界、符号链接/重解析点逃逸和重复覆盖同一路径。
- 支持 ZIP64，但解析 64 位 size/offset 时必须检查整数溢出、中央目录/本地头一致性、条目数、单项大小、压缩比与解压总配额。未知/矛盾 ZIP64 extra field 直接拒绝。
- 接收端在隔离暂存目录解包，逐项确认规范化目标仍位于根目录；全部摘要、数量、大小和配额校验成功后原子发布。取消/失败只回滚本任务暂存，不删除用户已有文件。

### 5.3 分块上传、HEAD 与 complete

- 明文快照按 4 MiB 分块；每块独立 AEAD。并发为 LAN 4、Hub 2；无整文件总超时，单个网络分块 30 秒无字节进展才失败。
- PUT 必须携带 `X-Chunk-Sha256`（密文 envelope SHA-256）、`X-Chunk-Length`、`X-Chunk-Count`、`X-Key-Epoch`。Hub 流式接收至配额租约保护的临时文件，核对实际字节数与摘要后原子登记为 verified；坏块删除且不得出现在 HEAD 范围。
- 相同索引 + 相同摘要/长度幂等；相同索引不同内容在未 complete 时用显式 `409 chunk_conflict`，不能静默覆盖。complete 后所有 PUT 返回 `409 blob_frozen`。
- HEAD：
  - 完整冻结返回 200，并给出 manifest 摘要、总密文长度和 chunk count；
  - 未完成返回 206 + `X-Uploaded-Ranges: 0-15,18`，范围只含 verified 块；
  - 不存在返回 404。
- complete 请求携带 `space_id`、`key_epoch`、`chunk_count`、每块 index/length/sha256 的有序清单与 `ciphertext_total_bytes`。Hub 不解密，也不得收到或记录裸 `plaintext_sha256_hex`；明文摘要与长度只存在于事件密文内的附件清单。Hub 必须逐项对照已验证记录、磁盘实际长度、连续索引集合和密文总长；全部一致后在一个事务中写 manifest 摘要和 frozen 状态。失败保持未完成且不公布为可下载。

### 5.4 下载与接收验证

接收端从已认证的事件密文附件清单取得预期明文长度与 `plaintext_sha256_hex`，逐块核对密文摘要、GCM 与 AAD，再按索引写入单一临时明文快照；完成后复算实际明文长度、摘要和 HMAC `blob_id`。三者全匹配才把 Blob 标为本地就绪并发布文件/解包 ZIP。进度绑定 `(sync_key, transfer_id, attempt_generation)`；已验证累计与本次尝试分开，旧尝试不得发布终态。

Hub Blob 淘汰、客户端本地清理和用户同步删除是三个范围。清理按唯一资源及实际释放字节计费，跳过下载、分享、ZIP、加密、Outbox 和其它活动租约；无合法候选时返回配额不足。

---

## 6. 合并、防回环、网络与存储治理

### 6.1 归属与 LWW

- `content_device_id` 创建后不变；收藏/置顶/备注/分组只更新 `updated_by_device_id/meta_updated_at`，不修改 `updated_at`。
- 同一 `sync_key` 按 `(meta_updated_at, updated_by_device_id)` 字典序合并；软删除写 `deleted_at=meta_updated_at`。两个比较字段完全相同时墓碑胜出。
- LAN ACK、Hub ACK、Blob 本地就绪与 Hub Blob 冻结是正交事实，任一路线不得覆盖另一条。

### 6.2 防回环

1. 系统序列号 + 私有 Marker 立即拦截。每个写回令牌有作用范围、代次、期限；失败撤销。
2. Marker 被 RustDesk/RDP/虚拟机剥离时，只查询 5 秒内可归因于同步/写回的近期候选。文本用精确哈希；图片缩放为 17×16 灰度网格，生成 256-bit dHash，并同时比较归一化灰度平均绝对误差。只有候选归因、时间、汉明和灰度误差全部满足 `test-vectors.json` 阈值才抑制。
3. 配额清理保护 24 小时内仍有未完成 Outbox/Blob/租约的记录。

### 6.3 搜索、敏感分类与异步资源

- FTS5 使用 `trigram`；对实际 MATCH 的 Unicode token 逐个判断，任一少于 3 字符则整次查询走转义 LIKE，统一空白、`%`、`_` 与排序语义。
- 邮箱本地部分至少统一处理 `+ . _ - %` 与中文，并要求整条文本边界。敏感分类覆盖带引号 JSON/配置键及无引号赋值，先于脱敏展示与 Outbox 准入。
- 先提交轻量卡片，后按 `source_revision` 异步回填缩略图、尺寸、目录大小和图标；旧任务结果不能覆盖新版本。采集/持久化热线程禁止同步写可能阻塞的 stdout 或逐 SQL 日志。

### 6.4 网络与平台时序

- 入站已认证 LAN 连接立即刷新实测路由并作废旧拨号代次。成员元数据不能覆盖本机发现地址；只接受当前有效接口。
- Hub 离线退避为 `2/5/15/30/60/300` 秒；真实网络变化、对端重新上线或手动重连才重置。
- Android 热点广播只触发接口枚举，立即检查并在 400/1200ms 复查；动态接收器按要求使用 `RECEIVER_EXPORTED` 且过滤 action。Android 15 `dataSync` 在滚动 24 小时内后台累计 6 小时，任务必须可暂停续传。
- Android 分享先持有 URI grant 与导入租约；SAF 先暂存校验后提交。不得以 Quick Settings 磁贴或常驻通知快捷入口扩展需求。
- macOS 分别处理系统/屏幕唤醒、固定 Space collection behavior，并在确认外部前台恢复后发粘贴按键。发布前挂载最终 DMG 校验 App、Bundle ID、签名身份与公证；不得加入 `AutoGeneratedType` 检测。
- Windows 剪贴板短锁重试在异步队列执行；搜索 IME、原窗口恢复和 UAC/自启参数交接均需确认状态。WPF 禁用 `AllowsTransparency=True`；仅 Build 22621+ 能力允许时启用 DWM Acrylic。

### 6.5 存储切换、迁移与发布

- 切换数据目录先暂停调度并取消/排空旧任务；所有回调在提交前检查 `storage_generation`。
- 已发布迁移内容与换行不可修改，只能追加；等价历史变体仅在指纹、实际 Schema 与数据不变量均匹配时原子修复。
- 安装包与更新清单按平台/架构/渠道独立发布：先上传并校验版本化资产、大小与摘要，再以串行或版本条件单调推进清单。旧任务不得覆盖新版本；失败补发显式绑定仓库、提交、版本和目标。
- 客户端流式验摘要后才交系统安装器；取消或校验失败的缓存不可复用。Hub 镜像升级复用固定数据卷并保留可回退版本。
