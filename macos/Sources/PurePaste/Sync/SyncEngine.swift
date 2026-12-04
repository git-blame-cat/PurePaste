import Foundation
import Network
import CryptoKit
import OSLog

/// 局域网 mDNS 发现的附近设备（包含同空间与异空间设备，用于自动发现与免扫码 6 位比对码配对）。
public struct NearbyLanDevice: Identifiable, Sendable {
    public var id: String { deviceId }
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var spaceId: String
    public var port: Int
    public var isSameSpace: Bool
    public var endpoint: NWEndpoint
}

/// 发起局域网申请加入后的状态（含 6 位比对码）。
public struct NearbyJoinAttempt: Identifiable, Sendable {
    public var id: String { requestId }
    public var requestId: String
    public var targetDeviceId: String
    public var targetDeviceName: String
    public var comparisonCode: String
    public var state: String // pending | approved | rejected | failed
    public var lastError: String?
}

/// 收到局域网其他设备发来的加入申请（需本机核对 6 位比对码后点同意）。
public struct IncomingPairRequest: Identifiable {
    public var id: String { requestId }
    public var requestId: String
    public var deviceId: String
    public var deviceName: String
    public var platform: String
    public var comparisonCode: String
    fileprivate var connection: NWConnection
}

private final class SendableFrame: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

/// macOS 原生双模同步引擎：
/// - 局域网 mDNS 自动发现（Network.framework `_purepaste._tcp` + TXT 记录解析 + 稳定端口）；
/// - 局域网免扫码 6 位比对码配对 & 配对码导入导出；
/// - 局域网 AES-256-GCM 端到端加密直传；
/// - 自建 Go Hub WebSocket 长连接与指数退避重连。
@MainActor
public final class SyncEngine: ObservableObject {
    nonisolated private static let logger = Logger(subsystem: "com.purepaste.app", category: "sync")
    @Published public var lanPeers: [SyncPeer] = []
    @Published public var nearbyDevices: [NearbyLanDevice] = []
    @Published public var lanScanning: Bool = false
    @Published public var lanStatusText: String = "局域网同步未启用"
    @Published public var joinAttempt: NearbyJoinAttempt? = nil
    @Published public var incomingPairRequest: IncomingPairRequest? = nil
    @Published public var transfers: [TransferTask] = []
    @Published public var hubConnected: Bool = false
    @Published public var hubLatestSeq: Int64 = 0
    @Published public var localLanPort: UInt16 = 0

    private let deviceId: String
    private let deviceName: String
    private let db: Database
    private var activeSpaceId: String = ""
    private var activeKeyEpoch: Int = 1
    private var keys: DerivedKeys?
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var wsTask: URLSessionWebSocketTask?
    private var sameSpaceEndpoints: [String: NWEndpoint] = [:]
    private var reconnectDelayIndex = 0
    private let backoffSeconds: [UInt64] = [2, 5, 15, 30, 60, 300]

    public var settingsProvider: () -> AppSettings
    /// 返回 true 表示业务记录与本地同步事实均已持久化，只有此时入站连接才回 ACK。
    public var onRemoteItemReceived: ((ClipboardItem, String) -> Bool)?
    public var onLanPeerAcked: ((String, String) -> Void)?
    public var onPairingConfigApplied: ((String?) -> Void)?

    public init(db: Database, deviceId: String, settingsProvider: @escaping () -> AppSettings) throws {
        self.db = db
        self.deviceId = deviceId
        self.deviceName = Host.current().localizedName ?? "Mac"
        self.settingsProvider = settingsProvider
        self.localLanPort = SyncCrypto.stableLanPort(deviceId: deviceId)
        let state = try db.loadOrCreateLocalSyncState(spaceName: "\(self.deviceName) 的同步空间")
        self.activeSpaceId = state.spaceId
        self.activeKeyEpoch = state.keyEpoch
        try ensureGroupKey()
        _ = try SyncCrypto.loadOrCreateDeviceIdentity(deviceId: deviceId)
    }

