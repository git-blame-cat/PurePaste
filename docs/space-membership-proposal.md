# PurePaste 同步空间成员互信与三端 TLS 认证定稿方案

| 项目 | 内容 |
| --- | --- |
| 状态 | 已定稿，按 Spec-First 落地 |
| 记录日期 | 2026-12-13 |
| 核查基线 | v3.0.35（`ecd8023`） |
| 范围 | `spec/`、Go Hub、macOS、Windows、Android（Protocol Suite v3） |

**核心目标：用户只需扫码或核对六位 SAS 一次，新设备即可自动与空间内全部有效成员建立 mTLS 局域网直连；老用户升级后零操作自动补齐三端 Mesh 直连；批准端离线且无 Hub 时仍可 1-RTT 直连；Hub 无法伪造或篡改成员指纹。**

本方案不拆新表、不增独立握手路由、不增额外非对称密钥对、不造 Hub 离线密钥信箱，完全复用现有 Protocol Suite v3 基础设施。权威细则以 [同步协议](../spec/sync-protocol.md)、[数据表结构](../spec/schema.sql) 与 [黄金测试向量](../spec/test-vectors.json) 为准。

---

## 1. 已确认根因

1. **Windows 附近设备配对失败**：[App.xaml.cs](../windows/App.xaml.cs#L775) 的 `ResolvePairTargetAsync` 自行构造 `SslStream` 探测对端 SPKI，遗漏本机客户端证书；而 [macOS 监听端](../macos/Sources/PurePaste/Sync/LANTransport.swift#L165) 强制 mTLS，导致握手在 SAS 前直接失败（macOS 与 Android 探测路径均已携带本机证书）。
2. **星型配对缺少跨端成员传播**：申请方加入空间时（三端均）清空旧 `sync_peers` 且仅写入批准方，未同步空间内其他有效成员指纹，且同空间重新配对时也会误清其他有效成员。
3. **Hub 列表不能直接作为信任源**：[Hub 设备列表](../server/internal/hub/devices.go#L78) 明文返回 SPKI，且 [handler.go](../server/internal/hub/handler.go#L105-L153) 允许持有效 `hub_token` 的任意新 UUID 建档，因此成员指纹必须携带批准方私钥签名并经端到端加密传输。

---

## 2. 最终收敛设计（4 块正交改动）

### 2.1 统一三端 LAN TLS 构造
- Windows 在 [DeviceCertificateStore.cs](../windows/Sync/DeviceCertificateStore.cs#L95) 收敛客户端 TLS 选项工厂，供 SPKI 固定连接与附近设备 SPKI 探测共用，强制附带本机 P-256 证书及 `LocalCertificateSelectionCallback`。
- macOS、Android 保持现有携带本机证书的原生 mTLS 构造，三端统一 TLS ≥ 1.2、HTTP/1.1 Keep-Alive 与 SPKI 固定，不引入 LAN WebSocket。

### 2.2 唯一信任对象：`SignedMemberRecord`
全系统统一采用**同一结构、同一签名规则、同一验签函数**，复用三端已有的 P-256 TLS 私钥执行 `ECDSA-P256-SHA256`（RFC 3279 ASN.1 DER，Base64URL 无填充；Android Keystore 现有 `PURPOSE_SIGN` 原生支持，零新密钥对）：

- **签名原文（UTF-8，LF 分隔，无尾换行）**：
  ```text
  purepaste-member-admission-v3
  3
  <space_id_lower>
  <decimal(key_epoch)>
  <target_device_id_lower>
  <target_tls_spki_sha256>
  <approver_device_id_lower>
  <approver_tls_spki_sha256>
  ```
- **结构字段**：`space_id`、`key_epoch`、`device_id`、`device_name`、`platform`、`tls_spki_sha256`、`approver_device_id`、`approver_spki_der`（91 字节 P-256 SPKI DER 的 Base64URL）、`signature`、`updated_at`。
- **唯一验签规则**：
  1. `space_id == active_space_id`、`key_epoch == active_key_epoch`、`approver_device_id != device_id`（严禁自签自己）；
  2. `approver_device_id` 存在于本机有效 `sync_peers` 且未处于活跃撤销态；
  3. `Base64URL_NoPad(SHA-256(approver_spki_der)) == sync_peers[approver].tls_spki_sha256`（直接锚定已固定指纹，无需改 `sync_peers` 存裸公钥）；
  4. 用 `approver_spki_der` 验签 ECDSA-P256-SHA256 通过；
  5. `device_id` 未处于活跃撤销态（`sync_removed_peers` 永远压制成员记录），且不静默覆盖本地已有但 `tls_spki_sha256` 不同的记录。

### 2.3 加密成员同步：`entity_kind = "member"` + 能力门控
- **有向背书确定性键**：`sync_key = UUIDv5(PUREPASTE_SYNC_KEY_NAMESPACE, "member:" + space_id + ":" + target_device_id + ":" + approver_device_id)`（`approver != target`，彻底避免多端写同一 `sync_key` 互相覆盖）。
- **明文真相表对称**：本地 `sync_items(entity_kind='member')` **仅存本机为自己有效 `sync_peers` 签发的背书记录**（真相源即 `sync_peers` + 本机 TLS 私钥，随时可重封重签）；收到他端 `member` 记录时验签通过直接写入 `sync_peers`，不留存无法重封的第三方密文。
- **表结构最小增量**：
  - `sync_items.entity_kind` 与 Hub `hub_items_v3.entity_kind` 枚举扩展 `'member'`（恒 `is_protected=1, history_backfill=0, blobs=[]`，不计云端条数配额、不出现在 `/v3/records`）；
  - `sync_state` 增加 1 个可空列 `admission_ticket TEXT`，持久化本机在配对 `bootstrap` 收到的 `self_ticket`（跨空间切换与 `Epoch Cutover` 时清空）。
- **混合版本门控**：Hub `/v3/health` 新增 `capabilities.member_entity: true`；新端在 `/v3/sync`、`/v3/ws`、`/lan/v3/sync` 附带 `X-PurePaste-Capabilities: member_entity`。不向未声明该能力的旧 Hub 推送 `member`，Hub 与新端也不向未声明该能力的旧端下发 `member`，新旧混跑零报错。
- **生命周期边界**：
  - `applyCloudSpaceReset` 仅压制 `entity_kind = 'item'` 的旧历史回推，保留 `space` 与 `member` 自动重推云端；
  - `Epoch Cutover` 时清理旧纪元 `member` 实体与 `admission_ticket`，单事务按新 `key_epoch` 为全部存活 `sync_peers` 重新生成并推送 `member` 背书；
  - **老用户零操作自动补齐**：新版启动后自动为现有有效 `sync_peers` 签发并发布 `member` 背书，经 Hub 或 LAN 同步一轮后自动补齐三端 Mesh 直连。

### 2.4 配对引导包、同空间重配分流与批准端离线兜底
- **`encrypted_bootstrap` 可选扩展**（双端 SAS 确认后下发，天然具备 24 小时幂等重放）：
  - `members[]`：批准方当前全部未撤销成员的 `SignedMemberRecord`；
  - `self_ticket`：批准方签发给申请方的 `SignedMemberRecord`（申请方写入 `sync_state.admission_ticket`）；
  - `removed_devices[]`：批准方当前 `sync_removed_peers` 快照。
- **跨空间切换 vs 同空间重配**：
  - `bootstrap.space_id != current.space_id`：清旧 `sync_peers`、`sync_removed_peers` 及 `entity_kind IN ('space', 'member')`，原子写入新空间全部 `bootstrap.members` 与 `removed_devices`；
  - `bootstrap.space_id == current.space_id`：**保留其他有效成员与同步进度**，仅更新目标指纹并增量合并 `bootstrap.members` 与 `removed_devices`。
- **批准端离线且无 Hub 兜底（`X-Member-Ticket`）**：
  - 新设备向尚未确认成功的同空间对端发起正常 `POST /lan/v3/sync` 时，在 Header 顺带携带 `X-Member-Ticket: <Base64URL_NoPad(UTF8(admission_ticket JSON))>`；
  - 对端 `verifyLANMemberAuth` 本地查不到该设备时，校验 `X-Space-Id`、`X-Key-Epoch`、`X-Lan-Signature`、`req.tlsPeerPin` 并复用同一 `verifySignedMemberRecord`，通过即落库 `sync_peers` 并在同一 HTTP 请求内完成业务同步（1-RTT，零额外握手路由，无时间 TTL 魔法数）。

---

## 3. 明确边界与验收标准

- **明确边界**：极端的“无 Hub + A→B→C→D 2 跳以上离线链且中间设备 B/C 在与 A 同步任何一次前全部永久失联”不做多跳 CA 链校验；只要配置 Hub 或任意中间设备与 A 同步过一次即全网收敛。
- **撤销与密钥轮换**：沿用现行撤销表播散 + 立即断连 + Hub `403 device_revoked` + Hub-First Epoch Cutover + 定向 LAN `key-rotate`，不引入 Hub 离线密钥信箱。
- **核心验收**：
  1. Windows 通过附近设备连接 macOS 稳定通过 mTLS 握手进入双端 SAS；
  2. Windows、Android 分别经 Mac 加入空间后自动建立直连，Mac 离线且无 Hub 时仍可通过 `X-Member-Ticket` 1-RTT 建连；
  3. 已连 Hub 的老用户升级后无需重新扫码，自动补齐 LAN Mesh 直连；
  4. 同空间重新配对不清空其他有效成员；跨空间切换隔离旧空间信任且保留本地历史；
  5. 伪造 mDNS、篡改 Hub 指纹、已撤销设备持旧 `hub_token + group_key` 伪造新 `device_id` 均被验签拒绝；
  6. 清空云端剪贴板（`space_reset`）与密钥轮换（`Epoch Cutover`）后成员目录持续完整可用。
