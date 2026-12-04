import Foundation
import Network
import CryptoKit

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

/// macOS 原生双模同步引擎：
/// - 局域网 mDNS 自动发现（Network.framework `_purepaste._tcp` + TXT 记录解析 + 稳定端口）；
/// - 局域网免扫码 6 位比对码配对 & 配对码导入导出；
/// - 局域网 AES-256-GCM 端到端加密直传；
/// - 自建 Go Hub WebSocket 长连接与指数退避重连。
@MainActor
public final class SyncEngine: ObservableObject {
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
    private var keys: DerivedKeys?
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var wsTask: URLSessionWebSocketTask?
    private var sameSpaceEndpoints: [String: NWEndpoint] = [:]
    private var reconnectDelayIndex = 0
    private let backoffSeconds: [UInt64] = [2, 5, 15, 30, 60, 300]

    public var settingsProvider: () -> AppSettings
    public var onRemoteItemReceived: ((ClipboardItem, String) -> Void)?
    public var onLanPeerAcked: ((String, String) -> Void)?
    public var onPairingConfigApplied: ((String?) -> Void)?

    public init(deviceId: String, settingsProvider: @escaping () -> AppSettings) {
        self.deviceId = deviceId
        self.deviceName = Host.current().localizedName ?? "Mac"
        self.settingsProvider = settingsProvider
        self.localLanPort = SyncCrypto.stableLanPort(deviceId: deviceId)
        ensureGroupKey()
    }

    private func ensureGroupKey() {
        let keyData: Data
        if let existing = SyncCrypto.loadSecret(account: "group_key"), existing.count == 32 {
            keyData = existing
        } else {
            keyData = SyncCrypto.generateGroupKey()
            try? SyncCrypto.saveSecret(account: "group_key", data: keyData)
        }
        self.keys = try? SyncCrypto.deriveKeys(groupKey: keyData)
    }

    public func currentSpaceIdShort() -> String {
        guard let sid = keys?.lanSpaceId else { return "-" }
        return String(sid.prefix(8))
    }