    private func ensureGroupKey() throws {
        let keyData: Data
        if let existing = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch), existing.count == 32 {
            keyData = existing
        } else {
            keyData = SyncCrypto.generateGroupKey()
            try SyncCrypto.saveGroupKey(keyData, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch)
        }
        self.keys = try SyncCrypto.deriveKeys(groupKey: keyData, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch)
    }

    public func currentSpaceIdShort() -> String {
        guard let sid = keys?.lanSpaceId else { return "-" }
        return String(sid.prefix(8))
    }

    public func currentHubToken() -> String {
        SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) ?? ""
    }

    public func updateHubToken(_ token: String) {
        try? SyncCrypto.saveHubToken(token, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch)
    }

    public func pairingQrPayload() -> String {
        guard let keyData = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) else { return "" }
        let settings = settingsProvider()
        let hubToken = SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) ?? ""
        var payload: [String: Any] = [
            "protocol_version": 2,
            "v": 2,
            "space_id": activeSpaceId,
            "key_epoch": activeKeyEpoch,
            "space_name": "\(deviceName) 的同步空间",
            "group_key": SyncCrypto.base64UrlEncode(keyData),
            "lan_hint": ["device_id": deviceId, "port": Int(localLanPort)]
        ]
        if !settings.hubUrl.isEmpty { payload["hub_url"] = settings.hubUrl }
        if !hubToken.isEmpty { payload["hub_token"] = hubToken }
        guard let json = try? JSONSerialization.data(withJSONObject: payload) else { return "" }
        return SyncCrypto.base64UrlEncode(json)
    }

    /// 导入另一台设备分享的配对码，加入同一同步空间并立即重连局域网与云端。
    public func importPairingPayload(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let jsonData = SyncCrypto.base64UrlDecode(trimmed),
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              Self.jsonInt(obj["protocol_version"]) == 2,
              let spaceId = obj["space_id"] as? String,
              UUID(uuidString: spaceId) != nil,
              let keyEpoch = Self.jsonInt(obj["key_epoch"]), keyEpoch >= 1,
              let keyStr = obj["group_key"] as? String,
              let keyData = SyncCrypto.base64UrlDecode(keyStr),
              keyData.count == 32 else {
            return "配对码格式无效，请检查是否完整复制"
        }
        do {
            try applyPairingScope(
                spaceId: spaceId,
                spaceName: (obj["space_name"] as? String) ?? "同步空间",
                keyEpoch: keyEpoch,
                groupKey: keyData,
                hubToken: obj["hub_token"] as? String
            )
            let hubUrl = obj["hub_url"] as? String
            onPairingConfigApplied?(hubUrl)
            reconnectNow()
            return nil
        } catch {
            return "保存密钥失败：\(error.localizedDescription)"
        }
    }

    /// 先把秘密写入目标 scope，再以单个 SQLite 事务切换非秘密活动指针；不会把对端密钥绑到旧本机空间。
    private func applyPairingScope(
        spaceId: String,
        spaceName: String,
        keyEpoch: Int,
        groupKey: Data,
        hubToken: String?
    ) throws {
        let canonicalSpaceId = spaceId.lowercased()
        try SyncCrypto.saveGroupKey(groupKey, spaceId: canonicalSpaceId, keyEpoch: keyEpoch)
        if let hubToken, !hubToken.isEmpty {
            try SyncCrypto.saveHubToken(hubToken, spaceId: canonicalSpaceId, keyEpoch: keyEpoch)
        }
        let state = try db.switchActiveSyncState(
            spaceId: canonicalSpaceId,
            spaceName: spaceName.trimmingCharacters(in: .whitespacesAndNewlines),
            keyEpoch: keyEpoch
        )
        let derived = try SyncCrypto.deriveKeys(
            groupKey: groupKey, spaceId: state.spaceId, keyEpoch: state.keyEpoch
        )
        activeSpaceId = state.spaceId
        activeKeyEpoch = state.keyEpoch
        keys = derived
    }

    public func start() {
        let settings = settingsProvider()
        guard settings.syncEnabled else {
            stop()
            lanStatusText = "多端同步未开启"
            return
        }
        if settings.lanEnabled {
            startLanDiscovery()
        } else {
            stopLanDiscovery()
            lanStatusText = "局域网直连已关闭"
        }
        if settings.cloudEnabled && !settings.hubUrl.isEmpty {
            connectHub()
        } else {
            disconnectHub()
        }
    }

    public func stop() {
        stopLanDiscovery()
        disconnectHub()
    }

    public func reconnectNow() {
        reconnectDelayIndex = 0
        stop()
        start()
    }

    /// 手动刷新局域网扫描（即使总开关关闭也允许在设置页扫描附近可加入的同步空间）。
    public func refreshNearbyDevices() {
        startLanBrowserOnly()
    }

    // MARK: - LAN mDNS Discovery & TCP Listener (_purepaste._tcp)

    private func startLanDiscovery() {
        guard let keys else { return }
        stopLanDiscovery()

        let params = NWParameters.tcp
        params.includePeerToPeer = true

        if let port = NWEndpoint.Port(rawValue: localLanPort),
           let l = try? NWListener(using: params, on: port) {
            let txt = NWTXTRecord([
                "v": "2",
                "sid": keys.lanSpaceId,
                "did": deviceId,
                "name": deviceName,
                "plat": "macos",
                "port": String(localLanPort)
            ])
            l.service = NWListener.Service(name: "\(deviceName)-\(deviceId.prefix(6))", type: "_purepaste._tcp", txtRecord: txt)
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.lanStatusText = "局域网在线 · 端口 \(self.localLanPort) · 自动发现运行中"
                    case .waiting(let err):
                        self.lanStatusText = "等待本地网络权限或网络就绪（\(err.localizedDescription)）"
                    case .failed(let err):
                        self.lanStatusText = "局域网监听异常：\(err.localizedDescription)"
                    default:
                        break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in
                    self?.handleIncomingLanConnection(conn)
                }
            }
            l.start(queue: .global(qos: .utility))
            self.listener = l
        } else {
            lanStatusText = "端口 \(localLanPort) 监听失败"
        }

        startLanBrowserOnly()
    }

    private func startLanBrowserOnly() {
        browser?.cancel()
        browser = nil
        lanScanning = true

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        // 必须使用 bonjourWithTXTRecord 才能读取对端广播的 sid / did / name / plat / port
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_purepaste._tcp", domain: nil)
        let b = NWBrowser(for: descriptor, using: params)
        b.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready:
                    self.lanScanning = false
                case .waiting(let err):
                    self.lanScanning = false
                    self.lanStatusText = "本地网络扫描受限：请在系统设置→隐私与安全性→本地网络中允许 PurePaste（\(err.localizedDescription)）"
                case .failed(let err):
                    self.lanScanning = false
                    self.lanStatusText = "局域网发现失败：\(err.localizedDescription)"
                default:
                    break
                }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.handleBrowseResults(results)
            }
        }
        b.start(queue: .global(qos: .utility))
        self.browser = b
    }

    private func stopLanDiscovery() {
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        lanScanning = false
        lanPeers = []
        nearbyDevices = []
        sameSpaceEndpoints = [:]
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        let mySpaceId = keys?.lanSpaceId ?? ""
        var discoveredNearby: [NearbyLanDevice] = []
        var discoveredPeers: [SyncPeer] = []
        var endpoints: [String: NWEndpoint] = [:]

        for r in results {
            var protocolVersion = 0
            var did = ""
            var name = ""
            var plat = "unknown"
            var sid = ""
            var port = 0

            if case let .service(svcName, _, _, _) = r.endpoint {
                name = svcName
                did = svcName
            }
            if case let .bonjour(txt) = r.metadata {
                if let v = txt["v"], let parsed = Int(v) { protocolVersion = parsed }
                if let v = txt["did"], !v.isEmpty { did = v }
                if let v = txt["name"], !v.isEmpty { name = v }
                if let v = txt["plat"], !v.isEmpty { plat = v }
                if let v = txt["sid"], !v.isEmpty { sid = v }
                if let v = txt["port"], let p = Int(v) { port = p }
            }

            guard protocolVersion == 2 else { continue }
            if did == deviceId { continue }
            let isSame = !mySpaceId.isEmpty && sid == mySpaceId

            discoveredNearby.append(NearbyLanDevice(
                deviceId: did,
                deviceName: name,
                platform: plat,
                spaceId: sid,
                port: port,
                isSameSpace: isSame,
                endpoint: r.endpoint
            ))

            if isSame {
                endpoints[did] = r.endpoint
                discoveredPeers.append(SyncPeer(
                    deviceId: did,
                    deviceName: name,
                    platform: plat,
                    lanHost: "局域网直连",
                    lanPort: port > 0 ? port : nil,
                    isOnline: true,
                    lastSeenAt: Date()
                ))
            }
        }

        self.nearbyDevices = discoveredNearby.sorted { $0.deviceName < $1.deviceName }
        self.lanPeers = discoveredPeers.sorted { $0.deviceName < $1.deviceName }
        self.sameSpaceEndpoints = endpoints
    }

    // MARK: - 局域网免扫码 6 位比对码配对

    public func requestJoinNearbyDevice(_ device: NearbyLanDevice) {
        let reqId = UUID().uuidString.lowercased()
        let code = String(format: "%06d", Int.random(in: 0...999999))
        self.joinAttempt = NearbyJoinAttempt(
            requestId: reqId,
            targetDeviceId: device.deviceId,
            targetDeviceName: device.deviceName,
            comparisonCode: code,
            state: "pending",
            lastError: nil
        )

        let conn = NWConnection(to: device.endpoint, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let req: [String: Any] = [
                    "type": "pair_request",
                    "protocol_version": 2,
                    "request_id": reqId,
                    "device_id": self?.deviceId ?? "",
                    "device_name": self?.deviceName ?? "Mac",
                    "platform": "macos",
                    "code": code
                ]
                Self.sendFrame(req, over: conn) { err in
                    if let err {
                        Task { @MainActor in
                            self?.joinAttempt?.state = "failed"
                            self?.joinAttempt?.lastError = err.localizedDescription
                        }
                        conn.cancel()
                        return
                    }
                    Self.receiveFrame(over: conn) { response in
                        Task { @MainActor in
                            defer { conn.cancel() }
                            guard let self else { return }
                            let resp = response?.value
                            guard let resp, let type = resp["type"] as? String else {
                                self.joinAttempt?.state = "failed"
                                self.joinAttempt?.lastError = "对端未响应配对请求"
                                return
                            }
                            if type == "pair_approve",
                               Self.jsonInt(resp["protocol_version"]) == 2,
                               let spaceId = resp["space_id"] as? String,
                               UUID(uuidString: spaceId) != nil,
                               let keyEpoch = Self.jsonInt(resp["key_epoch"]), keyEpoch >= 1,
                               let keyStr = resp["group_key"] as? String,
                               let keyData = SyncCrypto.base64UrlDecode(keyStr),
                               keyData.count == 32 {
                                do {
                                    try self.applyPairingScope(
                                        spaceId: spaceId,
                                        spaceName: (resp["space_name"] as? String) ?? self.joinAttempt?.targetDeviceName ?? "同步空间",
                                        keyEpoch: keyEpoch,
                                        groupKey: keyData,
                                        hubToken: resp["hub_token"] as? String
                                    )
                                    let hubUrl = resp["hub_url"] as? String
                                    self.onPairingConfigApplied?(hubUrl)
                                    self.joinAttempt?.state = "approved"
                                    self.reconnectNow()
                                } catch {
                                    self.joinAttempt?.state = "failed"
                                    self.joinAttempt?.lastError = "切换同步空间失败：\(error.localizedDescription)"
                                }
                            } else {
                                self.joinAttempt?.state = "rejected"
                                self.joinAttempt?.lastError = (resp["reason"] as? String) ?? "对方拒绝了加入请求"
                            }
                        }
                    }
                }
            case .failed(let err):
                Task { @MainActor in
                    self?.joinAttempt?.state = "failed"
                    self?.joinAttempt?.lastError = err.localizedDescription
                }
            default:
                break
            }
        }
        conn.start(queue: .global(qos: .utility))
    }

    public func approveIncomingPairRequest() {
        guard let req = incomingPairRequest,
              let keyData = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) else { return }
        let settings = settingsProvider()
        let hubToken = SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) ?? ""
        var resp: [String: Any] = [
            "type": "pair_approve",
            "protocol_version": 2,
            "request_id": req.requestId,
            "space_id": activeSpaceId,
            "space_name": "\(deviceName) 的同步空间",
            "key_epoch": activeKeyEpoch,
            "group_key": SyncCrypto.base64UrlEncode(keyData)
        ]
        if !settings.hubUrl.isEmpty { resp["hub_url"] = settings.hubUrl }
        if !hubToken.isEmpty { resp["hub_token"] = hubToken }
        let conn = req.connection
        Self.sendFrame(resp, over: conn) { _ in
            conn.cancel()
        }
        incomingPairRequest = nil
    }

    public func rejectIncomingPairRequest() {
        guard let req = incomingPairRequest else { return }
        let conn = req.connection
        Self.sendFrame(["type": "pair_reject", "protocol_version": 2, "request_id": req.requestId, "reason": "用户已拒绝"], over: conn) { _ in
            conn.cancel()
        }
        incomingPairRequest = nil
    }

    // MARK: - 局域网 TCP 入站帧处理（配对请求 + 端到端加密剪贴板条目）

    private func handleIncomingLanConnection(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .utility))
        Self.receiveFrame(over: conn) { [weak self] frameBox in
            Task { @MainActor in
                let frame = frameBox?.value
                guard let self, let frame, let type = frame["type"] as? String else {
                    conn.cancel()
                    return
                }
                switch type {
                case "pair_request":
                    guard Self.jsonInt(frame["protocol_version"]) == 2 else { conn.cancel(); return }
                    let req = IncomingPairRequest(
                        requestId: (frame["request_id"] as? String) ?? UUID().uuidString,
                        deviceId: (frame["device_id"] as? String) ?? "unknown",
                        deviceName: (frame["device_name"] as? String) ?? "未知设备",
                        platform: (frame["platform"] as? String) ?? "unknown",
                        comparisonCode: (frame["code"] as? String) ?? "------",
                        connection: conn
                    )
                    self.incomingPairRequest = req
                case "lan_item":
                    guard self.handleIncomingLanItem(frame) else { conn.cancel(); return }
                    Self.sendFrame([
                        "type": "ack", "protocol_version": 2,
                        "space_id": self.activeSpaceId, "key_epoch": self.activeKeyEpoch,
                        "device_id": self.deviceId
                    ], over: conn) { _ in conn.cancel() }
                default:
                    conn.cancel()
                }
            }
        }
    }

    private func handleIncomingLanItem(_ frame: [String: Any]) -> Bool {
        guard let keys,
              Self.jsonInt(frame["protocol_version"]) == 2,
              frame["space_id"] as? String == activeSpaceId,
              Self.jsonInt(frame["key_epoch"]) == activeKeyEpoch,
              let syncKey = frame["sync_key"] as? String,
              UUID(uuidString: syncKey) != nil, syncKey == syncKey.lowercased(),
              let senderId = frame["sender_id"] as? String,
              let envStr = frame["envelope"] as? String,
              let envData = SyncCrypto.base64UrlDecode(envStr) else { return false }
        let aad = Data("lan:\(keys.lanSpaceId):\(syncKey)".utf8)
        guard let (plain, _) = try? SyncCrypto.openEnvelope(envelope: envData, encKey: keys.encKey, aadBuilder: { _ in aad }),
              let body = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              Self.jsonInt(body["protocol_version"]) == 2,
              let kindRaw = body["kind"] as? String,
              let kind = ClipboardKind(rawValue: kindRaw),
              let content = body["content"] as? String,
              let contentHash = body["content_hash"] as? String, !contentHash.isEmpty,
              let sourceRevision = body["source_revision"] as? String,
              SyncCrypto.isCanonicalUUIDv7(sourceRevision),
              let contentDeviceId = body["content_device_id"] as? String, !contentDeviceId.isEmpty,
              let contentDeviceName = body["content_device_name"] as? String,
              let updatedByDeviceId = body["updated_by_device_id"] as? String, !updatedByDeviceId.isEmpty,
              let platform = body["platform"] as? String,
              ["macos", "windows", "android"].contains(platform),
              let createdValue = body["created_at"] as? String,
              let updatedValue = body["updated_at"] as? String,
              let metaUpdatedValue = body["meta_updated_at"] as? String,
              let createdAt = Database.parseTimestamp(createdValue),
              let updatedAt = Database.parseTimestamp(updatedValue),
              let metaUpdatedAt = Database.parseTimestamp(metaUpdatedValue) else { return false }

        let subKind = (body["sub_kind"] as? String).flatMap(ClipboardSubKind.init(rawValue:))
        let richContent = body["rich_content"] as? String
        if kind == .text, subKind == .html || subKind == .rtf {
            guard let richContent, !richContent.isEmpty else { return false }
        } else if richContent != nil {
            return false
        }
        let searchText = body["search_text"] as? String
        if kind == .text, searchText == nil { return false }
        let deletedAt: Date?
        if let value = body["deleted_at"] as? String {
            guard let parsed = Database.parseTimestamp(value) else { return false }
            deletedAt = parsed
        } else {
            deletedAt = nil
        }
        let item = ClipboardItem(
            id: syncKey,
            syncKey: syncKey,
            kind: kind,
            subKind: subKind,
            groupId: body["group_id"] as? String,
            sourceAppId: body["source_app_id"] as? String,
            sourceAppName: body["source_app_name"] as? String,
            sourceAppIconHash: body["source_app_icon_hash"] as? String,
            sourceAppAccentStart: (body["source_app_accent_start"] as? String) ?? "#2B8FF7",
            sourceAppAccentEnd: (body["source_app_accent_end"] as? String) ?? "#1B80F4",
            sourceRevision: sourceRevision,
            contentDeviceId: contentDeviceId,
            contentDeviceName: contentDeviceName,
            updatedByDeviceId: updatedByDeviceId,
            content: content,
            richContent: richContent,
            contentHash: contentHash,
            perceptualHash: body["perceptual_hash"] as? String,
            summary: (body["summary"] as? String) ?? String(content.prefix(256)),
            textCharCount: Self.jsonInt(body["text_char_count"]) ?? content.count,
            searchText: searchText,
            fileTypes: body["file_types"] as? String,
            sizeBytes: Self.jsonInt64(body["size_bytes"]) ?? Int64(content.utf8.count),
            width: Self.jsonInt(body["width"]),
            height: Self.jsonInt(body["height"]),
            thumbnailFile: body["thumbnail_file"] as? String,
            useCount: Self.jsonInt(body["use_count"]) ?? 0,
            isFavorite: (body["is_favorite"] as? Bool) ?? false,
            isPinned: (body["is_pinned"] as? Bool) ?? false,
            isSensitive: (body["is_sensitive"] as? Bool) ?? false,
            note: body["note"] as? String,
            blobId: body["blob_id"] as? String,
            remoteFileState: body["remote_file_state"] as? String,
            platform: platform,
            createdAt: createdAt,
            updatedAt: updatedAt,
            metaUpdatedAt: metaUpdatedAt,
            deletedAt: deletedAt,
            syncFacts: SyncItemFacts(lanAckedPeers: [senderId], hubAckedSeq: nil, blobLocalReady: true, blobHubReady: false, lastError: nil)
        )
        guard let onRemoteItemReceived else { return false }
        let committed = onRemoteItemReceived(item, senderId)
        if !committed {
            Self.logger.error("LAN 入站条目未提交，拒绝 ACK：\(syncKey, privacy: .public)")
        }
        return committed
    }

    nonisolated private static func jsonInt(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    nonisolated private static func jsonInt64(_ value: Any?) -> Int64? {
        (value as? NSNumber)?.int64Value
    }

    // MARK: - Go Hub WebSocket (Lane 1)

    private func connectHub() {
        guard let keys else { return }
        let settings = settingsProvider()
        let wsUrlStr = settings.hubUrl
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/ws"
        guard let url = URL(string: wsUrlStr) else { return }

        var req = URLRequest(url: url)
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        req.setValue(keys.lanSpaceId, forHTTPHeaderField: "X-Space-Id")
        if let token = SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let task = URLSession.shared.webSocketTask(with: req)
        self.wsTask = task
        task.resume()
        receiveHubLoop(task)
    }

    private func disconnectHub() {
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        hubConnected = false
    }

    private func receiveHubLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    self.hubConnected = true
                    self.reconnectDelayIndex = 0
                    if case .string(let text) = message,
                       let data = text.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       obj["type"] as? String == "hello",
                       let seq = obj["latest_seq"] as? Int64 {
                        self.hubLatestSeq = seq
                    }
                    self.receiveHubLoop(task)
                case .failure:
                    self.hubConnected = false
                    self.scheduleHubReconnect()
                }
            }
        }
    }

    private func scheduleHubReconnect() {
        let delay = backoffSeconds[min(reconnectDelayIndex, backoffSeconds.count - 1)]
        reconnectDelayIndex = min(reconnectDelayIndex + 1, backoffSeconds.count - 1)
        Task {
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            await MainActor.run {
                let s = self.settingsProvider()
                if s.syncEnabled && s.cloudEnabled && !s.hubUrl.isEmpty {
                    self.connectHub()
                }
            }
        }
    }

    // MARK: - Push Item to LAN Peers & Go Hub

    public func enqueueItemSync(_ item: ClipboardItem) {
        let settings = settingsProvider()
        guard settings.syncEnabled, let keys else { return }
        if item.isSensitive && !settings.syncSensitive { return }

        var body: [String: Any] = [
            "protocol_version": 2,
            "kind": item.kind.rawValue,
            "content": item.content,
            "content_hash": item.contentHash,
            "source_revision": item.sourceRevision,
            "content_device_id": item.contentDeviceId,
            "content_device_name": item.contentDeviceName,
            "updated_by_device_id": item.updatedByDeviceId,
            "summary": item.summary,
            "text_char_count": item.textCharCount,
            "size_bytes": item.sizeBytes,
            "use_count": item.useCount,
            "is_favorite": item.isFavorite,
            "is_pinned": item.isPinned,
            "is_sensitive": item.isSensitive,
            "platform": item.platform,
            "created_at": Database.timestamp(item.createdAt),
            "updated_at": Database.timestamp(item.updatedAt),
            "meta_updated_at": Database.timestamp(item.metaUpdatedAt)
        ]
        if let value = item.subKind?.rawValue { body["sub_kind"] = value }
        if let value = item.groupId { body["group_id"] = value }
        if let value = item.sourceAppId { body["source_app_id"] = value }
        if let value = item.sourceAppName { body["source_app_name"] = value }
        if let value = item.sourceAppIconHash { body["source_app_icon_hash"] = value }
        body["source_app_accent_start"] = item.sourceAppAccentStart
        body["source_app_accent_end"] = item.sourceAppAccentEnd
        if let value = item.richContent { body["rich_content"] = value }
        if let value = item.perceptualHash { body["perceptual_hash"] = value }
        if let value = item.searchText { body["search_text"] = value }
        if let value = item.fileTypes { body["file_types"] = value }
        if let value = item.width { body["width"] = value }
        if let value = item.height { body["height"] = value }
        if let value = item.thumbnailFile { body["thumbnail_file"] = value }
        if let value = item.note { body["note"] = value }
        if let value = item.blobId { body["blob_id"] = value }
        if let value = item.remoteFileState { body["remote_file_state"] = value }
        if let value = item.deletedAt { body["deleted_at"] = Database.timestamp(value) }
        guard JSONSerialization.isValidJSONObject(body),
              let plain = try? JSONSerialization.data(withJSONObject: body) else { return }

        // 1. 局域网直连推送给所有同空间在线设备
        if settings.lanEnabled && !sameSpaceEndpoints.isEmpty {
            let expectedSpaceId = activeSpaceId
            let expectedKeyEpoch = activeKeyEpoch
            let lanAad = Data("lan:\(keys.lanSpaceId):\(item.syncKey)".utf8)
            if let lanSealed = try? SyncCrypto.sealEnvelope(plaintext: plain, encKey: keys.encKey, aad: lanAad, flags: 0) {
                let lanFrame = SendableFrame([
                    "type": "lan_item",
                    "protocol_version": 2,
                    "space_id": expectedSpaceId,
                    "key_epoch": expectedKeyEpoch,
                    "sync_key": item.syncKey,
                    "sender_id": deviceId,
                    "envelope": SyncCrypto.base64UrlEncode(lanSealed)
                ])
                for (peerId, endpoint) in sameSpaceEndpoints {
                    let conn = NWConnection(to: endpoint, using: .tcp)
                    conn.stateUpdateHandler = { [weak self] state in
                        if case .ready = state {
                            Self.sendFrame(lanFrame.value, over: conn) { err in
                                if err == nil {
                                    Self.receiveFrame(over: conn) { response in
                                        if response?.value["type"] as? String == "ack",
                                           Self.jsonInt(response?.value["protocol_version"]) == 2,
                                           response?.value["space_id"] as? String == expectedSpaceId,
                                           Self.jsonInt(response?.value["key_epoch"]) == expectedKeyEpoch {
                                            Task { @MainActor in
                                                self?.onLanPeerAcked?(item.syncKey, peerId)
                                            }
                                        }
                                        conn.cancel()
                                    }
                                } else {
                                    conn.cancel()
                                }
                            }
                        } else if case .failed = state {
                            conn.cancel()
                        }
                    }
                    conn.start(queue: .global(qos: .utility))
                }
            }
        }

        // 2. 云端 Go Hub 推送（如已启用并连接）
        if let task = wsTask, hubConnected {
            let aad = Data("event:\(keys.lanSpaceId):\(item.syncKey):upsert_item:0".utf8)
            if let sealed = try? SyncCrypto.sealEnvelope(plaintext: plain, encKey: keys.encKey, aad: aad, flags: 0) {
                let frame: [String: Any] = [
                    "type": "push_event",
                    "event_id": UUID().uuidString.lowercased(),
                    "sync_key": item.syncKey,
                    "op_type": "upsert_item",
                    "envelope": SyncCrypto.base64UrlEncode(sealed)
                ]
                if let json = try? JSONSerialization.data(withJSONObject: frame),
                   let str = String(data: json, encoding: .utf8) {
                    task.send(.string(str)) { _ in }
                }
            }
        }
    }

    // MARK: - 4-Byte Length-Prefixed JSON Frame Transport

    private nonisolated static func sendFrame(
        _ obj: [String: Any],
        over conn: NWConnection,
        completion: @escaping @Sendable (Error?) -> Void
    ) {
        guard let payload = try? JSONSerialization.data(withJSONObject: obj) else {
            completion(NSError(domain: "PurePaste.LAN", code: 1))
            return
        }
        var len = UInt32(payload.count).bigEndian
        var packet = Data(bytes: &len, count: 4)
        packet.append(payload)
        conn.send(content: packet, completion: .contentProcessed { err in
            completion(err)
        })
    }

    private nonisolated static func receiveFrame(
        over conn: NWConnection,
        completion: @escaping @Sendable (SendableFrame?) -> Void
    ) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, _, err in
            guard err == nil, let header, header.count == 4 else {
                completion(nil)
                return
            }
            let length = Int(header.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian })
            guard length > 0 && length <= 16 * 1024 * 1024 else {
                completion(nil)
                return
            }
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, err2 in
                guard err2 == nil, let body,
                      let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                    completion(nil)
                    return
                }
                completion(SendableFrame(obj))
            }
        }
    }
}
