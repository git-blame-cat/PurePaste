import AppKit
import CryptoKit
import Foundation
import Network
import NIOHTTP1
import OSLog

public struct NearbyLanDevice: Identifiable, @unchecked Sendable {
    public var id: String { deviceId }
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let spaceId: String
    public let port: Int
    public let isSameSpace: Bool
    public let endpoint: NWEndpoint
    public let tlsSPKIPin: String?
}

public struct NearbyJoinAttempt: Identifiable, Sendable {
    public var id: String { requestId }
    public let requestId: String
    public let targetDeviceId: String
    public let targetDeviceName: String
    public var comparisonCode: String
    public var state: String
    public var lastError: String?
}

public struct IncomingPairRequest: Identifiable, Sendable {
    public var id: String { requestId }
    public let requestId: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public var comparisonCode: String
    public let tlsSPKIPin: String
}

public struct KeyRotationPlan: Sendable {
    public let spaceId: String
    public let fromEpoch: Int
    public let toEpoch: Int
    public let deliveredDeviceNames: [String]
    public let missedDeviceNames: [String]
    public let hubTokenRotated: Bool

    public var summary: String {
        var parts = ["密钥已轮换至 epoch \(toEpoch)"]
        if !deliveredDeviceNames.isEmpty { parts.append("已送达：\(deliveredDeviceNames.joined(separator: "、"))") }
        if !missedDeviceNames.isEmpty { parts.append("未送达设备需重新配对：\(missedDeviceNames.joined(separator: "、"))") }
        if hubTokenRotated { parts.append("请同步将 Go Hub 的 HUB_TOKEN 替换为新值") }
        return parts.joined(separator: "\n")
    }
}

public struct HubCredentialCheckResult: Sendable {
    public let health: HubHealth
    public let devices: HubDevicesResponse
}

public enum HubCredentialCheckError: LocalizedError, Sendable {
    case invalidToken
    case spaceMismatch
    case keyEpochMismatch
    case invalidIdentity
    case deviceRevoked
    case authenticatedEndpointUnavailable
    case forbidden(String)

    public var errorDescription: String? {
        switch self {
        case .invalidToken: "Hub 拒绝当前访问凭证，请检查客户端 Token 与服务端 HUB_TOKEN 是否一致"
        case .spaceMismatch: "当前同步空间与 Hub 配置空间不一致"
        case .keyEpochMismatch: "当前密钥代次与 Hub 配置不一致；轮换后请同步更新 Hub 配置"
        case .invalidIdentity: "Hub 拒绝当前空间、设备或密钥代次认证头"
        case .deviceRevoked: "当前设备已被 Hub 撤销，请由已授权设备重新批准"
        case .authenticatedEndpointUnavailable: "Hub 可访问但缺少 v2 鉴权设备快照接口，请升级 Hub"
        case .forbidden(let code): "Hub 拒绝当前空间凭证（\(code)）"
        }
    }
}

private struct HubApplyBody: Encodable {
    let protocolVersion = 2
    let acks: [EventAck]
    enum CodingKeys: String, CodingKey { case protocolVersion = "protocol_version"; case acks }
}

private struct LANBackfillPage: Codable {
    struct Entry: Codable { let hubSeq: Int64; let record: EventRecord; enum CodingKeys: String, CodingKey { case hubSeq = "hub_seq"; case record } }
    let protocolVersion = 2
    let events: [Entry]
    let nextSeq: Int64
    let hasMore: Bool
    let latestSeq: Int64
    let minAvailableSeq: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case events; case nextSeq = "next_seq"; case hasMore = "has_more"
        case latestSeq = "latest_seq"; case minAvailableSeq = "min_available_seq"
    }
}

@MainActor
public final class SyncEngine: ObservableObject {
    nonisolated private static let logger = Logger(subsystem: "com.purepaste.app", category: "sync-v2")

    @Published public var lanPeers: [SyncPeer] = []
    @Published public var nearbyDevices: [NearbyLanDevice] = []
    @Published public var lanScanning = false
    @Published public var lanStatusText = "局域网同步未启用"
    @Published public var joinAttempt: NearbyJoinAttempt?
    @Published public var incomingPairRequest: IncomingPairRequest?
    @Published public var transfers: [TransferTask] = []
    @Published public var hubConnected = false
    @Published public var hubLatestSeq: Int64 = 0
    @Published public var localLanPort: UInt16 = 0
    @Published public var lanNetworkDetails = "正在读取网络接口…"

    private let db: Database
    private let deviceId: String
    private let deviceName: String
    private let identity: DeviceIdentity
    private let identityPin: String
    private let lanClient: LANHTTPClient
    private let lanWebSocketClient: LANWebSocketClient
    private let lanBlobStore: LANBlobStore
    private let blobService: BlobTransferService
    private let pairing: PairingCoordinator
    private var activeSpaceId: String
    private var activeKeyEpoch: Int
    private var keys: DerivedKeys
    private var browser: NWBrowser?
    private var lanServer: LANHTTPServer?
    private var lanGeneration: UInt64 = 0
    private var routeGeneration: [String: UInt64] = [:]
    private var routes: [String: NearbyLanDevice] = [:]
    private var lanBackfillTasks: [String: Task<Void, Never>] = [:]
    private var lanBackfillTargets: [String: Int64] = [:]
    private var lanBackfillGenerations: [String: UInt64] = [:]
    private var bufferedLANEvents: [String: [Int64: EventRecord]] = [:]
    private var pendingJoinDevice: NearbyLanDevice?
    private var pendingJoinReplaceExistingSpace = false
    private var hub: HubClient?
    private var hubGeneration: UInt64 = 0
    private var hubReconnectTask: Task<Void, Never>?
    private var hubBackfillTask: Task<Void, Never>?
    private var hubBackfillTarget: Int64 = 0
    private var dispatchTask: Task<Void, Never>?
    private var dispatchRetryTask: Task<Void, Never>?
    private var dispatchRetryDeadline: Date?
    private var applyAckRetryTask: Task<Void, Never>?
    private var applyAckRetryDeadline: Date?
    private var reconnectDelayIndex = 0
    private let backoffSeconds = [2, 5, 15, 30, 60, 300]
    private var bufferedHubEvents: [Int64: EventRecord] = [:]
    private var blobPreparationInFlight = Set<String>()
    private var blobRouteRetryTask: Task<Void, Never>?
    private var blobRouteRetryDeadline: Date?
    private var pairingConfirmInFlight = Set<String>()
    private var pairingJoinTasks: [String: Task<Void, Never>] = [:]
    private var pairingConfirmRetryTask: Task<Void, Never>?
    private var sourceIconTask: Task<Void, Never>?
    private var sourceIconRetryTask: Task<Void, Never>?
    private var sourceIconMaintenance = false
    private var rotationInFlight = false
    private let pathMonitor = NWPathMonitor()
    private var wakeObserver: NSObjectProtocol?

    public var settingsProvider: () -> AppSettings {
        didSet { configureOutboxPolicy() }
    }

    /// 旧 3A 调用面保留源码兼容；v2 已在引擎内原子提交，不再由回调负责落库。
    public var onRemoteItemReceived: ((ClipboardItem, String) -> Bool)?
    public var onLanPeerAcked: ((String, String) -> Void)?
    public var onPairingConfigApplied: ((String?) -> Void)?
    public var onRotationHubURLReceived: ((String) -> Void)?
    /// 严格发生在对应 ACK 已发送成功之后，用于 UI 刷新与可选剪贴板写回。
    public var onCommittedRemoteItem: ((ClipboardItem) -> Void)?