    public func pairingQrPayload() -> String {
        guard let keyData = SyncCrypto.loadSecret(account: "group_key") else { return "" }
        let settings = settingsProvider()
        let hubToken = SyncCrypto.loadSecret(account: "hub_token").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var payload: [String: Any] = [
            "v": 1,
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
              let keyStr = obj["group_key"] as? String,
              let keyData = SyncCrypto.base64UrlDecode(keyStr),
              keyData.count == 32 else {
            return "配对码格式无效，请检查是否完整复制"
        }
        do {
            try SyncCrypto.saveSecret(account: "group_key", data: keyData)
            self.keys = try SyncCrypto.deriveKeys(groupKey: keyData)
            if let token = obj["hub_token"] as? String, !token.isEmpty {
                try? SyncCrypto.saveSecret(account: "hub_token", data: Data(token.utf8))
            }
            let hubUrl = obj["hub_url"] as? String
            onPairingConfigApplied?(hubUrl)
            reconnectNow()
            return nil
        } catch {
            return "保存密钥失败：\(error.localizedDescription)"
        }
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
                "v": "1",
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
                if let v = txt["did"], !v.isEmpty { did = v }
                if let v = txt["name"], !v.isEmpty { name = v }
                if let v = txt["plat"], !v.isEmpty { plat = v }
                if let v = txt["sid"], !v.isEmpty { sid = v }
                if let v = txt["port"], let p = Int(v) { port = p }
            }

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
                    Self.receiveFrame(over: conn) { resp in
                        Task { @MainActor in
                            defer { conn.cancel() }
                            guard let self else { return }
                            guard let resp, let type = resp["type"] as? String else {
                                self.joinAttempt?.state = "failed"
                                self.joinAttempt?.lastError = "对端未响应配对请求"
                                return
                            }
                            if type == "pair_approve",
                               let keyStr = resp["group_key"] as? String,
                               let keyData = SyncCrypto.base64UrlDecode(keyStr),
                               keyData.count == 32 {
                                try? SyncCrypto.saveSecret(account: "group_key", data: keyData)
                                self.keys = try? SyncCrypto.deriveKeys(groupKey: keyData)
                                if let token = resp["hub_token"] as? String, !token.isEmpty {
                                    try? SyncCrypto.saveSecret(account: "hub_token", data: Data(token.utf8))
                                }
                                let hubUrl = resp["hub_url"] as? String
                                self.onPairingConfigApplied?(hubUrl)
                                self.joinAttempt?.state = "approved"
                                self.reconnectNow()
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
              let keyData = SyncCrypto.loadSecret(account: "group_key") else { return }
        let settings = settingsProvider()
        let hubToken = SyncCrypto.loadSecret(account: "hub_token").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var resp: [String: Any] = [
            "type": "pair_approve",
            "request_id": req.requestId,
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
        Self.sendFrame(["type": "pair_reject", "request_id": req.requestId, "reason": "用户已拒绝"], over: conn) { _ in
            conn.cancel()
        }
        incomingPairRequest = nil
    }

    // MARK: - 局域网 TCP 入站帧处理（配对请求 + 端到端加密剪贴板条目）

    private func handleIncomingLanConnection(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .utility))
        Self.receiveFrame(over: conn) { [weak self] frame in
            Task { @MainActor in
                guard let self, let frame, let type = frame["type"] as? String else {
                    conn.cancel()
                    return
                }
                switch type {
                case "pair_request":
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
                    self.handleIncomingLanItem(frame)
                    Self.sendFrame(["type": "ack", "device_id": self.deviceId], over: conn) { _ in
                        conn.cancel()
                    }
                default:
                    conn.cancel()
                }
            }
        }
    }

    private func handleIncomingLanItem(_ frame: [String: Any]) {
        guard let keys,
              let syncKey = frame["sync_key"] as? String,
              let senderId = frame["sender_id"] as? String,
              let envStr = frame["envelope"] as? String,
              let envData = SyncCrypto.base64UrlDecode(envStr) else { return }
        let aad = Data("lan:\(keys.lanSpaceId):\(syncKey)".utf8)
        guard let (plain, _) = try? SyncCrypto.openEnvelope(envelope: envData, encKey: keys.encKey, aadBuilder: { _ in aad }),
              let body = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let kindRaw = body["kind"] as? String,
              let kind = ClipboardKind(rawValue: kindRaw),
              let content = body["content"] as? String else { return }

        let now = Date()
        let contentHash = (body["content_hash"] as? String) ?? SyncCrypto.sha256Hex(Data("\(kindRaw):\(content)".utf8))
        let item = ClipboardItem(
            id: UUID().uuidString.lowercased(),
            syncKey: syncKey,
            kind: kind,
            subKind: (body["sub_kind"] as? String).flatMap(ClipboardSubKind.init(rawValue:)),
            groupId: nil,
            sourceAppId: nil,
            sourceAppName: body["source_app_name"] as? String,
            sourceAppIconHash: nil,
            sourceAppAccentStart: "#2B8FF7",
            sourceAppAccentEnd: "#1B80F4",
            contentDeviceId: (body["content_device_id"] as? String) ?? senderId,
            contentDeviceName: (body["content_device_name"] as? String) ?? "局域网设备",
            updatedByDeviceId: senderId,
            content: content,
            contentHash: contentHash,
            perceptualHash: body["perceptual_hash"] as? String,
            summary: (body["summary"] as? String) ?? String(content.prefix(256)),
            textCharCount: content.count,
            fileTypes: nil,
            sizeBytes: Int64(content.utf8.count),
            width: nil,
            height: nil,
            thumbnailFile: nil,
            useCount: 0,
            isFavorite: (body["is_favorite"] as? Bool) ?? false,
            isPinned: (body["is_pinned"] as? Bool) ?? false,
            isSensitive: (body["is_sensitive"] as? Bool) ?? false,
            note: body["note"] as? String,
            blobId: nil,
            remoteFileState: nil,
            platform: (body["platform"] as? String) ?? "unknown",
            createdAt: now,
            updatedAt: now,
            metaUpdatedAt: now,
            syncFacts: SyncItemFacts(lanAckedPeers: [senderId], hubAckedSeq: nil, blobLocalReady: true, blobHubReady: false, lastError: nil)
        )
        onRemoteItemReceived?(item, senderId)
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
        if let tokenData = SyncCrypto.loadSecret(account: "hub_token"),
           let token = String(data: tokenData, encoding: .utf8), !token.isEmpty {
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

        let body: [String: Any] = [
            "kind": item.kind.rawValue,
            "sub_kind": item.subKind?.rawValue as Any,
            "content": item.content,
            "content_hash": item.contentHash,
            "perceptual_hash": item.perceptualHash as Any,
            "content_device_id": item.contentDeviceId,
            "content_device_name": item.contentDeviceName,
            "updated_by_device_id": item.updatedByDeviceId,
            "source_app_name": item.sourceAppName as Any,
            "summary": item.summary,
            "is_favorite": item.isFavorite,
            "is_pinned": item.isPinned,
            "is_sensitive": item.isSensitive,
            "note": item.note as Any,
            "platform": item.platform
        ]
        guard let plain = try? JSONSerialization.data(withJSONObject: body) else { return }

        // 1. 局域网直连推送给所有同空间在线设备
        if settings.lanEnabled && !sameSpaceEndpoints.isEmpty {
            let lanAad = Data("lan:\(keys.lanSpaceId):\(item.syncKey)".utf8)
            if let lanSealed = try? SyncCrypto.sealEnvelope(plaintext: plain, encKey: keys.encKey, aad: lanAad, flags: 0) {
                let lanFrame: [String: Any] = [
                    "type": "lan_item",
                    "sync_key": item.syncKey,
                    "sender_id": deviceId,
                    "envelope": SyncCrypto.base64UrlEncode(lanSealed)
                ]
                for (peerId, endpoint) in sameSpaceEndpoints {
                    let conn = NWConnection(to: endpoint, using: .tcp)
                    conn.stateUpdateHandler = { [weak self] state in
                        if case .ready = state {
                            Self.sendFrame(lanFrame, over: conn) { err in
                                if err == nil {
                                    Self.receiveFrame(over: conn) { resp in
                                        if resp?["type"] as? String == "ack" {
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

    private nonisolated static func sendFrame(_ obj: [String: Any], over conn: NWConnection, completion: @escaping (Error?) -> Void) {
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

    private nonisolated static func receiveFrame(over conn: NWConnection, completion: @escaping ([String: Any]?) -> Void) {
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
                completion(obj)
            }
        }
    }
}