    public init(db: Database, deviceId: String, settingsProvider: @escaping () -> AppSettings) throws {
        self.db = db
        self.deviceId = deviceId.lowercased()
        self.deviceName = Host.current().localizedName ?? "Mac"
        self.settingsProvider = settingsProvider
        let state = try db.loadOrCreateLocalSyncState(spaceName: "\(Host.current().localizedName ?? "Mac") 的同步空间")
        activeSpaceId = state.spaceId
        activeKeyEpoch = state.keyEpoch
        if SyncCrypto.loadGroupKey(spaceId: state.spaceId, keyEpoch: state.keyEpoch) == nil {
            try SyncCrypto.saveGroupKey(SyncCrypto.generateGroupKey(), spaceId: state.spaceId, keyEpoch: state.keyEpoch)
        }
        guard let groupKey = SyncCrypto.loadGroupKey(spaceId: state.spaceId, keyEpoch: state.keyEpoch) else {
            throw SyncCryptoError.invalidGroupKey
        }
        keys = try SyncCrypto.deriveKeys(groupKey: groupKey, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch)
        identity = try SyncCrypto.loadOrCreateDeviceIdentity(deviceId: deviceId)
        identityPin = try SyncCrypto.certificateSPKIPin(identity.certificate)
        lanClient = LANHTTPClient(identity: identity)
        lanWebSocketClient = LANWebSocketClient(identity: identity)
        blobService = BlobTransferService(database: db)
        lanBlobStore = try LANBlobStore(dataDirectory: db.dataDir)
        pairing = PairingCoordinator(database: db, deviceId: deviceId, deviceName: Host.current().localizedName ?? "Mac", identityPin: identityPin)
        localLanPort = SyncCrypto.stableLanPort(deviceId: deviceId)
        configureOutboxPolicy()
        db.resetPostAckBlobDownloadNotificationsForRecovery()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.handleWake() } }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.compactMap { interface -> String? in
                switch interface.type {
                case .wifi: return "Wi‑Fi(\(interface.name))"
                case .wiredEthernet: return "有线网络(\(interface.name))"
                default: return nil
                }
            }
            let state = path.status == .satisfied ? "网络可用" : "网络不可用"
            let attributes = [path.isExpensive ? "计费网络" : nil, path.isConstrained ? "低数据模式" : nil]
                .compactMap { $0 }
            let detail = ([state] + interfaces + attributes).joined(separator: " · ")
            Task { @MainActor in self?.lanNetworkDetails = detail }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        Task { [weak self, blobService] in
            await blobService.setProgressHandler { [weak self] in
                await self?.refreshTransferSnapshot()
            }
        }
    }

    private func refreshTransferSnapshot() { transfers = db.listTransferTasks() }

    private func drainPostAckPublishIntents() {
        let autoDownloadLimit = Int64(settingsProvider().autoDownloadMaxMB) * 1_024 * 1_024
        if autoDownloadLimit > 0 {
            for intent in db.pendingPostAckBlobDownloadIntents()
                where intent.item.sizeBytes <= autoDownloadLimit {
                db.markPostAckBlobDownloadNotified(intent)
                Task { [weak self] in
                    guard let self else { return }
                    do { try await downloadRemoteBlob(syncKey: intent.syncKey) }
                    catch { db.resetPostAckBlobDownloadNotification(intent) }
                }
            }
        }
        for intent in db.readyPostAckPublishIntents() {
            onCommittedRemoteItem?(intent.item)
            db.completePostAckPublishIntent(intent)
        }
    }

    private func restoreIncomingPairingApproval() {
        let generation = lanGeneration
        Task { [weak self] in
            guard let self else { return }
            let summaries = (try? await pairing.recoverableIncomingRequests()) ?? []
            guard generation == lanGeneration,
                  settingsProvider().syncEnabled, settingsProvider().lanEnabled,
                  let summary = summaries.first,
                  let persisted = db.pairingPeer(requestId: summary.requestId, authenticatedEpoch: activeKeyEpoch) else { return }
            incomingPairRequest = .init(
                requestId: summary.requestId, deviceId: summary.deviceId, deviceName: summary.deviceName,
                platform: summary.platform, comparisonCode: summary.sasCode ?? "------",
                tlsSPKIPin: persisted.tlsSPKISHA256
            )
        }
    }

    private func configureOutboxPolicy() {
        let settings = settingsProvider()
        db.configureSyncOutbox(deviceId: deviceId, enabled: settings.syncEnabled, syncSensitive: settings.syncSensitive)
    }

    public func currentSpaceIdShort() -> String { String(activeSpaceId.prefix(8)) }
    public func currentHubToken() -> String { SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) ?? "" }
    public func updateHubToken(_ token: String) { try? SyncCrypto.saveHubToken(token, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) }

    public func pairingQrPayload() -> String {
        let settings = settingsProvider()
        let payload = PairingQRCode(
            protocolVersion: 2, requestId: UUID().uuidString.lowercased(), targetDeviceId: deviceId,
            targetTLSSPKISHA256: identityPin, host: "\(deviceName).local", port: Int(localLanPort),
            hubURL: settings.hubUrl.isEmpty ? nil : settings.hubUrl
        )
        return (try? JSONEncoder.protocolV2.encode(payload)).map(SyncCrypto.base64UrlEncode) ?? ""
    }

    public func importPairingPayload(_ raw: String) async throws {
        let qr = try await pairing.parseQRPayload(raw)
        guard let port = NWEndpoint.Port(rawValue: UInt16(qr.port)) else { throw ProtocolV2Error.invalidRecord("port") }
        let endpoint = NWEndpoint.hostPort(host: .name(qr.host, nil), port: port)
        let device = NearbyLanDevice(
            deviceId: qr.targetDeviceId, deviceName: qr.host, platform: "unknown", spaceId: "",
            port: qr.port, isSameSpace: false, endpoint: endpoint, tlsSPKIPin: qr.targetTLSSPKISHA256
        )
        pendingJoinDevice = device
        joinAttempt = .init(
            requestId: qr.requestId, targetDeviceId: device.deviceId, targetDeviceName: device.deviceName,
            comparisonCode: "------", state: "space_conflict",
            lastError: "二维码目标空间与本地关系未知；切换空间只清理旧同步路线，本地历史会完整保留"
        )
    }

    public func start() {
        applySettings()
    }

    /// 设置保存的唯一同步入口：策略刷新与 transport 生命周期在同一 MainActor 边界完成。
    public func applySettings() {
        applySettings(preservingPairingTasks: false)
    }

    private func applySettings(preservingPairingTasks: Bool) {
        configureOutboxPolicy()
        let settings = settingsProvider()
        guard settings.syncEnabled else { stop(); lanStatusText = "多端同步未开启"; return }
        if settings.lanEnabled {
            startLAN(cancelPairingTasks: !preservingPairingTasks)
        } else {
            stopLAN(cancelPairingTasks: !preservingPairingTasks)
            lanStatusText = "局域网直连已关闭"
        }
        if settings.cloudEnabled, !settings.hubUrl.isEmpty { connectHub() } else { disconnectHub(scheduleReconnect: false) }
        for key in db.pendingRemoteBlobKeys() { Task { try? await downloadRemoteBlob(syncKey: key) } }
        drainPostAckPublishIntents()
        restoreIncomingPairingApproval()
        retryPendingPairingConfirmations()
        kickDispatch()
        reconcileSourceIconRoutesForActiveEpoch()
        kickSourceIconDispatch()
    }

    public func stop() {
        stopLAN()
        disconnectHub(scheduleReconnect: false)
        dispatchTask?.cancel(); dispatchTask = nil
        dispatchRetryTask?.cancel(); dispatchRetryTask = nil; dispatchRetryDeadline = nil
        applyAckRetryTask?.cancel(); applyAckRetryTask = nil; applyAckRetryDeadline = nil
        blobRouteRetryTask?.cancel(); blobRouteRetryTask = nil; blobRouteRetryDeadline = nil
        sourceIconTask?.cancel(); sourceIconTask = nil
        sourceIconRetryTask?.cancel(); sourceIconRetryTask = nil
    }

    public func reconnectNow() {
        reconnectDelayIndex = 0
        hubReconnectTask?.cancel(); hubReconnectTask = nil
        stop(); start()
    }

    public func reconnectAllLANPeers() {
        for (peerId, route) in routes {
            routeGeneration[peerId, default: 0] &+= 1
            lanWebSocketClient.closePeer(peerId, resume: false)
            lanClient.cancelOutstandingRequests(for: peerId)
            try? db.requeueInflightDeliveries(targetScope: "peer:\(peerId)")
            startLANSession(peerId: peerId, route: route)
        }
        refreshNearbyDevices()
    }

    public func refreshNearbyDevices() {
        guard settingsProvider().syncEnabled, settingsProvider().lanEnabled else {
            stopLAN(); lanStatusText = "局域网直连已关闭"; return
        }
        startBrowser()
    }

    private func handleWake() {
        reconnectDelayIndex = 0
        db.resetOutboxRetryBackoff()
        db.resetApplyAckRetryBackoff()
        applyAckRetryTask?.cancel(); applyAckRetryTask = nil; applyAckRetryDeadline = nil
        if settingsProvider().syncEnabled { reconnectNow() }
    }

    private func startLAN(cancelPairingTasks: Bool = true) {
        stopLAN(cancelPairingTasks: cancelPairingTasks)
        let generation = lanGeneration
        let outboundHTTP = lanClient
        let outboundWebSocket = lanWebSocketClient
        let server = LANHTTPServer(
            deviceId: deviceId, deviceName: deviceName, spaceId: activeSpaceId, identity: identity,
            handler: { [weak self] request in
                guard let self else {
                    return .json(status: .serviceUnavailable, body: ProtocolV2.protocolError(code: "engine_stopped", message: "同步引擎已停止"))
                }
                return await self.handleLANRequest(request, serverGeneration: generation)
            },
            ready: { [weak self] port in
                Task { @MainActor in
                    guard let self, self.lanGeneration == generation else { return }
                    self.localLanPort = port
                    self.lanStatusText = "局域网在线 · TLS 端口 \(port) · Protocol v2"
                }
            },
            inbound: { [weak self] peerId, endpoint in
                Task { @MainActor in
                    guard let self, self.lanGeneration == generation else { return }
                    self.refreshInboundRoute(peerId: peerId, endpoint: endpoint)
                }
            },
            cancelOutboundDial: { peerId in
                outboundHTTP.cancelOutstandingRequests(for: peerId)
                outboundWebSocket.cancelOutboundDial(for: peerId)
            }
        )
        do { try server.start(preferredPort: SyncCrypto.stableLanPort(deviceId: deviceId)); lanServer = server }
        catch { lanStatusText = "TLS 监听失败：\(error.localizedDescription)" }
        startBrowser()
    }

    private func stopLAN(cancelPairingTasks: Bool = true) {
        lanGeneration &+= 1
        let stoppedPeers = Set(routes.keys).union(db.listSyncPeers().map(\.deviceId))
        for peerId in stoppedPeers {
            routeGeneration[peerId, default: 0] &+= 1
            lanClient.cancelOutstandingRequests(for: peerId)
            cancelLANBlobRoute(peerId: peerId, requeue: true)
        }
        browser?.cancel(); browser = nil
        lanServer?.stop(); lanServer = nil
        lanWebSocketClient.disconnectAll()
        lanBackfillTasks.values.forEach { $0.cancel() }; lanBackfillTasks = [:]
        lanBackfillTargets = [:]; lanBackfillGenerations = [:]
        if cancelPairingTasks {
            pairingJoinTasks.values.forEach { $0.cancel() }; pairingJoinTasks = [:]
        }
        pairingConfirmRetryTask?.cancel(); pairingConfirmRetryTask = nil
        bufferedLANEvents = [:]
        lanScanning = false; nearbyDevices = []; lanPeers = []; routes = [:]
        routeGeneration = routeGeneration.mapValues { $0 &+ 1 }
        incomingPairRequest = nil
    }

    private func startBrowser() {
        guard settingsProvider().lanEnabled else { return }
        browser?.cancel(); lanScanning = true
        let parameters = NWParameters.tcp; parameters.includePeerToPeer = true
        let value = NWBrowser(for: .bonjourWithTXTRecord(type: "_purepaste._tcp", domain: "local."), using: parameters)
        value.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .ready: self.lanScanning = false
                case .waiting(let error): self.lanScanning = false; self.lanStatusText = "本地网络扫描受限：\(error.localizedDescription)"
                case .failed(let error): self.lanScanning = false; self.lanStatusText = "局域网发现失败：\(error.localizedDescription)"
                default: break
                }
            }
        }
        value.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.consumeBrowseResults(results) }
        }
        value.start(queue: .global(qos: .utility)); browser = value
    }

    private func consumeBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard settingsProvider().lanEnabled else { stopLAN(); return }
        let paired = Dictionary(uniqueKeysWithValues: db.listSyncPeers().map { ($0.deviceId, $0) })
        var devices: [NearbyLanDevice] = []
        var online: [SyncPeer] = []
        var newRoutes: [String: NearbyLanDevice] = [:]
        for result in results {
            guard result.interfaces.contains(where: { $0.type == .wifi || $0.type == .wiredEthernet }) else { continue }
            guard case .bonjour(let txt) = result.metadata,
                  txt["v"] == "2", let did = txt["did"], did != deviceId,
                  let sid = txt["sid"], let name = txt["name"], let platform = txt["plat"],
                  let portString = txt["port"], let port = Int(portString), (1...65535).contains(port) else { continue }
            let same = sid == activeSpaceId
            let device = NearbyLanDevice(
                deviceId: did, deviceName: name, platform: platform, spaceId: sid, port: port,
                isSameSpace: same, endpoint: result.endpoint, tlsSPKIPin: paired[did]?.tlsSPKISHA256
            )
            devices.append(device)
            if same, let peer = paired[did], peer.revokedAt == nil, peer.authenticatedEpoch == activeKeyEpoch {
                newRoutes[did] = device
                online.append(.init(
                    deviceId: did, deviceName: name, platform: platform, lanHost: "局域网直连",
                    lanPort: port, isOnline: true, lastSeenAt: Date()
                ))
            }
        }
        nearbyDevices = devices.sorted { $0.deviceName < $1.deviceName }
        lanPeers = online.sorted { $0.deviceName < $1.deviceName }
        let oldRoutes = routes
        routes = newRoutes
        for removed in oldRoutes.keys where newRoutes[removed] == nil {
            routeGeneration[removed, default: 0] &+= 1
            lanWebSocketClient.closePeer(removed, resume: false)
            lanClient.cancelOutstandingRequests(for: removed)
            try? db.requeueInflightDeliveries(targetScope: "peer:\(removed)")
            cancelLANBlobRoute(peerId: removed, requeue: true)
        }
        for (peer, route) in newRoutes {
            let previous = oldRoutes[peer]
            let changed = previous == nil || previous?.port != route.port
                || String(describing: previous?.endpoint) != String(describing: route.endpoint)
            if changed {
                routeGeneration[peer, default: 0] &+= 1
                lanWebSocketClient.closePeer(peer, resume: false)
                lanClient.cancelOutstandingRequests(for: peer)
                try? db.requeueInflightDeliveries(targetScope: "peer:\(peer)")
                cancelLANBlobRoute(peerId: peer, requeue: true)
                startLANSession(peerId: peer, route: route)
            }
        }
        resumePendingBlobPreparation()
        retryPendingBlobRouteJobs()
        retryPendingPairingConfirmations()
        kickDispatch()
        reconcileSourceIconRoutesForActiveEpoch()
        kickSourceIconDispatch()
        Task { [weak self] in
            _ = try? await self?.resumePreparedKeyRotation(finalizeUnavailable: true)
        }
    }

    private func retryPendingPairingConfirmations() {
        for pending in db.pendingApplicantConfirmations() {
            let route = routes[pending.targetDeviceId]
            let persistedEndpoint: NWEndpoint? = {
                guard let host = pending.targetHost else { return nil }
                if host.hasPrefix("bonjour:"),
                   let data = SyncCrypto.base64UrlDecode(String(host.dropFirst("bonjour:".count))),
                   let fields = try? JSONDecoder().decode([String].self, from: data), fields.count == 3 {
                    return .service(name: fields[0], type: fields[1], domain: fields[2], interface: nil)
                }
                guard let rawPort = pending.targetPort,
                      let port = NWEndpoint.Port(rawValue: UInt16(rawPort)) else { return nil }
                return .hostPort(host: .init(host), port: port)
            }()
            guard let endpoint = route?.endpoint ?? persistedEndpoint,
                  route?.tlsSPKIPin == nil || route?.tlsSPKIPin == pending.targetTLSSPKISHA256,
                  pairingConfirmInFlight.insert(pending.requestId).inserted else { continue }
            Task { [weak self] in
                guard let self else { return }
                defer { pairingConfirmInFlight.remove(pending.requestId) }
                do {
                    let headers = HTTPHeaders([("X-PurePaste-Protocol", "2"), ("Content-Type", "application/json")])
                    let response = try await lanClient.request(
                        endpoint: endpoint, pinnedSPKI: pending.targetTLSSPKISHA256, method: .POST,
                        pathAndQuery: "/lan/v2/pair/confirm", headers: headers,
                        body: try JSONEncoder.protocolV2.encode(pending.body)
                    )
                    guard response.status == .ok else {
                        throw HubClientError.http(Int(response.status.code), "pair_confirm_failed")
                    }
                    db.finishApplicantConfirmation(requestId: pending.requestId, committed: true)
                } catch {
                    db.deferApplicantConfirmation(
                        requestId: pending.requestId, seconds: backoff(for: pending.attempts)
                    )
                }
                schedulePairingConfirmationRetry()
            }
        }
        schedulePairingConfirmationRetry()
    }

    private func schedulePairingConfirmationRetry() {
        guard let deadline = db.nextApplicantConfirmationRetryDate(), settingsProvider().syncEnabled else {
            pairingConfirmRetryTask?.cancel(); pairingConfirmRetryTask = nil; return
        }
        pairingConfirmRetryTask?.cancel()
        pairingConfirmRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.1, deadline.timeIntervalSinceNow))) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pairingConfirmRetryTask = nil
            self.retryPendingPairingConfirmations()
        }
    }

    private func refreshInboundRoute(peerId: String, endpoint: NWEndpoint?) {
        guard !peerId.isEmpty,
              let peer = db.listSyncPeers().first(where: { $0.deviceId == peerId && $0.revokedAt == nil }) else { return }
        // 入站 TCP 源端口不是监听端口；host 来自已认证连接，端口只信任 mDNS/TXT 广告。
        let host = Self.endpointHost(endpoint)
        let advertisedPort = routes[peerId]?.port ?? peer.lanPort
        routeGeneration[peerId, default: 0] &+= 1
        lanClient.cancelOutstandingRequests(for: peerId)
        lanWebSocketClient.closePeer(peerId, resume: true)
        try? db.requeueInflightDeliveries(targetScope: "peer:\(peerId)")
        cancelLANBlobRoute(peerId: peerId, requeue: true)
        if let advertisedPort, (1...65535).contains(advertisedPort) {
            try? db.refreshPeerRoute(deviceId: peerId, host: host, port: advertisedPort)
            let trustedHost = host ?? peer.lanHost
            let route: NearbyLanDevice?
            if let trustedHost, let port = NWEndpoint.Port(rawValue: UInt16(advertisedPort)) {
                route = .init(
                    deviceId: peer.deviceId, deviceName: peer.deviceName, platform: peer.platform,
                    spaceId: activeSpaceId, port: advertisedPort, isSameSpace: true,
                    endpoint: .hostPort(host: .init(trustedHost), port: port), tlsSPKIPin: peer.tlsSPKISHA256
                )
            } else { route = routes[peerId] }
            if let route {
                routes[peerId] = route
                startLANSession(peerId: peerId, route: route)
            }
        }
        kickDispatch()
    }

    private func cancelLANBlobRoute(peerId: String, requeue: Bool) {
        let targetScope = "peer:\(peerId)"
        Task { [weak self] in
            guard let self else { return }
            await blobService.cancel(targetScope: targetScope)
            if requeue { db.requeueBlobRouteJobs(targetScope: targetScope) }
        }
    }

    private func startLANSession(peerId: String, route: NearbyLanDevice) {
        guard let pin = route.tlsSPKIPin else { return }
        let generation = routeGeneration[peerId, default: 0]
        Task { [weak self] in
            guard let self else { return }
            do {
                let path = "/v2/ws"
                let auth = LANRequestAuthenticator(
                    deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, key: keys.lanAuthKey
                )
                try await lanWebSocketClient.connect(
                    endpoint: route.endpoint, pinnedSPKI: pin,
                    headers: auth.headers(method: .GET, pathAndQuery: path), peerId: peerId,
                    onText: { [weak self] data in await self?.handleLANWebSocketText(data, peerId: peerId, generation: generation) },
                    onResume: { [weak self] in await self?.resumeLANSession(peerId: peerId, generation: generation) }
                )
                guard routeGeneration[peerId, default: 0] == generation else {
                    lanWebSocketClient.closePeer(peerId, resume: false); return
                }
                startLANBackfill(peerId: peerId, route: route)
                kickDispatch()
                kickSourceIconDispatch()
            } catch {
                guard routeGeneration[peerId, default: 0] == generation else { return }
                Self.logger.error("LAN WSS 建连失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func resumeLANSession(peerId: String, generation: UInt64) async {
        guard routeGeneration[peerId, default: 0] == generation, let route = routes[peerId] else { return }
        try? db.requeueInflightDeliveries(targetScope: "peer:\(peerId)")
        startLANBackfill(peerId: peerId, route: route)
        do { try await lanWebSocketClient.resume(peerId: peerId) }
        catch { startLANSession(peerId: peerId, route: route) }
    }

    private func startLANBackfill(peerId: String, route: NearbyLanDevice, target: Int64? = nil) {
        let generation = routeGeneration[peerId, default: 0]
        if let target { lanBackfillTargets[peerId] = max(lanBackfillTargets[peerId] ?? 0, target) }
        if lanBackfillTasks[peerId] != nil, lanBackfillGenerations[peerId] == generation { return }
        lanBackfillTasks[peerId]?.cancel()
        lanBackfillGenerations[peerId] = generation
        lanBackfillTasks[peerId] = Task { [weak self] in
            guard let self, let pin = route.tlsSPKIPin else { return }
            defer {
                if self.lanBackfillGenerations[peerId] == generation {
                    self.lanBackfillTasks[peerId] = nil
                    self.lanBackfillGenerations[peerId] = nil
                }
            }
            do {
                var cursor = db.lanCursor(peerId: peerId)
                while !Task.isCancelled, routeGeneration[peerId, default: 0] == generation {
                    if let target = lanBackfillTargets[peerId], cursor >= target { break }
                    let path = "/v2/events?after=\(cursor)&limit=100"
                    let auth = LANRequestAuthenticator(
                        deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, key: keys.lanAuthKey
                    )
                    let response = try await lanClient.request(
                        endpoint: route.endpoint, pinnedSPKI: pin, method: .GET, pathAndQuery: path,
                        headers: auth.headers(method: .GET, pathAndQuery: path), dialKey: peerId
                    )
                    let page = try JSONDecoder.protocolV2.decode(LANBackfillPage.self, from: response.body)
                    guard page.protocolVersion == 2, page.minAvailableSeq >= 0,
                          page.latestSeq >= page.minAvailableSeq, page.nextSeq >= cursor,
                          page.nextSeq <= page.latestSeq else { throw ProtocolV2Error.invalidRecord("lan_backfill_page") }
                    if cursor < page.minAvailableSeq {
                        cursor = page.minAvailableSeq
                        try db.updateLanCursor(peerId: peerId, cursor: cursor)
                    }
                    let entries = page.events.filter { $0.hubSeq > cursor }.sorted(by: { $0.hubSeq < $1.hubSeq })
                    var expected = cursor + 1
                    for entry in entries {
                        guard entry.hubSeq == expected, entry.record.senderDeviceId == peerId,
                              entry.record.senderSeq == entry.hubSeq else {
                            throw ProtocolV2Error.invalidRecord("lan_backfill_sequence")
                        }
                        let (ack, item) = try processInbound(record: entry.record, hubSeq: nil, route: "peer_lan", peerId: deviceId)
                        try await sendLANWebSocketAck(ack, to: peerId)
                        try db.acknowledgePostAckPublishIntent(eventId: ack.eventId, routeScope: "peer:\(peerId)")
                        cursor = entry.hubSeq; expected += 1
                        try db.updateLanCursor(peerId: peerId, cursor: cursor)
                        _ = item
                        drainPostAckPublishIntents()
                    }
                    guard page.nextSeq >= (entries.last?.hubSeq ?? cursor), page.nextSeq <= page.latestSeq else {
                        throw ProtocolV2Error.invalidRecord("lan_backfill_cursor")
                    }
                    if entries.isEmpty {
                        guard cursor >= page.latestSeq || cursor >= (lanBackfillTargets[peerId] ?? page.latestSeq) else {
                            throw ProtocolV2Error.invalidRecord("lan_backfill_empty_gap")
                        }
                        break
                    }
                    if !page.hasMore && cursor >= page.latestSeq { break }
                }
                try await drainBufferedLANEvents(peerId: peerId, generation: generation)
            } catch {
                Self.logger.error("LAN 回补失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func sendLANWebSocketAck(_ ack: EventAck, to peerId: String) async throws {
        struct Frame: Encodable {
            let type = "ack"; let protocolVersion = 2; let ack: EventAck
            enum CodingKeys: String, CodingKey { case type; case protocolVersion = "protocol_version"; case ack }
        }
        try await lanWebSocketClient.sendText(JSONEncoder.protocolV2.encode(Frame(ack: ack)), to: peerId)
    }

    private func handleLANWebSocketText(_ data: Data, peerId: String, generation: UInt64) async {
        guard routeGeneration[peerId, default: 0] == generation else { return }
        do {
            switch try HubMessage.decode(data) {
            case .hello(let hello):
                guard hello.protocolVersion == 2, hello.cryptoProfile == 1,
                      hello.minAvailableSeq >= 0, hello.latestSeq >= hello.minAvailableSeq,
                      Database.parseTimestamp(hello.serverTime) != nil,
                      let route = routes[peerId] else { throw ProtocolV2Error.invalidRecord("lan_ws_hello") }
                startLANBackfill(peerId: peerId, route: route, target: hello.latestSeq)
            case .event(let sequence, let record):
                guard record.senderDeviceId == peerId, record.senderSeq == sequence else {
                    throw ProtocolV2Error.invalidRecord("lan_ws_sequence")
                }
                let cursor = db.lanCursor(peerId: peerId)
                if sequence > cursor + 1 {
                    bufferedLANEvents[peerId, default: [:]][sequence] = record
                    if let route = routes[peerId] { startLANBackfill(peerId: peerId, route: route, target: sequence - 1) }
                    return
                }
                let (ack, item) = try processInbound(record: record, hubSeq: nil, route: "peer_lan", peerId: deviceId)
                try await sendLANWebSocketAck(ack, to: peerId)
                try db.acknowledgePostAckPublishIntent(eventId: ack.eventId, routeScope: "peer:\(peerId)")
                if sequence == cursor + 1 { try db.updateLanCursor(peerId: peerId, cursor: sequence) }
                _ = item
                drainPostAckPublishIntents()
            case .ack(let ack):
                guard ack.route == "peer_lan", ack.peerDeviceId == peerId, ack.hubSeq == nil else {
                    throw ProtocolV2Error.invalidRecord("lan_ws_ack")
                }
                try db.applyOutboundAck(ack); onLanPeerAcked?(ack.syncKey, peerId); kickDispatch()
            case .pong, .recordsCleared, .disconnected, .ignored: break
            }
        } catch {
            Self.logger.error("LAN WSS 帧拒绝：\(error.localizedDescription, privacy: .public)")
            lanWebSocketClient.closePeer(peerId, resume: true)
            if let route = routes[peerId] { startLANBackfill(peerId: peerId, route: route) }
        }
    }

    private func drainBufferedLANEvents(peerId: String, generation: UInt64) async throws {
        while routeGeneration[peerId, default: 0] == generation {
            let next = db.lanCursor(peerId: peerId) + 1
            guard let record = bufferedLANEvents[peerId]?.removeValue(forKey: next) else {
                bufferedLANEvents[peerId] = bufferedLANEvents[peerId]?.filter { $0.key > next }
                return
            }
            let (ack, item) = try processInbound(record: record, hubSeq: nil, route: "peer_lan", peerId: deviceId)
            try await sendLANWebSocketAck(ack, to: peerId)
            try db.acknowledgePostAckPublishIntent(eventId: ack.eventId, routeScope: "peer:\(peerId)")
            try db.updateLanCursor(peerId: peerId, cursor: next)
            _ = item
            drainPostAckPublishIntents()
        }
    }

    private func handleLANServerWebSocketText(_ data: Data, peerId: String) async {
        do {
            switch try HubMessage.decode(data) {
            case .event(let sequence, let record):
                guard record.senderDeviceId == peerId, record.senderSeq == sequence else {
                    throw ProtocolV2Error.invalidRecord("lan_ws_sequence")
                }
                let cursor = db.lanCursor(peerId: peerId)
                if sequence > cursor + 1 {
                    bufferedLANEvents[peerId, default: [:]][sequence] = record
                    if let route = routes[peerId] {
                        startLANBackfill(peerId: peerId, route: route, target: sequence - 1)
                    }
                    return
                }
                let (ack, item) = try processInbound(record: record, hubSeq: nil, route: "peer_lan", peerId: deviceId)
                struct Frame: Encodable {
                    let type = "ack"; let protocolVersion = 2; let ack: EventAck
                    enum CodingKeys: String, CodingKey { case type; case protocolVersion = "protocol_version"; case ack }
                }
                guard let server = lanServer else { throw HubClientError.disconnected }
                try await server.sendWebSocketText(
                    try JSONEncoder.protocolV2.encode(Frame(ack: ack)), toPeer: peerId
                )
                try db.acknowledgePostAckPublishIntent(eventId: ack.eventId, routeScope: "peer:\(peerId)")
                if sequence == cursor + 1 { try db.updateLanCursor(peerId: peerId, cursor: sequence) }
                _ = item
                drainPostAckPublishIntents()
                try await drainBufferedLANEvents(peerId: peerId, generation: routeGeneration[peerId, default: 0])
            case .ack(let ack):
                guard ack.route == "peer_lan", ack.peerDeviceId == peerId, ack.hubSeq == nil else {
                    throw ProtocolV2Error.invalidRecord("lan_ws_ack")
                }
                try db.applyOutboundAck(ack); onLanPeerAcked?(ack.syncKey, peerId); kickDispatch()
            case .pong, .hello, .recordsCleared, .disconnected, .ignored: break
            }
        } catch {
            Self.logger.error("LAN WSS 服务端帧拒绝：\(error.localizedDescription, privacy: .public)")
            lanServer?.closeWebSockets(forPeer: peerId, resume: true)
        }
    }

    public func requestJoinNearbyDevice(_ device: NearbyLanDevice, replaceExistingSpace: Bool = false) {
        guard device.isSameSpace || replaceExistingSpace else {
            pendingJoinDevice = device
            joinAttempt = .init(
                requestId: UUID().uuidString.lowercased(), targetDeviceId: device.deviceId,
                targetDeviceName: device.deviceName, comparisonCode: "------", state: "space_conflict",
                lastError: "该设备属于其他同步空间，请明确选择“切换并加入”"
            )
            return
        }
        beginJoin(device, requestId: UUID().uuidString.lowercased(), replaceExistingSpace: replaceExistingSpace)
    }

    public func confirmPendingSpaceSwitch() {
        guard let attempt = joinAttempt, attempt.state == "space_conflict", let device = pendingJoinDevice else { return }
        beginJoin(device, requestId: attempt.requestId, replaceExistingSpace: true)
    }

    public func cancelPendingSpaceSwitch() {
        guard joinAttempt?.state == "space_conflict" else { return }
        pendingJoinDevice = nil; pendingJoinReplaceExistingSpace = false; joinAttempt = nil
    }

    private func beginJoin(_ device: NearbyLanDevice, requestId: String, replaceExistingSpace: Bool) {
        pendingJoinDevice = device
        pendingJoinReplaceExistingSpace = replaceExistingSpace
        joinAttempt = .init(
            requestId: requestId, targetDeviceId: device.deviceId, targetDeviceName: device.deviceName,
            comparisonCode: "------", state: "pending", lastError: nil
        )
        let generation = lanGeneration
        pairingJoinTasks[requestId]?.cancel()
        pairingJoinTasks[requestId] = Task { [weak self] in
            guard let self else { return }
            defer { if self.pairingJoinTasks[requestId] != nil { self.pairingJoinTasks[requestId] = nil } }
            do {
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                let body = try await pairing.beginApplicant(
                    requestId: requestId, targetDeviceId: device.deviceId, targetName: device.deviceName,
                    targetPin: device.tlsSPKIPin ?? "", replaceExistingSpace: replaceExistingSpace
                )
                let requestData = try JSONEncoder.protocolV2.encode(body)
                let requestHeaders = HTTPHeaders([("X-PurePaste-Protocol", "2"), ("Content-Type", "application/json")])
                let first = try await lanClient.request(
                    endpoint: device.endpoint, pinnedSPKI: device.tlsSPKIPin, method: .POST,
                    pathAndQuery: "/lan/v2/pair/request", headers: requestHeaders, body: requestData
                )
                guard generation == lanGeneration, !Task.isCancelled else { throw CancellationError() }
                guard first.status == .accepted, let observedPin = first.tlsPeerPin else { throw HubClientError.http(Int(first.status.code), "pair_request_failed") }
                pendingJoinDevice = .init(
                    deviceId: device.deviceId, deviceName: device.deviceName, platform: device.platform,
                    spaceId: device.spaceId, port: device.port, isSameSpace: false,
                    endpoint: device.endpoint, tlsSPKIPin: observedPin
                )
                let response = try JSONDecoder.protocolV2.decode(PairRequestResponse.self, from: first.body)
                let reveal = try await pairing.receiveRequestResponse(response, observedTLSPin: observedPin)
                let revealBody = try JSONEncoder.protocolV2.encode(reveal)
                let second = try await lanClient.request(
                    endpoint: device.endpoint, pinnedSPKI: observedPin, method: .POST,
                    pathAndQuery: "/lan/v2/pair/reveal", headers: requestHeaders, body: revealBody
                )
                guard generation == lanGeneration, !Task.isCancelled else { throw CancellationError() }
                guard second.status == .ok else { throw HubClientError.http(Int(second.status.code), "pair_reveal_failed") }
                let code = try await pairing.receiveReveal(JSONDecoder.protocolV2.decode(PairRevealResponse.self, from: second.body))
                guard generation == lanGeneration, !Task.isCancelled else { throw CancellationError() }
                joinAttempt?.comparisonCode = code
                joinAttempt?.state = "awaiting_confirmation"
            } catch {
                joinAttempt?.state = "failed"; joinAttempt?.lastError = error.localizedDescription
            }
        }
    }

    /// 3C 新弹窗可直接调用；旧设置页仍可编译，但不会在用户明确确认 SAS 前自动交付密钥。
    public func confirmJoinAttempt(_ confirmed: Bool) {
        guard let attempt = joinAttempt,
              let device = pendingJoinDevice ?? nearbyDevices.first(where: { $0.deviceId == attempt.targetDeviceId }) else { return }
        let generation = lanGeneration
        pairingJoinTasks[attempt.requestId]?.cancel()
        pairingJoinTasks[attempt.requestId] = Task { [weak self] in
            guard let self else { return }
            defer { if self.pairingJoinTasks[attempt.requestId] != nil { self.pairingJoinTasks[attempt.requestId] = nil } }
            var committedLocally = false
            var switchingSpace = false
            do {
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                let approve = try await pairing.applicantApproval(requestId: attempt.requestId, confirmed: confirmed)
                let body = try JSONEncoder.protocolV2.encode(approve)
                let headers = HTTPHeaders([("X-PurePaste-Protocol", "2"), ("Content-Type", "application/json")])
                var approval: PairApproveResponse?
                for _ in 0..<60 {
                    let response = try await lanClient.request(
                        endpoint: device.endpoint, pinnedSPKI: device.tlsSPKIPin, method: .POST,
                        pathAndQuery: "/lan/v2/pair/approve", headers: headers, body: body
                    )
                    guard generation == lanGeneration, !Task.isCancelled else { throw CancellationError() }
                    let value = try JSONDecoder.protocolV2.decode(PairApproveResponse.self, from: response.body)
                    if value.state == "approved" { approval = value; break }
                    joinAttempt?.state = "pending"
                    try await Task.sleep(for: .seconds(1))
                }
                guard let approval else { throw URLError(.timedOut) }
                let (bootstrap, confirmation) = try await pairing.openBootstrap(approval)
                switchingSpace = bootstrap.spaceId.lowercased() != activeSpaceId
                guard !switchingSpace || pendingJoinReplaceExistingSpace else {
                    throw ProtocolV2Error.invalidRecord("space_switch_not_confirmed")
                }
                if switchingSpace { await quiesceForSpaceSwitch() }
                do {
                    try applyBootstrap(
                        bootstrap, switchingSpace: switchingSpace, confirmation: confirmation,
                        requestId: attempt.requestId, targetDevice: device
                    )
                    committedLocally = true
                } catch {
                    if switchingSpace { applySettings(preservingPairingTasks: true) }
                    if let rejection = try? await pairing.applicantConfirmation(
                        requestId: attempt.requestId, accepted: false
                    ) {
                        let rejectionData = try JSONEncoder.protocolV2.encode(rejection)
                        _ = try? await lanClient.request(
                            endpoint: device.endpoint, pinnedSPKI: device.tlsSPKIPin, method: .POST,
                            pathAndQuery: "/lan/v2/pair/confirm", headers: headers, body: rejectionData
                        )
                    }
                    db.finishApplicantConfirmation(requestId: attempt.requestId, committed: false)
                    throw error
                }
                if switchingSpace { applySettings(preservingPairingTasks: true) }
                let confirmData = try JSONEncoder.protocolV2.encode(confirmation)
                do {
                    let confirmResponse = try await lanClient.request(
                        endpoint: device.endpoint, pinnedSPKI: device.tlsSPKIPin, method: .POST,
                        pathAndQuery: "/lan/v2/pair/confirm", headers: headers, body: confirmData
                    )
                    guard confirmResponse.status == .ok else { throw HubClientError.http(Int(confirmResponse.status.code), "pair_confirm_failed") }
                    db.finishApplicantConfirmation(requestId: attempt.requestId, committed: true)
                    joinAttempt?.state = "approved"
                } catch {
                    db.deferApplicantConfirmation(requestId: attempt.requestId, seconds: 2)
                    joinAttempt?.state = "pending"
                    joinAttempt?.lastError = "空间已生效，正在重试配对确认：\(error.localizedDescription)"
                    retryPendingPairingConfirmations()
                }
                onPairingConfigApplied?(bootstrap.hubURL)
                if !switchingSpace { reconnectNow() }
            } catch {
                if committedLocally {
                    db.deferApplicantConfirmation(requestId: attempt.requestId, seconds: 2)
                    retryPendingPairingConfirmations()
                } else {
                    db.finishApplicantConfirmation(requestId: attempt.requestId, committed: false)
                    if switchingSpace { applySettings(preservingPairingTasks: true) }
                }
                joinAttempt?.state = "failed"; joinAttempt?.lastError = error.localizedDescription
            }
        }
    }

    public func approveIncomingPairRequest() {
        guard let request = incomingPairRequest else { return }
        Task { await pairing.setLocalApproval(requestId: request.requestId, approved: true) }
    }

    public func rejectIncomingPairRequest() {
        guard let request = incomingPairRequest else { return }
        Task { await pairing.setLocalApproval(requestId: request.requestId, approved: false) }
        incomingPairRequest = nil
    }

    private func applyBootstrap(
        _ bootstrap: PairingBootstrap, switchingSpace: Bool,
        confirmation: PairConfirmBody, requestId: String, targetDevice: NearbyLanDevice
    ) throws {
        guard let groupKey = SyncCrypto.base64UrlDecode(bootstrap.groupKey), groupKey.count == 32 else {
            throw ProtocolV2Error.invalidRecord("group_key")
        }
        try SyncCrypto.saveGroupKey(groupKey, spaceId: bootstrap.spaceId, keyEpoch: bootstrap.keyEpoch)
        if let token = bootstrap.hubToken, !token.isEmpty { try SyncCrypto.saveHubToken(token, spaceId: bootstrap.spaceId, keyEpoch: bootstrap.keyEpoch) }
        let bootstrapSpaceId = bootstrap.spaceId.lowercased()
        let bootstrapKeys = try SyncCrypto.deriveKeys(
            groupKey: groupKey, spaceId: bootstrapSpaceId, keyEpoch: bootstrap.keyEpoch
        )
        let firstPeer = StoredSyncPeer(
            deviceId: bootstrap.approver.deviceId, deviceName: bootstrap.approver.deviceName,
            platform: bootstrap.approver.platform, tlsSPKISHA256: bootstrap.approver.tlsSPKISHA256,
            authenticatedEpoch: bootstrap.keyEpoch, lanHost: nil, lanPort: nil, lastSeenAt: Date(), revokedAt: nil
        )
        guard switchingSpace || (bootstrapSpaceId == activeSpaceId && bootstrap.keyEpoch == activeKeyEpoch) else {
            throw ProtocolV2Error.invalidRecord("same_space_epoch_mismatch")
        }
        let state = try db.commitPairingBootstrap(
            spaceId: bootstrapSpaceId, spaceName: bootstrap.spaceName,
            keyEpoch: bootstrap.keyEpoch, switchingSpace: switchingSpace, firstPeer: firstPeer,
            requestId: requestId, targetDeviceId: targetDevice.deviceId,
            targetPin: targetDevice.tlsSPKIPin ?? "", confirmation: confirmation,
            targetHost: Self.persistedPairingEndpoint(
                targetDevice.endpoint, fallbackHost: "\(targetDevice.deviceName).local"
            ),
            targetPort: targetDevice.port
        )
        activeSpaceId = state.spaceId; activeKeyEpoch = state.keyEpoch
        keys = bootstrapKeys
    }

    private func quiesceForSpaceSwitch() async {
        let tasks = lanBackfillTasks.values.map { $0 }
            + [hubReconnectTask, hubBackfillTask, dispatchTask, dispatchRetryTask, applyAckRetryTask, blobRouteRetryTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        hubGeneration &+= 1
        let oldHub = hub; hub = nil; hubConnected = false
        hubReconnectTask = nil; hubBackfillTask = nil; dispatchTask = nil; dispatchRetryTask = nil
        dispatchRetryDeadline = nil; applyAckRetryTask = nil; applyAckRetryDeadline = nil
        blobRouteRetryTask = nil; blobRouteRetryDeadline = nil
        stopLAN(cancelPairingTasks: false)
        await blobService.cancelAll()
        await blobService.waitForIdle()
        await oldHub?.disconnect()
        for task in tasks { await task.value }
        bufferedHubEvents = [:]; hubBackfillTarget = 0; blobPreparationInFlight.removeAll()
    }

    private func handleLANRequest(_ request: LANHTTPRequest, serverGeneration: UInt64) async -> LANHTTPResponse {
        guard serverGeneration == lanGeneration,
              settingsProvider().syncEnabled, settingsProvider().lanEnabled else {
            return .json(
                status: .serviceUnavailable,
                body: ProtocolV2.protocolError(code: "engine_stopped", message: "同步引擎已停止")
            )
        }
        let path = request.head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.head.uri
        guard !path.hasPrefix("/v1/"), !path.hasPrefix("/lan/v1/") else {
            return .json(status: .upgradeRequired, body: ProtocolV2.protocolError(code: "unsupported_protocol_version", message: "不支持旧版协议"))
        }
        guard request.head.headers.first(name: "X-PurePaste-Protocol") == "2" else {
            let code = request.head.headers.first(name: "X-PurePaste-Protocol") == nil ? "protocol_version_required" : "unsupported_protocol_version"
            return .json(status: .upgradeRequired, body: ProtocolV2.protocolError(code: code, message: "需要 Protocol Suite v2"))
        }
        if path.hasPrefix("/lan/v2/pair/") {
            guard settingsProvider().lanEnabled else {
                return .json(status: .forbidden, body: ProtocolV2.protocolError(code: "lan_pairing_disabled", message: "局域网配对已关闭"))
            }
            return await handlePairingRoute(path: path, request: request)
        }
        if path == "/lan/v2/key-rotate" {
            return await handleKeyRotationRequest(request)
        }
        guard let peerId = request.head.headers.first(name: "X-Device-Id"),
              let peer = db.listSyncPeers().first(where: { $0.deviceId == peerId && $0.revokedAt == nil }),
              peer.authenticatedEpoch == activeKeyEpoch,
              request.tlsPeerPin == peer.tlsSPKISHA256 else {
            return .json(status: .forbidden, body: ProtocolV2.protocolError(code: "device_not_paired", message: "设备未获授权"))
        }
        let auth = LANRequestAuthenticator(deviceId: peerId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, key: keys.lanAuthKey)
        guard auth.validate(method: request.head.method, pathAndQuery: request.head.uri, headers: request.head.headers) else {
            return .json(status: .unauthorized, body: ProtocolV2.protocolError(code: "invalid_lan_signature", message: "局域网签名无效"))
        }
        if request.head.method == .GET, path == "/v2/health" {
            return .json(body: Data("""
            {"protocol_version":2,"supported_protocol_versions":[2],"crypto_profile":1,"envelope_version":1,"tls_min":"1.2","transports":["https","wss"],"limits":{"event_plaintext_bytes":1048576,"event_record_json_bytes":1500000,"event_batch_json_bytes":8388608,"event_batch_count":100,"ws_read_limit_min_bytes":2097152,"blob_chunk_bytes":4194304},"capabilities":{"hub_apply_ack":true,"frozen_blob_complete":true,"pairing_commit_reveal":true},"server_time":"\(Database.timestamp(Date()))"}
            """.utf8)).authenticated(peerId: peerId)
        }
        switch (request.head.method, path) {
        case (.POST, "/v2/events"):
            return (await acceptLANEvents(request.body, peerId: peerId)).authenticated(peerId: peerId)
        case (.GET, "/v2/events"):
            let after = queryValue("after", in: request.head.uri).flatMap(Int64.init) ?? 0
            let minimum = db.localMinimumAvailableSenderSeq()
            let effectiveAfter = max(after, minimum)
            let candidates = (try? db.localEvents(afterSenderSeq: effectiveAfter, targetScope: "peer:\(peerId)")) ?? []
            var records: [EventRecord] = []
            var expected = effectiveAfter + 1
            for record in candidates {
                guard record.senderSeq == expected else { break }
                records.append(record); expected += 1
            }
            let next = records.last?.senderSeq ?? effectiveAfter
            let latest = db.localLatestSenderSeq()
            let page = LANBackfillPage(
                events: records.map { .init(hubSeq: $0.senderSeq, record: $0) }, nextSeq: next,
                hasMore: next < latest, latestSeq: latest, minAvailableSeq: minimum
            )
            return .json(body: (try? JSONEncoder.protocolV2.encode(page)) ?? Data()).authenticated(peerId: peerId)
        case (.GET, "/v2/ws"):
            return .webSocket(
                request: request,
                peerId: peerId,
                helloSnapshotWithCursor: { [db] in
                    let cursor = db.localLatestSenderSeq()
                    let minimum = db.localMinimumAvailableSenderSeq()
                    return LANWebSocketHelloSnapshot(
                        payload: Data("""
                        {"type":"hello","protocol_version":2,"crypto_profile":1,"latest_seq":\(cursor),"min_available_seq":\(minimum),"server_time":"\(Database.timestamp(Date()))"}
                        """.utf8),
                        latestSeq: cursor
                    )
                },
                onText: { [weak self] data in await self?.handleLANServerWebSocketText(data, peerId: peerId) }
            )
        default:
            if path.hasPrefix("/v2/blobs/") {
                return (await lanBlobStore.handle(request)).authenticated(peerId: peerId)
            }
            if path.hasPrefix("/v2/assets/app-icon/") {
                return handleLANAppIcon(request: request, path: path).authenticated(peerId: peerId)
            }
            if path.hasPrefix("/v2/devices") || path.hasPrefix("/v2/events/records") || path == "/v2/events/clear" || path == "/v2/events/apply-acks" {
                return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "hub_only", message: "该接口仅由 Hub 提供"))
            }
            return .json(status: .notFound, body: ProtocolV2.protocolError(code: "route_not_found", message: "接口不存在"))
        }
    }

    private func handleLANAppIcon(request: LANHTTPRequest, path: String) -> LANHTTPResponse {
        let hash = String(path.dropFirst("/v2/assets/app-icon/".count))
        guard hash.count == 64, hash == hash.lowercased(), hash.utf8.allSatisfy({
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }), request.head.headers.first(name: "X-Key-Epoch") == String(activeKeyEpoch) else {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_icon_hash", message: "图标摘要无效"))
        }
        let relative = "app-icons/\(hash).png"
        let destination = db.dataDir.appendingPathComponent(relative)
        do {
            switch request.head.method {
            case .GET:
                guard let plaintext = try? Data(contentsOf: destination), !plaintext.isEmpty,
                      SyncCrypto.sha256Hex(plaintext) == hash else {
                    return .json(status: .notFound, body: ProtocolV2.protocolError(code: "app_icon_not_found", message: "来源图标不存在"))
                }
                let envelope = try cachedAppIconEnvelope(hash: hash, plaintext: plaintext)
                return .init(
                    status: .ok,
                    headers: HTTPHeaders([
                        ("Content-Type", "application/octet-stream"),
                        ("X-Key-Epoch", String(activeKeyEpoch))
                    ]),
                    body: envelope
                )
            case .PUT:
                guard request.head.headers.first(name: "Content-Type")?.lowercased().hasPrefix("application/octet-stream") == true,
                      (34...131_072).contains(request.body.count),
                      SyncCrypto.appIconEnvelopeKeyEpoch(request.body) == activeKeyEpoch else {
                    throw ProtocolV2Error.invalidRecord("app_icon_body")
                }
                let plaintext = try SyncCrypto.openAppIconEnvelope(
                    envelope: request.body, expectedKeyEpoch: activeKeyEpoch,
                    encKey: keys.encKey,
                    aad: ProtocolV2.appIconAAD(
                        spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, iconHash: hash
                    )
                )
                guard !plaintext.isEmpty, SyncCrypto.sha256Hex(plaintext) == hash else {
                    throw ProtocolV2Error.invalidRecord("app_icon_envelope")
                }
                try plaintext.write(to: destination, options: .atomic)
                db.completeSourceIconDownloads(hash: hash, keyEpoch: activeKeyEpoch, localFile: relative)
                reconcileSourceIconRoutesForActiveEpoch()
                return .init(status: .noContent)
            default:
                return .json(status: .methodNotAllowed, body: ProtocolV2.protocolError(code: "method_not_allowed", message: "仅支持 PUT/GET"))
            }
        } catch {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_app_icon", message: error.localizedDescription))
        }
    }

    private func handleKeyRotationRequest(_ request: LANHTTPRequest) async -> LANHTTPResponse {
        guard request.head.method == .POST else {
            return .json(status: .methodNotAllowed, body: ProtocolV2.protocolError(code: "method_not_allowed", message: "仅支持 POST"))
        }
        do {
            let value = try JSONDecoder.protocolV2.decode(KeyRotateRequest.self, from: request.body)
            let peerId = request.head.headers.first(name: "X-Device-Id") ?? ""
            let valueChecked = try value.validated(authenticatedDeviceId: peerId, authenticatedSpaceId: activeSpaceId)
            guard request.head.headers.first(name: "X-Key-Epoch") == String(value.fromKeyEpoch),
                  let peer = db.listSyncPeers().first(where: { $0.deviceId == peerId && $0.revokedAt == nil }),
                  (peer.authenticatedEpoch == value.fromKeyEpoch || peer.authenticatedEpoch == value.toKeyEpoch),
                  request.tlsPeerPin == peer.tlsSPKISHA256,
                  let oldGroupKey = SyncCrypto.loadGroupKey(spaceId: value.spaceId, keyEpoch: value.fromKeyEpoch) else {
                throw ProtocolV2Error.authenticationFailed
            }
            let oldKeys = try SyncCrypto.deriveKeys(
                groupKey: oldGroupKey, spaceId: value.spaceId, keyEpoch: value.fromKeyEpoch
            )
            let auth = LANRequestAuthenticator(
                deviceId: peerId, spaceId: value.spaceId,
                keyEpoch: value.fromKeyEpoch, key: oldKeys.lanAuthKey
            )
            guard auth.validate(method: .POST, pathAndQuery: request.head.uri, headers: request.head.headers),
                  let envelope = SyncCrypto.strictBase64UrlDecode(value.encryptedPayload) else {
                throw ProtocolV2Error.authenticationFailed
            }
            let opened = try SyncCrypto.openEnvelope(
                envelope: envelope, encKey: oldKeys.encKey,
                aadBuilder: { ProtocolV2.keyRotateAAD(
                    spaceId: value.spaceId, fromKeyEpoch: value.fromKeyEpoch,
                    toKeyEpoch: value.toKeyEpoch, rotationId: value.rotationId,
                    senderDeviceId: value.senderDeviceId, createdAt: value.createdAt, flags: $0
                ) }
            )
            guard opened.1 == 0 else { throw ProtocolV2Error.invalidRecord("key_rotate_flags") }
            let payload = try JSONDecoder.protocolV2.decode(KeyRotatePayload.self, from: opened.0)
            guard payload.spaceId == valueChecked.spaceId,
                  payload.toKeyEpoch == valueChecked.toKeyEpoch,
                  payload.rotatedByDeviceId == peerId,
                  let groupKey = SyncCrypto.strictBase64UrlDecode(payload.groupKey), groupKey.count == 32,
                  payload.hubToken.map({ !$0.isEmpty }) ?? true else {
                throw ProtocolV2Error.invalidRecord("key_rotate_payload")
            }
            let newDerived = try SyncCrypto.deriveKeys(
                groupKey: groupKey, spaceId: value.spaceId, keyEpoch: value.toKeyEpoch
            )
            try SyncCrypto.saveGroupKey(groupKey, spaceId: value.spaceId, keyEpoch: value.toKeyEpoch)
            if let token = payload.hubToken {
                try SyncCrypto.saveHubToken(token, spaceId: value.spaceId, keyEpoch: value.toKeyEpoch)
            }
            let replay = try db.commitKeyRotation(
                rotationId: value.rotationId, requestSHA256: SyncCrypto.sha256Hex(request.body),
                spaceId: value.spaceId, fromEpoch: value.fromKeyEpoch,
                toEpoch: value.toKeyEpoch, senderDeviceId: peerId
            )
            installCommittedRotationInMemory(derivedKeys: newDerived, toEpoch: value.toKeyEpoch)
            if let hubURL = payload.hubURL {
                try persistRotationHubURLBeforeResponse(hubURL)
            }
            let response = try JSONEncoder.protocolV2.encode(KeyRotateResponse(
                status: replay ? "already_committed" : "committed", toKeyEpoch: value.toKeyEpoch
            ))
            return LANHTTPResponse(
                status: .ok,
                headers: HTTPHeaders([("Content-Type", "application/json")]),
                body: response,
                afterSend: { [weak self] in
                    Task { @MainActor in
                        self?.restartTransportsAfterRotation()
                    }
                }
            ).authenticated(peerId: peerId)
        } catch let error as DatabaseWriteError {
            return .json(status: .conflict, body: ProtocolV2.protocolError(code: "key_epoch_conflict", message: String(describing: error)))
        } catch {
            let status: HTTPResponseStatus = error is ProtocolV2Error ? .badRequest : .conflict
            return .json(status: status, body: ProtocolV2.protocolError(code: "invalid_key_rotation", message: error.localizedDescription))
        }
    }

    private func installCommittedRotationInMemory(derivedKeys: DerivedKeys, toEpoch: Int) {
        activeKeyEpoch = toEpoch
        keys = derivedKeys
        reconcileSourceIconRoutesForActiveEpoch()
    }

    private func persistRotationHubURLBeforeResponse(_ hubURL: String) throws {
        var settings = db.loadSettings()
        settings.hubUrl = hubURL
        try db.saveSettingsChecked(settings)
        onRotationHubURLReceived?(hubURL)
    }

    private func restartTransportsAfterRotation() {
        applySettings()
    }

    private func handlePairingRoute(path: String, request: LANHTTPRequest) async -> LANHTTPResponse {
        let generation = lanGeneration
        do {
            switch path {
            case "/lan/v2/pair/request":
                let value = try JSONDecoder.protocolV2.decode(PairRequestBody.self, from: request.body)
                guard value.tlsSPKISHA256 == request.tlsPeerPin else { throw ProtocolV2Error.authenticationFailed }
                if let active = incomingPairRequest, active.deviceId == value.deviceId, active.requestId != value.requestId {
                    throw ProtocolV2Error.invalidRecord("pair_session_already_pending")
                }
                let (response, summary) = try await pairing.acceptRequest(
                    value, sourceKey: Self.pairingSourceKey(request.remoteEndpoint)
                )
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                incomingPairRequest = .init(
                    requestId: summary.requestId, deviceId: summary.deviceId, deviceName: summary.deviceName,
                    platform: summary.platform, comparisonCode: "------", tlsSPKIPin: value.tlsSPKISHA256
                )
                return .json(status: .accepted, body: try JSONEncoder.protocolV2.encode(response))
            case "/lan/v2/pair/reveal":
                let value = try JSONDecoder.protocolV2.decode(PairRevealBody.self, from: request.body)
                let (response, summary) = try await pairing.reveal(value)
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                if var incoming = incomingPairRequest, incoming.requestId == summary.requestId {
                    incoming.comparisonCode = summary.sasCode ?? "------"; incomingPairRequest = incoming
                }
                return .json(body: try JSONEncoder.protocolV2.encode(response))
            case "/lan/v2/pair/approve":
                let value = try JSONDecoder.protocolV2.decode(PairApproveBody.self, from: request.body)
                guard let groupKey = SyncCrypto.loadGroupKey(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) else { throw SyncCryptoError.invalidGroupKey }
                let bootstrap = PairingBootstrap(
                    spaceId: activeSpaceId, spaceName: "\(deviceName) 的同步空间", keyEpoch: activeKeyEpoch,
                    groupKey: SyncCrypto.base64UrlEncode(groupKey),
                    hubURL: settingsProvider().hubUrl.isEmpty ? nil : settingsProvider().hubUrl,
                    hubToken: currentHubToken().isEmpty ? nil : currentHubToken(),
                    approver: .init(deviceId: deviceId, deviceName: deviceName, platform: "macos", tlsSPKISHA256: identityPin)
                )
                let response = try await pairing.approve(value, bootstrap: bootstrap)
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                return .json(status: .accepted, body: try JSONEncoder.protocolV2.encode(response))
            case "/lan/v2/pair/confirm":
                let value = try JSONDecoder.protocolV2.decode(PairConfirmBody.self, from: request.body)
                guard let peer = db.pairingPeer(requestId: value.requestId, authenticatedEpoch: activeKeyEpoch) else {
                    throw ProtocolV2Error.invalidRecord("pair_request_not_found")
                }
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                _ = try await pairing.confirm(value, peer: peer)
                guard generation == lanGeneration, settingsProvider().lanEnabled else { throw CancellationError() }
                if incomingPairRequest?.requestId == value.requestId { incomingPairRequest = nil }
                return .json(body: Data("{\"protocol_version\":2,\"state\":\"committed\"}".utf8))
            default: return .json(status: .notFound, body: ProtocolV2.protocolError(code: "route_not_found", message: "接口不存在"))
            }
        } catch let error as PairingRequestConflictError {
            return .json(
                status: .conflict,
                body: ProtocolV2.protocolError(code: "request_id_conflict", message: error.localizedDescription)
            )
        } catch let error as PairingRateLimitError {
            return .init(
                status: .tooManyRequests,
                headers: HTTPHeaders([
                    ("Content-Type", "application/json"),
                    ("Retry-After", String(error.retryAfter))
                ]),
                body: ProtocolV2.protocolError(code: "pairing_rate_limited", message: error.localizedDescription)
            )
        } catch {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_pairing_request", message: error.localizedDescription))
        }
    }

    nonisolated private static func pairingSourceKey(_ endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "unknown" }
        return String(describing: host)
    }

    nonisolated private static func endpointHost(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        return String(describing: host)
    }

    nonisolated private static func persistedPairingEndpoint(
        _ endpoint: NWEndpoint, fallbackHost: String
    ) -> String {
        if case .hostPort(let host, _) = endpoint { return String(describing: host) }
        if case .service(let name, let type, let domain, _) = endpoint,
           let encoded = try? JSONEncoder().encode([name, type, domain]) {
            return "bonjour:\(SyncCrypto.base64UrlEncode(encoded))"
        }
        return fallbackHost
    }

    private func acceptLANEvents(_ data: Data, peerId: String) async -> LANHTTPResponse {
        do {
            let batch = try JSONDecoder.protocolV2.decode(EventBatch.self, from: data)
            guard batch.protocolVersion == 2, batch.events.count <= 100, data.count <= ProtocolV2.eventBatchLimit else { throw ProtocolV2Error.invalidRecord("events") }
            var acks: [EventAck] = []; var rejected: [RejectedEvent] = []
            for record in batch.events {
                do {
                    guard record.senderDeviceId == peerId else { throw ProtocolV2Error.invalidRecord("sender_device_id") }
                    let (ack, item) = try processInbound(record: record, hubSeq: nil, route: "peer_lan", peerId: deviceId)
                    acks.append(ack); _ = item
                } catch {
                    rejected.append(.init(
                        eventId: record.eventId, senderDeviceId: record.senderDeviceId, senderSeq: record.senderSeq,
                        code: "invalid_event_record", message: error.localizedDescription
                    ))
                }
            }
            let response = EventSubmitResponse(protocolVersion: 2, acks: acks, rejected: rejected)
            let ackedEvents = acks.map(\.eventId)
            let routeScope = "peer:\(peerId)"
            return .init(
                status: .ok, headers: HTTPHeaders([("Content-Type", "application/json")]),
                body: try JSONEncoder.protocolV2.encode(response),
                afterSend: { [weak self, ackedEvents, routeScope] in
                    Task { @MainActor in
                        guard let self else { return }
                        for eventId in ackedEvents {
                            try? self.db.acknowledgePostAckPublishIntent(eventId: eventId, routeScope: routeScope)
                        }
                        self.drainPostAckPublishIntents()
                    }
                }
            )
        } catch {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_event_batch", message: error.localizedDescription))
        }
    }

    private func processInbound(
        record: EventRecord, hubSeq: Int64?, route: String, peerId: String?
    ) throws -> (EventAck, ClipboardItem?) {
        let record = try record.validated(authenticatedSpaceId: activeSpaceId)
        guard record.keyEpoch == activeKeyEpoch, let envelope = SyncCrypto.base64UrlDecode(record.envelope), envelope.count >= 30 else {
            throw ProtocolV2Error.invalidRecord("key_epoch")
        }
        let flags = envelope[1]
        let aad = ProtocolV2.eventAAD(
            spaceId: record.spaceId, keyEpoch: record.keyEpoch, eventId: record.eventId,
            syncKey: record.syncKey, opType: record.opType, senderDeviceId: record.senderDeviceId,
            senderSeq: record.senderSeq, sourceRevision: record.sourceRevision, createdAt: record.createdAt, flags: flags
        )
        let plaintext = try SyncCrypto.openEnvelope(
            envelope: envelope, encKey: keys.encKey,
            maximumPlaintextBytes: ProtocolV2.eventPlaintextLimit,
            aadBuilder: { value in
                ProtocolV2.eventAAD(
                    spaceId: record.spaceId, keyEpoch: record.keyEpoch, eventId: record.eventId,
                    syncKey: record.syncKey, opType: record.opType, senderDeviceId: record.senderDeviceId,
                    senderSeq: record.senderSeq, sourceRevision: record.sourceRevision, createdAt: record.createdAt, flags: value
                )
            }
        ).0
        var item: ClipboardItem?
        let commit: InboundCommitResult
        switch record.opType {
        case .upsertItem:
            let payload = try JSONDecoder.protocolV2.decode(SyncItemPayload.self, from: plaintext)
            guard payload.payloadVersion == 2, payload.item.id == record.syncKey,
                  payload.item.deletedAt == nil else { throw ProtocolV2Error.unsupportedProtocol }
            let decoded = try payload.item.item(
                syncKey: record.syncKey, sourceRevision: record.sourceRevision, dataDirectory: db.dataDir
            )
            commit = try db.commitInboundEvent(
                record: record, item: decoded, blob: payload.item.blob, hubSeq: hubSeq,
                publishRoute: hubSeq == nil ? "peer:\(record.senderDeviceId)" : "hub"
            )
            if case .committed(changed: true) = commit { item = decoded }
        case .updateMeta:
            let payload = try JSONDecoder.protocolV2.decode(SyncMetadataPayload.self, from: plaintext)
            commit = try db.commitInboundMetadata(record: record, payload: payload, hubSeq: hubSeq)
        case .deleteItem:
            let payload = try JSONDecoder.protocolV2.decode(SyncDeletePayload.self, from: plaintext)
            commit = try db.commitInboundDelete(record: record, payload: payload, hubSeq: hubSeq)
        case .upsertGroup, .deleteGroup:
            let payload = try JSONDecoder.protocolV2.decode(SyncGroupPayload.self, from: plaintext)
            let group = payload.group
            guard payload.payloadVersion == 2, payload.group.id == record.syncKey,
                  !group.name.isEmpty, group.name.count <= 80,
                  !group.icon.isEmpty, group.icon.utf8.count <= 64,
                  group.sortOrder >= 0,
                  group.createdAt.count == 24, Database.parseTimestamp(group.createdAt) != nil,
                  group.updatedAt.count == 24, Database.parseTimestamp(group.updatedAt) != nil,
                  group.createdAt <= group.updatedAt,
                  (record.opType == .upsertGroup
                    ? (payload.deletedAt == nil && group.deletedAt == nil)
                    : (payload.deletedAt != nil
                        && group.deletedAt == payload.deletedAt
                        && group.updatedAt == payload.deletedAt)) else {
                throw ProtocolV2Error.invalidRecord("group")
            }
            commit = try db.commitInboundGroup(record: record, payload: payload, hubSeq: hubSeq)
        }
        let status: String
        if case .replay = commit { status = "already_committed" } else { status = "committed" }
        let ack = EventAck(
            protocolVersion: 2, eventId: record.eventId, senderDeviceId: record.senderDeviceId,
            senderSeq: record.senderSeq, syncKey: record.syncKey, sourceRevision: record.sourceRevision,
            route: route, status: status, committedAt: Database.timestamp(Date()), hubSeq: hubSeq,
            peerDeviceId: peerId
        )
        if item?.sourceAppIconHash != nil { kickSourceIconDispatch() }
        _ = aad // 保留显式构造，便于审计 flags 与 openEnvelope 的 builder 一致。
        return (ack, item)
    }

    public func enqueueItemSync(_ item: ClipboardItem) {
        retryPendingBlobRouteJobs()
        kickDispatch()
        kickSourceIconDispatch()
    }

    public func kickDispatch() {
        transfers = db.listTransferTasks()
        guard dispatchTask == nil else { return }
        dispatchRetryTask?.cancel(); dispatchRetryTask = nil; dispatchRetryDeadline = nil
        dispatchTask = Task { [weak self] in
            guard let self else { return }
            await self.dispatchAllRoutes()
            self.dispatchTask = nil
            self.scheduleNextDispatchRetry()
        }
    }

    private func dispatchAllRoutes() async {
        if hubConnected, let hub {
            try? await flushApplyAcks(client: hub)
            await dispatchHub(client: hub)
        }
        for (peerId, route) in routes { await dispatchPeer(peerId: peerId, route: route) }
    }

    private func scheduleNextDispatchRetry() {
        var scopes = routes.keys.map { "peer:\($0)" }
        if hubConnected { scopes.append("hub") }
        guard let deadline = db.nextOutboxRetryDate(targetScopes: scopes) else { return }
        if let current = dispatchRetryDeadline, current <= deadline { return }
        dispatchRetryTask?.cancel(); dispatchRetryDeadline = deadline
        dispatchRetryTask = Task { [weak self] in
            let delay = max(0, deadline.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.dispatchRetryTask = nil; self.dispatchRetryDeadline = nil
            self.kickDispatch()
        }
    }

    private func dispatchHub(client: HubClient) async {
        var attempted: [PendingOutboxDelivery] = []
        do {
            while true {
                attempted = try boundedEventBatch(db.pendingOutboxDeliveries(targetScope: "hub"))
                guard !attempted.isEmpty else { return }
                for value in attempted { try db.markDeliveryInFlight(outboxId: value.outboxId, targetScope: "hub") }
                let response = try await client.submit(attempted.map(\.record))
                guard response.protocolVersion == 2 else { throw ProtocolV2Error.unsupportedProtocol }
                let byEvent = Dictionary(uniqueKeysWithValues: attempted.map { ($0.record.eventId, $0) })
                var resolved = Set<String>()
                for ack in response.acks {
                    guard let value = byEvent[ack.eventId], resolved.insert(ack.eventId).inserted else {
                        throw ProtocolV2Error.invalidRecord("unknown_or_duplicate_ack")
                    }
                    try validateAck(ack, for: value.record, expectedRoute: "hub_ingest", expectedPeer: nil)
                    try db.markDeliveryAcked(outboxId: value.outboxId, targetScope: "hub", ack: ack)
                }
                for rejected in response.rejected {
                    guard let value = byEvent[rejected.eventId], resolved.insert(rejected.eventId).inserted else {
                        throw ProtocolV2Error.invalidRecord("unknown_or_duplicate_rejection")
                    }
                    try db.markDeliveryFailed(
                        outboxId: value.outboxId, targetScope: "hub", error: rejected.code,
                        retryAfter: backoff(for: value.attempts), permanent: rejected.code == "event_plaintext_too_large"
                    )
                }
                for value in attempted where !resolved.contains(value.record.eventId) {
                    try db.markDeliveryFailed(
                        outboxId: value.outboxId, targetScope: "hub", error: "missing_ack",
                        retryAfter: backoff(for: value.attempts)
                    )
                }
                attempted = []
            }
        } catch {
            for value in attempted {
                try? db.markDeliveryFailed(
                    outboxId: value.outboxId, targetScope: "hub", error: error.localizedDescription,
                    retryAfter: backoff(for: value.attempts)
                )
            }
        }
    }

    private func dispatchPeer(peerId: String, route: NearbyLanDevice) async {
        guard route.tlsSPKIPin != nil else { return }
        let scope = "peer:\(peerId)"
        var attempted: [PendingOutboxDelivery] = []
        do {
            attempted = try boundedEventBatch(db.pendingOutboxDeliveries(targetScope: scope))
            guard !attempted.isEmpty else { return }
            let generation = routeGeneration[peerId, default: 0]
            struct Frame: Encodable {
                let type = "event"; let protocolVersion = 2; let hubSeq: Int64; let record: EventRecord
                enum CodingKeys: String, CodingKey { case type; case protocolVersion = "protocol_version"; case hubSeq = "hub_seq"; case record }
            }
            for value in attempted {
                try db.markDeliveryInFlight(outboxId: value.outboxId, targetScope: scope)
                let data = try JSONEncoder.protocolV2.encode(Frame(hubSeq: value.record.senderSeq, record: value.record))
                guard data.count <= ProtocolV2.eventRecordLimit else {
                    try db.markDeliveryFailed(
                        outboxId: value.outboxId, targetScope: scope, error: "event_record_too_large",
                        retryAfter: 0, permanent: true
                    )
                    continue
                }
                try await lanWebSocketClient.sendText(data, to: peerId)
                guard routeGeneration[peerId, default: 0] == generation else {
                    try db.requeueInflightDeliveries(targetScope: scope); return
                }
            }
            attempted = []
        } catch {
            for value in attempted {
                try? db.markDeliveryFailed(
                    outboxId: value.outboxId, targetScope: scope, error: error.localizedDescription,
                    retryAfter: backoff(for: value.attempts)
                )
            }
            startLANSession(peerId: peerId, route: route)
        }
    }

    private func backoff(for attempts: Int) -> Int { backoffSeconds[min(max(0, attempts), backoffSeconds.count - 1)] }

    private func boundedEventBatch(_ values: [PendingOutboxDelivery]) throws -> [PendingOutboxDelivery] {
        var result: [PendingOutboxDelivery] = []
        for value in values.prefix(ProtocolV2.eventBatchCount) {
            let candidate = result + [value]
            if try JSONEncoder.protocolV2.encode(EventBatch(events: candidate.map(\.record))).count > ProtocolV2.eventBatchLimit {
                break
            }
            result = candidate
        }
        return result
    }

    private func validateAck(
        _ ack: EventAck, for record: EventRecord, expectedRoute: String, expectedPeer: String?
    ) throws {
        guard ack.protocolVersion == 2, ack.eventId == record.eventId,
              ack.senderDeviceId == record.senderDeviceId, ack.senderSeq == record.senderSeq,
              ack.syncKey == record.syncKey, ack.sourceRevision == record.sourceRevision,
              ack.route == expectedRoute, ack.status == "committed" || ack.status == "already_committed",
              Database.parseTimestamp(ack.committedAt) != nil else {
            throw ProtocolV2Error.invalidRecord("event_ack")
        }
        if expectedRoute == "hub_ingest" {
            guard ack.hubSeq != nil, ack.peerDeviceId == nil else { throw ProtocolV2Error.invalidRecord("hub_ingest_ack") }
        } else {
            guard ack.hubSeq == nil, ack.peerDeviceId == expectedPeer else { throw ProtocolV2Error.invalidRecord("peer_lan_ack") }
        }
    }

    private func connectHub() {
        hubGeneration &+= 1
        let generation = hubGeneration
        hubReconnectTask?.cancel(); hubReconnectTask = nil
        guard let url = URL(string: settingsProvider().hubUrl), !currentHubToken().isEmpty else { hubConnected = false; return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let client = try HubClient(
                    baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
                    keyEpoch: activeKeyEpoch, token: currentHubToken()
                )
                _ = try await client.health()
                try await client.registerCurrentDevice(name: deviceName, appVersion: "1.0.0")
                guard generation == hubGeneration else { return }
                hub = client
                try await client.connect { [weak self] message in await self?.handleHubMessage(message, generation: generation) }
            } catch {
                guard generation == hubGeneration else { return }
                hubConnected = false; scheduleHubReconnect()
            }
        }
    }

    private func disconnectHub(scheduleReconnect: Bool) {
        hubGeneration &+= 1; let old = hub; hub = nil
        Task { await old?.disconnect() }
        hubConnected = false; hubBackfillTask?.cancel(); hubBackfillTask = nil; hubBackfillTarget = 0; bufferedHubEvents = [:]
        applyAckRetryTask?.cancel(); applyAckRetryTask = nil; applyAckRetryDeadline = nil
        if scheduleReconnect { scheduleHubReconnect() }
    }

    private func scheduleHubReconnect() {
        guard hubReconnectTask == nil else { return }
        let delay = backoffSeconds[min(reconnectDelayIndex, backoffSeconds.count - 1)]
        reconnectDelayIndex = min(reconnectDelayIndex + 1, backoffSeconds.count - 1)
        hubReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.hubReconnectTask = nil
            let settings = self.settingsProvider()
            if settings.syncEnabled && settings.cloudEnabled && !settings.hubUrl.isEmpty { self.connectHub() }
        }
    }

    private func handleHubMessage(_ message: HubMessage, generation: UInt64) async {
        guard generation == hubGeneration else { return }
        switch message {
        case .hello(let hello):
            guard hello.protocolVersion == 2, hello.cryptoProfile == 1,
                  hello.minAvailableSeq >= 0, hello.latestSeq >= hello.minAvailableSeq,
                  Database.parseTimestamp(hello.serverTime) != nil else {
                disconnectHub(scheduleReconnect: true); return
            }
            hubConnected = true; reconnectDelayIndex = 0; hubLatestSeq = hello.latestSeq
            let cursor = db.hubCursor()
            try? db.updateHubCursor(observed: hello.latestSeq, applied: cursor.applied, minimum: hello.minAvailableSeq)
            startBackfill(target: hello.latestSeq, generation: generation)
            Task { [weak self] in
                guard let self, let client = self.hub else { return }
                try? await self.flushApplyAcks(client: client)
            }
            resumePendingBlobPreparation(); kickDispatch()
            reconcileSourceIconRoutesForActiveEpoch(); kickSourceIconDispatch()
        case .event(let seq, let record):
            bufferedHubEvents[seq] = record
            startBackfill(target: max(hubLatestSeq, seq), generation: generation)
        case .ack(let ack): try? db.applyOutboundAck(ack)
        case .pong: hubConnected = true
        case .recordsCleared(let minimum, let latest):
            bufferedHubEvents = bufferedHubEvents.filter { $0.key > minimum }
            let cursor = db.hubCursor()
            try? db.updateHubCursor(
                observed: latest,
                applied: cursor.applied < minimum ? minimum : cursor.applied,
                minimum: minimum
            )
            hubBackfillTarget = max(hubBackfillTarget, latest)
            if db.hubCursor().applied < latest { startBackfill(target: latest, generation: generation) }
        case .disconnected:
            disconnectHub(scheduleReconnect: true)
        case .ignored: break
        }
    }

    private func startBackfill(target: Int64, generation: UInt64) {
        hubBackfillTarget = max(hubBackfillTarget, target)
        guard hubBackfillTask == nil, let client = hub else { return }
        hubBackfillTask = Task { [weak self] in
            guard let self else { return }
            await self.runBackfill(client: client, generation: generation)
            self.hubBackfillTask = nil
            if generation == self.hubGeneration, self.hub != nil,
               self.db.hubCursor().applied < self.hubBackfillTarget {
                self.startBackfill(target: self.hubBackfillTarget, generation: generation)
            }
        }
    }

    private func runBackfill(client: HubClient, generation: UInt64) async {
        do {
            while generation == hubGeneration {
                let cursor = db.hubCursor()
                if cursor.applied >= hubBackfillTarget { break }
                if let record = bufferedHubEvents.removeValue(forKey: cursor.applied + 1) {
                    try await applyHubEvent(record: record, sequence: cursor.applied + 1, client: client)
                    continue
                }
                let requestedAfter = cursor.applied
                let page = try await client.fetchEvents(after: requestedAfter)
                guard page.protocolVersion == 2, page.minAvailableSeq >= 0,
                      page.latestSeq >= page.minAvailableSeq,
                      page.trimmed == (requestedAfter < page.minAvailableSeq),
                      page.nextSeq >= 0, page.nextSeq <= page.latestSeq else {
                    throw ProtocolV2Error.invalidRecord("hub_backfill_page")
                }
                hubBackfillTarget = max(hubBackfillTarget, page.latestSeq)
                if page.trimmed {
                    try db.updateHubCursor(
                        observed: page.latestSeq,
                        applied: page.minAvailableSeq,
                        minimum: page.minAvailableSeq
                    )
                }
                let entries = page.events.sorted(by: { $0.hubSeq < $1.hubSeq })
                let effectiveAfter = max(requestedAfter, page.minAvailableSeq)
                guard page.nextSeq == (entries.last?.hubSeq ?? requestedAfter),
                      entries.allSatisfy({ $0.hubSeq > effectiveAfter && $0.hubSeq <= page.latestSeq }),
                      zip(entries, entries.dropFirst()).allSatisfy({ pair in
                          pair.0.hubSeq < pair.1.hubSeq
                      }),
                      !page.hasMore || (!entries.isEmpty && page.nextSeq < page.latestSeq) else {
                    throw ProtocolV2Error.invalidRecord("hub_backfill_cursor")
                }
                for entry in entries {
                    let current = db.hubCursor().applied
                    guard entry.hubSeq > current else { throw ProtocolV2Error.invalidRecord("hub_backfill_sequence") }
                    try await applyHubEvent(record: entry.record, sequence: entry.hubSeq, client: client)
                    bufferedHubEvents.removeValue(forKey: entry.hubSeq)
                }
                if entries.isEmpty || !page.hasMore {
                    if hubBackfillTarget <= page.latestSeq {
                        hubBackfillTarget = db.hubCursor().applied
                    }
                    break
                }
            }
        } catch {
            Self.logger.error("Hub 回补失败：\(error.localizedDescription, privacy: .public)")
            disconnectHub(scheduleReconnect: true)
        }
    }

    private func applyHubEvent(record: EventRecord, sequence: Int64, client: HubClient) async throws {
        let (_, item) = try processInbound(record: record, hubSeq: sequence, route: "hub_apply", peerId: deviceId)
        try await flushApplyAcks(client: client)
        _ = item
        drainPostAckPublishIntents()
    }

    private func flushApplyAcks(client: HubClient) async throws {
        while true {
            let pending = db.pendingApplyAcks()
            guard !pending.isEmpty else { scheduleApplyAckRetry(); return }
            do {
                let accepted = try await client.submitApplyAcks(pending.map(\.ack))
                let pendingById = Dictionary(uniqueKeysWithValues: pending.map { ($0.ack.eventId, $0) })
                var completed: [PendingApplyAck] = []
                var acceptedIds = Set<String>()
                for ack in accepted {
                    guard let original = pendingById[ack.eventId], acceptedIds.insert(ack.eventId).inserted,
                          ack.protocolVersion == 2, ack.senderDeviceId == original.ack.senderDeviceId,
                          ack.senderSeq == original.ack.senderSeq, ack.syncKey == original.ack.syncKey,
                          ack.sourceRevision == original.ack.sourceRevision, ack.route == "hub_apply",
                          ack.hubSeq == original.ack.hubSeq, ack.peerDeviceId == original.ack.peerDeviceId,
                          ack.status == "committed" || ack.status == "already_committed",
                          Database.parseTimestamp(ack.committedAt) != nil else {
                        throw ProtocolV2Error.invalidRecord("apply_ack_accepted")
                    }
                    completed.append(original)
                }
                guard completed.count == pending.count else { throw ProtocolV2Error.invalidRecord("apply_ack_missing") }
                try db.completeApplyAcks(completed)
                drainPostAckPublishIntents()
            } catch {
                let delay = backoff(for: pending.map(\.attempts).max() ?? 0)
                db.deferApplyAcks(eventIds: pending.map { $0.ack.eventId }, seconds: delay)
                scheduleApplyAckRetry()
                throw error
            }
        }
    }

    private func scheduleApplyAckRetry() {
        guard hub != nil else {
            applyAckRetryTask?.cancel(); applyAckRetryTask = nil; applyAckRetryDeadline = nil
            return
        }
        guard let deadline = db.nextApplyAckRetryDate() else {
            applyAckRetryTask?.cancel(); applyAckRetryTask = nil; applyAckRetryDeadline = nil
            return
        }
        if let existing = applyAckRetryDeadline, existing <= deadline, applyAckRetryTask != nil { return }
        applyAckRetryTask?.cancel(); applyAckRetryDeadline = deadline
        applyAckRetryTask = Task { [weak self] in
            let delay = max(0, deadline.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.applyAckRetryTask = nil; self.applyAckRetryDeadline = nil
            guard let client = self.hub else { return }
            try? await self.flushApplyAcks(client: client)
        }
    }

    public func pairedDevices(includeRevoked: Bool = false) -> [StoredSyncPeer] { db.listSyncPeers(includeRevoked: includeRevoked) }
    public func reconnectPeer(_ id: String) {
        routeGeneration[id, default: 0] &+= 1
        lanWebSocketClient.closePeer(id, resume: true); lanClient.cancelOutstandingRequests(for: id)
        try? db.requeueInflightDeliveries(targetScope: "peer:\(id)")
        cancelLANBlobRoute(peerId: id, requeue: true)
        if let route = routes[id] { startLANSession(peerId: id, route: route) }
    }
    public func revokePeer(_ id: String) throws {
        try db.revokePeer(deviceId: id, revoked: true)
        routeGeneration[id, default: 0] &+= 1; routes.removeValue(forKey: id)
        lanWebSocketClient.closePeer(id, resume: false); lanServer?.closeWebSockets(forPeer: id, resume: false)
        lanClient.cancelOutstandingRequests(for: id); lanBackfillTasks[id]?.cancel(); lanBackfillTasks[id] = nil
        cancelLANBlobRoute(peerId: id, requeue: true)
    }
    public func restorePeer(_ id: String) throws {
        guard let device = nearbyDevices.first(where: { $0.deviceId == id }) else {
            throw URLError(.resourceUnavailable)
        }
        beginJoin(device, requestId: UUID().uuidString.lowercased(), replaceExistingSpace: false)
    }

    public func prepareKeyRotation() async throws -> KeyRotationPlan {
        if db.preparedOutgoingKeyRotation(spaceId: activeSpaceId) != nil {
            return try await resumePreparedKeyRotation(finalizeUnavailable: true)
        }
        let fromEpoch = activeKeyEpoch
        let nextEpoch = activeKeyEpoch + 1
        let nextGroupKey = SyncCrypto.generateGroupKey()
        let settings = settingsProvider()
        let rotatesHubToken = settings.cloudEnabled && !settings.hubUrl.isEmpty
        let nextToken = rotatesHubToken ? SyncCrypto.base64UrlEncode(SyncCrypto.generateGroupKey()) : nil
        let rotationId = SyncCrypto.uuidV7()
        let createdAt = Database.timestamp(Date())
        let payload = KeyRotatePayload(
            spaceId: activeSpaceId, toKeyEpoch: nextEpoch,
            groupKey: SyncCrypto.base64UrlEncode(nextGroupKey),
            hubURL: settings.hubUrl.isEmpty ? nil : settings.hubUrl,
            hubToken: nextToken, rotatedByDeviceId: deviceId
        )
        let plaintext = try JSONEncoder.protocolV2.encode(payload)
        let envelope = try SyncCrypto.sealEnvelope(
            plaintext: plaintext, encKey: keys.encKey,
            aad: ProtocolV2.keyRotateAAD(
                spaceId: activeSpaceId, fromKeyEpoch: fromEpoch, toKeyEpoch: nextEpoch,
                rotationId: rotationId, senderDeviceId: deviceId, createdAt: createdAt
            ), flags: 0
        )
        let request = KeyRotateRequest(
            protocolVersion: 2, cryptoProfile: 1, spaceId: activeSpaceId,
            fromKeyEpoch: fromEpoch, toKeyEpoch: nextEpoch, senderDeviceId: deviceId,
            rotationId: rotationId, createdAt: createdAt,
            encryptedPayload: SyncCrypto.base64UrlEncode(envelope)
        )
        let body = try JSONEncoder.protocolV2.encode(request)
        let peers = db.listSyncPeers().filter { $0.revokedAt == nil && $0.authenticatedEpoch == fromEpoch }
        // 新槽先写入但不激活；随后持久化唯一请求体与目标快照，任何重试都复用这些字节。
        try SyncCrypto.saveGroupKey(nextGroupKey, spaceId: activeSpaceId, keyEpoch: nextEpoch)
        if let nextToken { try SyncCrypto.saveHubToken(nextToken, spaceId: activeSpaceId, keyEpoch: nextEpoch) }
        try db.prepareOutgoingKeyRotation(
            rotationId: rotationId, requestBody: body, requestSHA256: SyncCrypto.sha256Hex(body),
            spaceId: activeSpaceId, fromEpoch: fromEpoch, toEpoch: nextEpoch,
            hubTokenRotated: rotatesHubToken, targets: peers
        )
        return try await resumePreparedKeyRotation(finalizeUnavailable: true)
    }

    /// 恢复并完成唯一的 prepared 轮换。只有 pending 目标会发送；已提交对端收到完全相同请求并幂等确认。
    private func resumePreparedKeyRotation(finalizeUnavailable: Bool) async throws -> KeyRotationPlan {
        guard !rotationInFlight else { throw ProtocolV2Error.invalidRecord("key_rotation_in_progress") }
        guard let stored = db.preparedOutgoingKeyRotation(spaceId: activeSpaceId) else {
            throw ProtocolV2Error.invalidRecord("key_rotation_not_prepared")
        }
        guard stored.fromEpoch == activeKeyEpoch,
              SyncCrypto.sha256Hex(stored.requestBody) == stored.requestSHA256,
              let oldGroupKey = SyncCrypto.loadGroupKey(spaceId: stored.spaceId, keyEpoch: stored.fromEpoch),
              let nextGroupKey = SyncCrypto.loadGroupKey(spaceId: stored.spaceId, keyEpoch: stored.toEpoch) else {
            throw ProtocolV2Error.invalidRecord("key_rotation_recovery")
        }
        rotationInFlight = true
        defer { rotationInFlight = false }
        let oldKeys = try SyncCrypto.deriveKeys(
            groupKey: oldGroupKey, spaceId: stored.spaceId, keyEpoch: stored.fromEpoch
        )
        let authenticator = LANRequestAuthenticator(
            deviceId: deviceId, spaceId: stored.spaceId,
            keyEpoch: stored.fromEpoch, key: oldKeys.lanAuthKey
        )
        let peers = Dictionary(uniqueKeysWithValues: db.listSyncPeers().map { ($0.deviceId, $0) })
        for target in stored.targets where target.state == "pending" {
            guard let peer = peers[target.deviceId], peer.revokedAt == nil,
                  let route = routes[target.deviceId], let pin = route.tlsSPKIPin,
                  pin == peer.tlsSPKISHA256 else {
                if finalizeUnavailable {
                    db.updateOutgoingKeyRotationTarget(
                        rotationId: stored.rotationId, deviceId: target.deviceId,
                        delivered: false, error: "设备不在线或已撤销，必须重新配对"
                    )
                }
                continue
            }
            var delivered = false
            var attempt = target.attempts
            while !delivered && attempt < 2 {
                do {
                    var headers = authenticator.headers(method: .POST, pathAndQuery: "/lan/v2/key-rotate")
                    headers.replaceOrAdd(name: "Content-Type", value: "application/json")
                    let response = try await lanClient.request(
                        endpoint: route.endpoint, pinnedSPKI: pin, method: .POST,
                        pathAndQuery: "/lan/v2/key-rotate", headers: headers,
                        body: stored.requestBody, dialKey: target.deviceId
                    )
                    guard response.status == .ok else { throw ProtocolV2Error.invalidRecord("key_rotate_response") }
                    let decoded = try JSONDecoder.protocolV2.decode(KeyRotateResponse.self, from: response.body)
                    guard decoded.protocolVersion == 2, decoded.toKeyEpoch == stored.toEpoch,
                          decoded.status == "committed" || decoded.status == "already_committed" else {
                        throw ProtocolV2Error.invalidRecord("key_rotate_response")
                    }
                    db.updateOutgoingKeyRotationTarget(
                        rotationId: stored.rotationId, deviceId: target.deviceId, delivered: true
                    )
                    delivered = true
                } catch {
                    attempt += 1
                    db.updateOutgoingKeyRotationTarget(
                        rotationId: stored.rotationId, deviceId: target.deviceId,
                        delivered: false, terminalFailure: attempt >= 2,
                        error: error.localizedDescription
                    )
                }
            }
        }
        guard let finalized = db.preparedOutgoingKeyRotation(spaceId: activeSpaceId),
              finalized.targets.allSatisfy({ $0.state != "pending" }) else {
            throw ProtocolV2Error.invalidRecord("key_rotation_waiting_for_routes")
        }
        let nextDerived = try SyncCrypto.deriveKeys(
            groupKey: nextGroupKey, spaceId: finalized.spaceId, keyEpoch: finalized.toEpoch
        )
        _ = try db.commitKeyRotation(
            rotationId: finalized.rotationId, requestSHA256: finalized.requestSHA256,
            spaceId: finalized.spaceId, fromEpoch: finalized.fromEpoch, toEpoch: finalized.toEpoch,
            senderDeviceId: deviceId, activatePreparedOutgoing: true
        )
        installCommittedRotationInMemory(derivedKeys: nextDerived, toEpoch: finalized.toEpoch)
        applySettings()
        return .init(
            spaceId: finalized.spaceId, fromEpoch: finalized.fromEpoch, toEpoch: finalized.toEpoch,
            deliveredDeviceNames: finalized.targets.filter { $0.state == "delivered" }.map(\.deviceName),
            missedDeviceNames: finalized.targets.filter { $0.state == "failed" }.map(\.deviceName),
            hubTokenRotated: finalized.hubTokenRotated
        )
    }

    public func hubDevices() async throws -> Data { guard let hub else { throw HubClientError.disconnected }; return try await hub.devices() }
    public func hubDeviceSnapshot() async throws -> HubDevicesResponse { guard let hub else { throw HubClientError.disconnected }; return try await hub.deviceSnapshot() }
    public func hubRecords(before: Int64?, limit: Int = 30) async throws -> Data { guard let hub else { throw HubClientError.disconnected }; return try await hub.records(before: before, limit: limit) }
    public func hubRecordSnapshot(before: Int64?, limit: Int = 30) async throws -> HubRecordsResponse { guard let hub else { throw HubClientError.disconnected }; return try await hub.recordSnapshot(before: before, limit: limit) }
    public func deleteHubRecord(_ sequence: Int64) async throws { guard let hub else { throw HubClientError.disconnected }; try await hub.deleteRecord(sequence: sequence) }
    public func clearHubRecords(through sequence: Int64, deleteBlobs: Bool) async throws -> Data { guard let hub else { throw HubClientError.disconnected }; return try await hub.clearRecords(through: sequence, deleteBlobs: deleteBlobs) }
    public func hubHealth() async throws -> HubHealth {
        let probe = try makeHubProbeClient()
        return try await probe.health()
    }

    public func testHubCredentials() async throws -> HubCredentialCheckResult {
        let probe = try makeHubProbeClient()
        let health = try await probe.health()
        do {
            let devices = try await probe.deviceSnapshot()
            return .init(health: health, devices: devices)
        } catch HubClientError.http(let status, let code) {
            switch (status, code) {
            case (401, _), (_, "invalid_hub_token"): throw HubCredentialCheckError.invalidToken
            case (_, "space_mismatch"): throw HubCredentialCheckError.spaceMismatch
            case (_, "key_epoch_mismatch"): throw HubCredentialCheckError.keyEpochMismatch
            case (_, "invalid_hub_identity"): throw HubCredentialCheckError.invalidIdentity
            case (_, "device_revoked"): throw HubCredentialCheckError.deviceRevoked
            case (404, _), (405, _): throw HubCredentialCheckError.authenticatedEndpointUnavailable
            case (403, _): throw HubCredentialCheckError.forbidden(code)
            default: throw HubClientError.http(status, code)
            }
        }
    }

    private func makeHubProbeClient() throws -> HubClient {
        let settings = settingsProvider()
        guard let url = URL(string: settings.hubUrl), !currentHubToken().isEmpty else {
            throw HubClientError.disconnected
        }
        return try HubClient(
            baseURL: url, deviceId: deviceId, spaceId: activeSpaceId,
            keyEpoch: activeKeyEpoch, token: currentHubToken()
        )
    }

    public func clearRegenerableCaches() async -> StorageBreakdown {
        sourceIconMaintenance = true
        let running = sourceIconTask
        sourceIconTask?.cancel()
        if let running { await running.value }
        sourceIconTask = nil
        let database = db
        let result = await Task.detached(priority: .utility) {
            database.clearRegenerableCaches()
        }.value
        reconcileSourceIconRoutesForActiveEpoch()
        sourceIconMaintenance = false
        kickSourceIconDispatch()
        return result
    }

    public func queueSourceIcon(hash: String, localFile: String?, download: Bool) throws {
        let scopes = download ? availableSourceIconDownloadScopes() : sourceIconUploadTargetScopes()
        if scopes.isEmpty {
            try db.queueSourceIconRoute(
                hash: hash, localFile: localFile, keyEpoch: activeKeyEpoch,
                targetScope: "unrouted", direction: download ? "download" : "upload"
            )
        } else {
            for scope in scopes {
                try db.queueSourceIconRoute(
                    hash: hash, localFile: localFile, keyEpoch: activeKeyEpoch,
                    targetScope: scope, direction: download ? "download" : "upload"
                )
            }
        }
        kickSourceIconDispatch()
    }

    private func sourceIconUploadTargetScopes() -> [String] {
        var scopes: [String] = []
        let settings = settingsProvider()
        if settings.cloudEnabled, !settings.hubUrl.isEmpty { scopes.append("hub") }
        scopes.append(contentsOf: db.listSyncPeers().filter { $0.revokedAt == nil }.map { "peer:\($0.deviceId)" })
        return Array(Set(scopes)).sorted()
    }

    private func availableSourceIconDownloadScopes() -> [String] {
        var scopes = routes.keys.map { "peer:\($0)" }
        if hub != nil { scopes.append("hub") }
        return Array(Set(scopes)).sorted()
    }

    private func reconcileSourceIconRoutesForActiveEpoch() {
        db.reconcileSourceIconRoutes(
            keyEpoch: activeKeyEpoch,
            uploadTargetScopes: sourceIconUploadTargetScopes(),
            downloadSourceScopes: availableSourceIconDownloadScopes()
        )
    }

    private func kickSourceIconDispatch() {
        guard settingsProvider().syncEnabled, !sourceIconMaintenance, sourceIconTask == nil else { return }
        sourceIconTask = Task { [weak self] in
            guard let self else { return }
            await self.processSourceIcons()
            self.sourceIconTask = nil
            self.scheduleSourceIconRetry()
            if !self.db.pendingSourceIconRoutes(keyEpoch: self.activeKeyEpoch, limit: 1).isEmpty {
                self.kickSourceIconDispatch()
            }
        }
    }

    private func processSourceIcons() async {
        for job in db.pendingSourceIconRoutes(keyEpoch: activeKeyEpoch) where !Task.isCancelled {
            do {
                if job.targetScope == "unrouted" {
                    let scopes = job.direction == "download"
                        ? availableSourceIconDownloadScopes() : sourceIconUploadTargetScopes()
                    guard !scopes.isEmpty else { throw HubClientError.disconnected }
                    try db.expandUnroutedSourceIcon(job, targetScopes: scopes)
                } else if job.direction == "download" {
                    try await downloadSourceIcon(job)
                } else {
                    try await uploadSourceIcon(job)
                }
            } catch {
                db.updateSourceIconRoute(
                    job, state: "failed", error: error.localizedDescription,
                    retryAfter: backoff(for: job.attempts)
                )
            }
        }
    }

    private func scheduleSourceIconRetry() {
        guard settingsProvider().syncEnabled,
              let deadline = db.nextSourceIconRetryDate(keyEpoch: activeKeyEpoch) else {
            sourceIconRetryTask?.cancel(); sourceIconRetryTask = nil; return
        }
        sourceIconRetryTask?.cancel()
        sourceIconRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.1, deadline.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.sourceIconRetryTask = nil
            self.kickSourceIconDispatch()
        }
    }

    private func uploadSourceIcon(_ job: PendingSourceIconRoute) async throws {
        guard job.keyEpoch == activeKeyEpoch else { throw ProtocolV2Error.invalidRecord("app_icon_epoch") }
        let relative = job.localFile ?? "app-icons/\(job.iconHash).png"
        let source = db.dataDir.appendingPathComponent(relative)
        let plaintext = try Data(contentsOf: source)
        guard !plaintext.isEmpty, SyncCrypto.sha256Hex(plaintext) == job.iconHash else {
            throw ProtocolV2Error.invalidRecord("app_icon_plaintext")
        }
        let envelope = try cachedAppIconEnvelope(hash: job.iconHash, plaintext: plaintext)
        if job.targetScope == "hub" {
            guard let hub else { throw HubClientError.disconnected }
            try await hub.putAppIcon(hash: job.iconHash, envelope: envelope)
        } else if job.targetScope.hasPrefix("peer:") {
            let peerId = String(job.targetScope.dropFirst("peer:".count))
            guard let route = routes[peerId], let pin = route.tlsSPKIPin else { throw HubClientError.disconnected }
            let path = "/v2/assets/app-icon/\(job.iconHash)"
            let auth = LANRequestAuthenticator(
                deviceId: deviceId, spaceId: activeSpaceId,
                keyEpoch: activeKeyEpoch, key: keys.lanAuthKey
            )
            var headers = auth.headers(method: .PUT, pathAndQuery: path)
            headers.replaceOrAdd(name: "Content-Type", value: "application/octet-stream")
            let response = try await lanClient.request(
                endpoint: route.endpoint, pinnedSPKI: pin, method: .PUT,
                pathAndQuery: path, headers: headers, body: envelope, dialKey: peerId
            )
            guard (200..<300).contains(response.status.code) else {
                throw ProtocolV2Error.invalidRecord("app_icon_put")
            }
        } else {
            throw ProtocolV2Error.invalidRecord("app_icon_target")
        }
        db.updateSourceIconRoute(job, state: "completed", localFile: relative)
    }

    private func downloadSourceIcon(_ job: PendingSourceIconRoute) async throws {
        guard job.keyEpoch == activeKeyEpoch else { throw ProtocolV2Error.invalidRecord("app_icon_epoch") }
        let relative = "app-icons/\(job.iconHash).png"
        let destination = db.dataDir.appendingPathComponent(relative)
        if let existing = try? Data(contentsOf: destination), SyncCrypto.sha256Hex(existing) == job.iconHash {
            db.updateSourceIconRoute(job, state: "completed", localFile: relative)
            return
        }
        let envelope: Data
        if job.targetScope == "hub" {
            guard let hub else { throw HubClientError.disconnected }
            envelope = try await hub.getAppIcon(hash: job.iconHash)
        } else if job.targetScope.hasPrefix("peer:") {
            let peerId = String(job.targetScope.dropFirst("peer:".count))
            guard let route = routes[peerId], let pin = route.tlsSPKIPin else { throw HubClientError.disconnected }
            let path = "/v2/assets/app-icon/\(job.iconHash)"
            let auth = LANRequestAuthenticator(
                deviceId: deviceId, spaceId: activeSpaceId,
                keyEpoch: activeKeyEpoch, key: keys.lanAuthKey
            )
            let response = try await lanClient.request(
                endpoint: route.endpoint, pinnedSPKI: pin, method: .GET,
                pathAndQuery: path, headers: auth.headers(method: .GET, pathAndQuery: path),
                dialKey: peerId
            )
            guard response.status == .ok,
                  response.headers.first(name: "X-Key-Epoch") == String(job.keyEpoch),
                  response.headers.first(name: "Content-Type")?.lowercased().hasPrefix("application/octet-stream") == true else {
                throw ProtocolV2Error.invalidRecord("app_icon_get")
            }
            envelope = response.body
        } else {
            throw ProtocolV2Error.invalidRecord("app_icon_target")
        }
        guard (34...131_072).contains(envelope.count),
              SyncCrypto.appIconEnvelopeKeyEpoch(envelope) == job.keyEpoch else {
            throw HubClientError.disconnected
        }
        let plaintext = try SyncCrypto.openAppIconEnvelope(
            envelope: envelope, expectedKeyEpoch: job.keyEpoch,
            encKey: keys.encKey,
            aad: ProtocolV2.appIconAAD(
                spaceId: activeSpaceId, keyEpoch: job.keyEpoch, iconHash: job.iconHash
            )
        )
        guard !plaintext.isEmpty, SyncCrypto.sha256Hex(plaintext) == job.iconHash else {
            throw ProtocolV2Error.invalidRecord("app_icon_envelope")
        }
        try plaintext.write(to: destination, options: .atomic)
        db.completeSourceIconDownloads(hash: job.iconHash, keyEpoch: job.keyEpoch, localFile: relative)
        reconcileSourceIconRoutesForActiveEpoch()
    }

    private func cachedAppIconEnvelope(hash: String, plaintext: Data) throws -> Data {
        let directory = db.dataDir
            .appendingPathComponent("files/app-icon-envelopes", isDirectory: true)
            .appendingPathComponent(activeSpaceId, isDirectory: true)
            .appendingPathComponent(String(activeKeyEpoch), isDirectory: true)
        let destination = directory.appendingPathComponent("\(hash).envelope")
        let aad = ProtocolV2.appIconAAD(
            spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, iconHash: hash
        )
        if let cached = try? Data(contentsOf: destination),
           SyncCrypto.appIconEnvelopeKeyEpoch(cached) == activeKeyEpoch,
           let opened = try? SyncCrypto.openAppIconEnvelope(
               envelope: cached, expectedKeyEpoch: activeKeyEpoch, encKey: keys.encKey, aad: aad
           ), opened == plaintext, SyncCrypto.sha256Hex(opened) == hash {
            return cached
        }
        let envelope = try SyncCrypto.sealAppIconEnvelope(
            plaintext: plaintext, keyEpoch: activeKeyEpoch, encKey: keys.encKey, aad: aad
        )
        guard (34...131_072).contains(envelope.count) else { throw ProtocolV2Error.eventTooLarge }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try envelope.write(to: destination, options: .atomic)
        return envelope
    }

    /// 本地采集先进入业务表；媒体在 Lane 3 从不可变快照完成至少一条可用路线后，
    /// 再把 blob_id 与 upsert_item 事件同事务挂回，避免事件先于附件可取。
    public func prepareBlobIfNeeded(_ item: ClipboardItem) {
        guard item.blobId == nil, item.kind == .image || item.kind == .files else { return }
        if item.kind == .image, item.sizeBytes <= Int64(ProtocolV2.inlineBlobLimit) { return }
        let settings = settingsProvider()
        let limit = Int64(settings.autoUploadMaxMB) * 1_024 * 1_024
        guard settings.autoUploadMaxMB > 0, item.sizeBytes <= limit,
              hub != nil || !routes.isEmpty,
              blobPreparationInFlight.insert(item.syncKey).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { blobPreparationInFlight.remove(item.syncKey) }
            var leaseId: String?
            do {
                guard db.isCurrentContentVersion(syncKey: item.syncKey, sourceRevision: item.sourceRevision) else {
                    throw ProtocolV2Error.invalidRecord("stale_source_revision")
                }
                let snapshot: URL
                let isGeneratedZIP: Bool
                if item.kind == .image {
                    snapshot = db.dataDir.appendingPathComponent(item.content)
                    isGeneratedZIP = false
                } else {
                    let entries = item.fileEntries
                    guard !entries.isEmpty, entries.allSatisfy(\.exists) else {
                        throw ProtocolV2Error.invalidRecord("local_file_missing")
                    }
                    if entries.count == 1, !entries[0].isDir {
                        let source = URL(fileURLWithPath: entries[0].path)
                        let destination = db.dataDir.appendingPathComponent(
                            "files/\(SyncCrypto.uuidV7()).\(source.pathExtension.isEmpty ? "blob" : source.pathExtension)"
                        )
                        leaseId = try db.createFileLease(
                            path: destination.path, syncKey: item.syncKey,
                            sourceRevision: item.sourceRevision, purpose: "upload_snapshot",
                            reservedBytes: item.sizeBytes
                        )
                        snapshot = try await Task.detached(priority: .utility) {
                            try Self.copyImmutableFileSnapshot(source: source, destination: destination, quotaBytes: limit)
                        }.value
                        isGeneratedZIP = false
                    } else {
                        let destination = db.dataDir.appendingPathComponent("files/\(SyncCrypto.uuidV7()).zip")
                        leaseId = try db.createFileLease(
                            path: destination.path, syncKey: item.syncKey,
                            sourceRevision: item.sourceRevision, purpose: "generated_zip",
                            reservedBytes: min(limit, max(0, item.sizeBytes))
                        )
                        snapshot = try await Task.detached(priority: .utility) {
                            try StreamingZIP.createSnapshot(
                                from: entries.map { URL(fileURLWithPath: $0.path) },
                                destination: destination, quotaBytes: limit
                            ).url
                        }.value
                        isGeneratedZIP = true
                    }
                }
                let actualSize = try snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) ?? item.sizeBytes
                guard actualSize <= limit else { throw ProtocolV2Error.invalidRecord("auto_upload_limit") }
                try await performBlobUpload(
                    syncKey: item.syncKey, sourceRevision: item.sourceRevision,
                    snapshot: snapshot, sizeBytes: actualSize,
                    isGeneratedZIP: isGeneratedZIP, leaseId: leaseId
                )
            } catch {
                if let leaseId { db.finishFileLease(leaseId, published: false) }
                Self.logger.error("Blob 快照或上传失败：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func resumePendingBlobPreparation() {
        guard hub != nil || !routes.isEmpty else { return }
        for item in db.itemsAwaitingBlob() { prepareBlobIfNeeded(item) }
        retryPendingBlobRouteJobs()
    }

    private func retryPendingBlobRouteJobs() {
        for job in db.pendingBlobRouteJobs() {
            let jobKey = "\(job.spaceId)|\(job.keyEpoch)|\(job.syncKey)|\(job.sourceRevision)|\(job.blobId)|\(job.targetScope)"
            guard db.isDispatchableBlobVersion(
                    syncKey: job.syncKey, sourceRevision: job.sourceRevision, blobId: job.blobId
                  ),
                  blobPreparationInFlight.insert(jobKey).inserted else { continue }
            let transport: (any BlobTransport)?
            if job.targetScope == "hub", let hub { transport = HubBlobTransport(client: hub) }
            else if job.targetScope.hasPrefix("peer:"),
                    let route = routes[String(job.targetScope.dropFirst(5))], let pin = route.tlsSPKIPin {
                let peerId = String(job.targetScope.dropFirst(5))
                let generation = routeGeneration[peerId, default: 0]
                transport = LANBlobTransport(
                    client: lanClient, endpoint: route.endpoint, pin: pin,
                    authenticator: .init(deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, key: keys.lanAuthKey),
                    peerId: peerId, routeGeneration: generation,
                    routeValidator: { [weak self] peerId, generation in
                        await self?.isCurrentLANBlobRoute(peerId: peerId, generation: generation) ?? false
                    }
                )
            } else { transport = nil }
            guard let transport else {
                blobPreparationInFlight.remove(jobKey)
                continue
            }
            Task { [weak self] in
                guard let self else { return }
                defer { blobPreparationInFlight.remove(jobKey) }
                do {
                    let result = try await blobService.upload(
                        syncKey: job.syncKey, sourceRevision: job.sourceRevision, targetScope: job.targetScope,
                        snapshot: URL(fileURLWithPath: job.snapshotFile), isGeneratedZIP: job.isGeneratedZIP,
                        keys: keys, transport: transport, transferId: job.transferId
                    )
                    guard result.blobId == job.blobId else { throw ProtocolV2Error.invalidRecord("blob_version_mismatch") }
                    if let lan = transport as? LANBlobTransport,
                       !(await lan.routeValidator(lan.peerId, lan.routeGeneration)) {
                        throw BlobTransportError.staleLANRoute(
                            peerId: lan.peerId, expectedGeneration: lan.routeGeneration
                        )
                    }
                    try db.markBlobRouteReady(
                        syncKey: job.syncKey, sourceRevision: job.sourceRevision,
                        blobId: job.blobId, targetScope: job.targetScope
                    )
                    kickDispatch()
                } catch {
                    Self.logger.error("Blob 路线重试失败：\(error.localizedDescription, privacy: .public)")
                    scheduleBlobRouteRetry()
                }
            }
        }
        scheduleBlobRouteRetry()
    }

    private func scheduleBlobRouteRetry() {
        guard let deadline = db.nextBlobRouteJobRetryDate(), hub != nil || !routes.isEmpty else {
            blobRouteRetryTask?.cancel(); blobRouteRetryTask = nil; blobRouteRetryDeadline = nil
            return
        }
        if let existing = blobRouteRetryDeadline, existing <= deadline, blobRouteRetryTask != nil { return }
        blobRouteRetryTask?.cancel(); blobRouteRetryDeadline = deadline
        blobRouteRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0.1, deadline.timeIntervalSinceNow))) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.blobRouteRetryTask = nil; self.blobRouteRetryDeadline = nil
            self.retryPendingBlobRouteJobs()
        }
    }

    private func isCurrentLANBlobRoute(peerId: String, generation: UInt64) -> Bool {
        settingsProvider().syncEnabled && settingsProvider().lanEnabled
            && routeGeneration[peerId, default: 0] == generation
            && routes[peerId] != nil
            && db.listSyncPeers().contains { $0.deviceId == peerId && $0.revokedAt == nil }
    }

    public func uploadBlobIfAllowed(
        syncKey: String, snapshot: URL, sizeBytes: Int64, isGeneratedZIP: Bool = false
    ) {
        let settings = settingsProvider()
        guard settings.autoUploadMaxMB > 0, sizeBytes <= Int64(settings.autoUploadMaxMB) * 1_024 * 1_024 else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let item = db.item(syncKey: syncKey) else { throw ProtocolV2Error.invalidRecord("unknown_sync_key") }
                try await performBlobUpload(
                    syncKey: syncKey, sourceRevision: item.sourceRevision,
                    snapshot: snapshot, sizeBytes: sizeBytes, isGeneratedZIP: isGeneratedZIP,
                    leaseId: nil
                )
            }
            catch { Self.logger.error("Blob 上传失败：\(error.localizedDescription, privacy: .public)") }
        }
    }

    private func performBlobUpload(
        syncKey: String, sourceRevision: String, snapshot: URL, sizeBytes: Int64,
        isGeneratedZIP: Bool, leaseId: String?
    ) async throws {
        defer { scheduleBlobRouteRetry() }
        let settings = settingsProvider()
        guard settings.autoUploadMaxMB > 0,
              sizeBytes <= Int64(settings.autoUploadMaxMB) * 1_024 * 1_024 else {
            throw ProtocolV2Error.invalidRecord("auto_upload_limit")
        }
        let peers = Dictionary(uniqueKeysWithValues: db.listSyncPeers().map { ($0.deviceId, $0) })
        var transports: [(String, any BlobTransport)] = routes.compactMap { peerId, route in
            guard let pin = route.tlsSPKIPin, peers[peerId]?.revokedAt == nil else { return nil }
            let generation = routeGeneration[peerId, default: 0]
            return ("peer:\(peerId)", LANBlobTransport(
                client: lanClient, endpoint: route.endpoint, pin: pin,
                authenticator: .init(
                    deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, key: keys.lanAuthKey
                ), peerId: peerId, routeGeneration: generation,
                routeValidator: { [weak self] peerId, generation in
                    await self?.isCurrentLANBlobRoute(peerId: peerId, generation: generation) ?? false
                }
            ))
        }
        if let hub { transports.append(("hub", HubBlobTransport(client: hub))) }
        guard !transports.isEmpty else { throw HubClientError.disconnected }
        let lanRouteGenerations = Dictionary(uniqueKeysWithValues: routes.keys.map {
            ("peer:\($0)", routeGeneration[$0, default: 0])
        })
        let uploadKeys = keys
        guard db.isCurrentContentVersion(syncKey: syncKey, sourceRevision: sourceRevision) else {
            throw ProtocolV2Error.invalidRecord("stale_source_revision")
        }
        let results = await withTaskGroup(of: (String, String?, String?).self) { group in
            for (index, value) in transports.enumerated() {
                let (scope, transport) = value
                group.addTask { [blobService] in
                    do {
                        let result = try await blobService.upload(
                            syncKey: syncKey, sourceRevision: sourceRevision, targetScope: scope,
                            snapshot: snapshot, isGeneratedZIP: isGeneratedZIP,
                            keys: uploadKeys, transport: transport, transferId: SyncCrypto.uuidV7(),
                            leaseId: index == 0 ? leaseId : nil
                        )
                        return (scope, result.blobId, nil)
                    } catch { return (scope, nil, error.localizedDescription) }
                }
            }
            var values: [(String, String?, String?)] = []
            for await value in group { values.append(value) }
            return values
        }
        var completedBlobId: String?; var lastError: String?
        for (scope, blobId, error) in results {
            if let blobId {
                do {
                    if scope.hasPrefix("peer:"), let generation = lanRouteGenerations[scope] {
                        let peerId = String(scope.dropFirst(5))
                        guard isCurrentLANBlobRoute(peerId: peerId, generation: generation) else {
                            db.failBlobRouteJob(
                                syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId,
                                targetScope: scope, error: "stale_lan_blob_route", retryAfter: 2
                            )
                            continue
                        }
                    }
                    try db.markBlobRouteReady(
                        syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId, targetScope: scope
                    )
                    completedBlobId = blobId
                } catch {
                    lastError = error.localizedDescription
                    Self.logger.error("Blob 路线事实提交失败：\(error.localizedDescription, privacy: .public)")
                }
            } else if let error {
                lastError = error
                Self.logger.error("单条 Blob 路线失败：\(error, privacy: .public)")
            }
        }
        guard let completedBlobId else {
            throw ProtocolV2Error.invalidRecord(lastError ?? "blob_routes_unavailable")
        }
        try db.attachCompletedBlob(syncKey: syncKey, sourceRevision: sourceRevision, blobId: completedBlobId)
        if let leaseId { db.finishFileLease(leaseId, published: true) }
        retryPendingBlobRouteJobs()
        kickDispatch()
    }

    nonisolated private static func copyImmutableFileSnapshot(
        source: URL, destination: URL, quotaBytes: Int64
    ) throws -> URL {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let before = try source.resourceValues(forKeys: keys)
        guard before.isRegularFile == true, before.isSymbolicLink != true,
              let size = before.fileSize, Int64(size) <= quotaBytes else {
            throw ProtocolV2Error.invalidRecord("file_snapshot_source")
        }
        let partial = destination.appendingPathExtension("partial")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: partial)
        do {
            try FileManager.default.copyItem(at: source, to: partial)
            let after = try source.resourceValues(forKeys: keys)
            guard after.fileSize == before.fileSize,
                  after.contentModificationDate == before.contentModificationDate else {
                throw ProtocolV2Error.invalidRecord("file_changed_during_snapshot")
            }
            try FileManager.default.moveItem(at: partial, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private func downloadRemoteBlob(
        syncKey: String,
        sourceRevision: String,
        blobId: String,
        plaintextSHA256: String,
        plaintextBytes: Int64,
        chunkCount: Int,
        isGeneratedZIP: Bool,
        destination: URL,
        userInitiated: Bool,
        transferId: String
    ) async throws -> (peerId: String, generation: UInt64)? {
        let settings = settingsProvider()
        if !userInitiated {
            guard settings.autoDownloadMaxMB > 0,
                  plaintextBytes <= Int64(settings.autoDownloadMaxMB) * 1_024 * 1_024 else { return nil }
        } else {
            let available = Self.availableCapacity(at: destination.deletingLastPathComponent())
            guard available > 0, plaintextBytes <= available else {
                throw ProtocolV2Error.invalidRecord("insufficient_local_quota")
            }
        }
        var transports: [any BlobTransport] = []
        var lanGenerations: [String: UInt64] = [:]
        for (peerId, route) in routes {
            guard let pin = route.tlsSPKIPin,
                  db.listSyncPeers().contains(where: { $0.deviceId == peerId && $0.revokedAt == nil }) else { continue }
            let generation = routeGeneration[peerId, default: 0]
            lanGenerations["peer:\(peerId)"] = generation
            transports.append(LANBlobTransport(
                client: lanClient, endpoint: route.endpoint, pin: pin,
                authenticator: .init(deviceId: deviceId, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch, key: keys.lanAuthKey),
                peerId: peerId, routeGeneration: generation,
                routeValidator: { [weak self] peerId, generation in
                    await self?.isCurrentLANBlobRoute(peerId: peerId, generation: generation) ?? false
                }
            ))
        }
        if let hub { transports.append(HubBlobTransport(client: hub)) }
        let completedScope = try await blobService.download(
            syncKey: syncKey, sourceRevision: sourceRevision,
            blobId: blobId, expectedPlaintextSHA256: plaintextSHA256,
            expectedPlaintextBytes: plaintextBytes, chunkCount: chunkCount,
            isGeneratedZIP: isGeneratedZIP, destination: destination,
            keys: keys, transports: transports, transferId: transferId
        )
        guard completedScope.hasPrefix("peer:") else { return nil }
        let peerId = String(completedScope.dropFirst(5))
        guard let generation = lanGenerations[completedScope],
              isCurrentLANBlobRoute(peerId: peerId, generation: generation) else {
            throw BlobTransportError.staleLANRoute(
                peerId: peerId, expectedGeneration: lanGenerations[completedScope] ?? 0
            )
        }
        return (peerId, generation)
    }

    public func downloadRemoteBlob(syncKey: String, userInitiated: Bool = false) async throws {
        guard let blob = db.pendingRemoteBlob(syncKey: syncKey) else { return }
        var publicationLease: String?
        var publicationCreated: URL?
        var publicationCommitted = false
        defer {
            if let publicationLease {
                db.finishFileLease(publicationLease, published: publicationCommitted)
            }
            if !publicationCommitted, let publicationCreated {
                try? FileManager.default.removeItem(at: publicationCreated)
            }
        }
        if !userInitiated {
            let limit = Int64(settingsProvider().autoDownloadMaxMB) * 1_024 * 1_024
            guard limit > 0, blob.plaintextBytes <= limit else { return }
        }
        db.setRemoteFileState("downloading", for: blob)
        transfers = db.listTransferTasks()
        defer { transfers = db.listTransferTasks() }
        do {
            let lanCompletion = try await downloadRemoteBlob(
                syncKey: syncKey, sourceRevision: blob.sourceRevision,
                blobId: blob.blobId, plaintextSHA256: blob.plaintextSHA256,
                plaintextBytes: blob.plaintextBytes, chunkCount: blob.chunkCount,
                isGeneratedZIP: blob.isGeneratedZip, destination: blob.destination,
                userInitiated: userInitiated, transferId: blob.transferId
            )
            if let lanCompletion,
               !isCurrentLANBlobRoute(peerId: lanCompletion.peerId, generation: lanCompletion.generation) {
                throw BlobTransportError.staleLANRoute(
                    peerId: lanCompletion.peerId, expectedGeneration: lanCompletion.generation
                )
            }
        } catch {
            db.setRemoteFileState("failed", for: blob)
            transfers = db.listTransferTasks(); throw error
        }
        do {
            guard let generation = db.completedBlobTransferGeneration(blob) else {
                throw ProtocolV2Error.invalidRecord("stale_transfer_generation")
            }
            let published: URL
            if blob.isGeneratedZip {
                let destination = blob.destination.deletingPathExtension().appendingPathExtension("contents")
                let exactBytes = try await Task.detached(priority: .utility) {
                    try StreamingZIP.preflightExtraction(archive: blob.destination)
                }.value
                guard exactBytes >= 0 else { throw ProtocolV2Error.invalidRecord("zip_uncompressed_bytes") }
                publicationLease = try db.createFileLease(
                    path: destination.path, syncKey: blob.syncKey,
                    sourceRevision: blob.sourceRevision, purpose: "zip_publication",
                    reservedBytes: exactBytes,
                    expiresAfter: 7 * 86_400
                )
                _ = try await Task.detached(priority: .utility) {
                    try StreamingZIP.extractSnapshot(
                        archive: blob.destination, destination: destination, quotaBytes: exactBytes
                    )
                }.value
                publicationCreated = destination
                published = destination
            } else { published = blob.destination }
            try Task.checkCancellation()
            let localPath: String
            if !blob.isGeneratedZip, published.path.hasPrefix(db.dataDir.path + "/") {
                localPath = String(published.path.dropFirst(db.dataDir.path.count + 1))
            } else { localPath = published.path }
            guard try db.publishDownloadedBlob(blob, localPath: localPath, generation: generation) else {
                throw ProtocolV2Error.invalidRecord("stale_blob_binding")
            }
            publicationCommitted = true
            db.finishFileLease("inbound:\(blob.transferId)", published: true)
            drainPostAckPublishIntents()
        } catch {
            db.setRemoteFileState("failed", for: blob)
            throw error
        }
    }

    public func cancelTransfer(_ transferId: String) { Task { await blobService.cancel(transferId: transferId); transfers = db.listTransferTasks() } }
    public func retryTransfer(_ transferId: String, syncKey: String) {
        Task {
            await blobService.retry(transferId: transferId)
            if db.pendingRemoteBlob(syncKey: syncKey) != nil {
                try? await downloadRemoteBlob(syncKey: syncKey, userInitiated: true)
            } else {
                retryPendingBlobRouteJobs()
            }
        }
    }

    private func queryValue(_ name: String, in uri: String) -> String? {
        guard let components = URLComponents(string: "https://purepaste.local\(uri)") else { return nil }
        return components.queryItems?.first(where: { $0.name == name })?.value
    }

    nonisolated private static func availableCapacity(at directory: URL) -> Int64 {
        let reserve: Int64 = 64 * 1_024 * 1_024
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return max(0, (values?.volumeAvailableCapacityForImportantUsage ?? 0) - reserve)
    }
}
