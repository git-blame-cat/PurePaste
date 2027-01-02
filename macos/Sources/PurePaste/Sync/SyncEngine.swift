import AppKit
import CryptoKit
import Foundation
import Network
import OSLog
import SystemConfiguration

/// 合并型异步调度泵：多次触发合并为串行重跑，绝不并发重入。
@MainActor
final class CoalescingPump {
    private var pending = false
    private var task: Task<Void, Never>?
    private let work: @MainActor () async -> Void

    init(_ work: @escaping @MainActor () async -> Void) {
        self.work = work
    }

    func trigger() {
        pending = true
        guard task == nil else { return }
        task = Task { [weak self] in
            defer { self?.task = nil }
            while let self, self.pending {
                self.pending = false
                await self.work()
            }
        }
    }

    func cancel() {
        pending = false
        task?.cancel()
        task = nil
    }
}

struct NearbyLanDevice: Identifiable, @unchecked Sendable {
    var id: String { deviceId }
    let deviceId: String
    let deviceName: String
    let platform: String
    let spaceId: String
    let port: Int
    let isSameSpace: Bool
    let endpoint: NWEndpoint
    let tlsSPKIPin: String?
}

enum PairingJoinState: String, Sendable, Equatable {
    case spaceConflict = "space_conflict"
    case pending = "pending"
    case sasVerify = "sas_verify"
    case approved = "approved"
    case failed = "failed"
}

struct NearbyJoinAttempt: Identifiable, Sendable {
    var id: String { requestId }
    let requestId: String
    let targetDeviceId: String
    let targetDeviceName: String
    var comparisonCode: String
    var state: PairingJoinState
    var lastError: String?
}

struct IncomingPairRequest: Identifiable, Sendable {
    var id: String { requestId }
    let requestId: String
    let deviceId: String
    let deviceName: String
    let platform: String
    var comparisonCode: String
    let tlsSPKIPin: String
}

struct KeyRotationPlan: Sendable {
    let spaceId: String
    let fromEpoch: Int
    let toEpoch: Int
    let deliveredDeviceNames: [String]
    let missedDeviceNames: [String]
    let hubCutoverDone: Bool

    var summary: String {
        var parts = ["密钥已轮换至 epoch \(toEpoch)（Epoch Cutover）"]
        if !deliveredDeviceNames.isEmpty { parts.append("已送达：\(deliveredDeviceNames.joined(separator: "、"))") }
        if !missedDeviceNames.isEmpty { parts.append("待离线设备上线后自动下发：\(missedDeviceNames.joined(separator: "、"))") }
        if hubCutoverDone { parts.append("Hub 已完成 Epoch Cutover 并清空旧代次密文") }
        return parts.joined(separator: "\n")
    }
}

struct HubCredentialCheckResult: Sendable {
    let health: HubHealth
    let devices: HubDevicesResponse
}

struct DecryptedCloudRecordsPage: Sendable {
    let records: [DecryptedCloudRecord]
    let nextBeforeSequence: Int64?
    let hasMore: Bool
    let total: Int64
}

/// 同步引擎核心（状态管理、生命周期与泵调度；Hub / LAN / 配对轮换分别拆至 SyncEngine+*.swift）。
@MainActor
final class SyncEngine: ObservableObject {
    nonisolated static let logger = Logger(subsystem: "com.purepaste.app", category: "sync-v3")

    @Published var lanPeers: [SyncPeer] = []
    @Published private(set) var pairedPeers: [StoredSyncPeer] = []
    @Published var nearbyDevices: [NearbyLanDevice] = []
    @Published var lanScanning = false
    @Published var lanStatusText = "局域网同步未启用"
    @Published var joinAttempt: NearbyJoinAttempt?
    @Published var incomingPairRequest: IncomingPairRequest?
    @Published var transfers: [TransferTask] = []
    enum HubConnectionState: Sendable, Equatable {
        case connecting
        case connected
        case disconnected
    }

    @Published var hubConnectionState: HubConnectionState = .connecting
    @Published var hubConnected = false

    func setHubConnectionState(_ next: HubConnectionState) {
        hubConnectionState = next
        hubConnected = (next == .connected)
    }
    @Published var hubLatestSeq: Int64 = 0
    @Published private(set) var hubAppliedSeq: Int64 = 0
    @Published var hubServerVersion: String? = nil
    @Published var localLanPort: UInt16 = 0
    @Published var lanNetworkDetails = "正在读取网络接口…"
    @Published var activeSpaceId: String
    @Published var activeSpaceName: String
    @Published var activeKeyEpoch: Int

    let db: Database
    let deviceId: String
    var localDeviceId: String { deviceId }
    var deviceName: String { settingsProvider().resolvedDeviceName }
    let identity: DeviceIdentity
    let identityPin: String
    var localTLSSPKIPin: String { identityPin }
    let lanClient: LANHTTPClient
    let blobService: BlobTransferService
    let pairing: PairingCoordinator
    let peerDirectory = PeerDirectory()

    var keys: DerivedKeys
    var browser: NWBrowser?
    var lastBrowseResults: Set<NWBrowser.Result> = []
    var lanServer: LANHTTPServer?
    var lanGeneration: UInt64 = 0
    var resolvingPeerIds: Set<String> = []
    var pendingJoinDevice: NearbyLanDevice?
    var activeJoinEphemeral: PairingEphemeral?
    var activeJoinSessionKeys: PairingSessionKeys?
    var activeJoinTargetPin: String?
    var activeJoinRequestId: String?
    var hub: HubClient?
    var hubGeneration: UInt64 = 0
    var hubEpochStale = false
    var isLeavingAfterRemoval = false
    var lastObservedRemovedAtMs: Int64 = 0
    var lastPeerRoutePersistAt: [String: Date] = [:]
    var lastPublishedOnlinePeerIds: Set<String> = []
    var lanSubnets: [LocalIPv4Subnet] = []
    var peerProbes: [String?: Task<Void, Never>] = [:]
    var lastRunningTransferKeys: Set<String> = []
    var optionalIconAttemptCounts: [String: Int] = [:]
    var manualDownloadSyncKeys: Set<String> = []
    var hubConnectTask: Task<Void, Never>?
    var hubReconnectTask: Task<Void, Never>?
    var peerSweepTask: Task<Void, Never>?
    private lazy var prepPump = CoalescingPump { [weak self] in await self?.runPrepPass() }
    private lazy var lanPump = CoalescingPump { [weak self] in await self?.runLanPass() }
    private lazy var hubPump = CoalescingPump { [weak self] in await self?.runHubPass() }
    private lazy var blobPump = CoalescingPump { [weak self] in await self?.runBlobPump() }
    var reconnectDelayIndex = 0
    let backoffSeconds = [2, 5, 15, 30, 60, 300]
    let pathMonitor = NWPathMonitor()
    var wakeObserver: NSObjectProtocol?

    struct TransportConfigKey: Equatable {
        let syncEnabled: Bool
        let lanEnabled: Bool
        let cloudEnabled: Bool
        let hubUrl: String
        let hubPin: String
        let deviceName: String
    }
    var lastConfig: TransportConfigKey?

    var settingsProvider: () -> AppSettings {
        didSet { configurePolicy() }
    }

    var onCommittedRemoteItem: ((ClipboardItem) -> Void)?
    var onSyncStatusChanged: (() -> Void)?
    var onTransferProgressChanged: (() -> Void)?
    var onPairingConfigApplied: ((String?, String?) -> Void)?
    var onRotationHubConfigReceived: ((String?, String?) -> Void)?
    var onLocalDeviceRevoked: (() -> Void)?

    init(db: Database, deviceId: String, settingsProvider: @escaping () -> AppSettings) throws {
        self.db = db
        self.deviceId = deviceId.lowercased()
        self.settingsProvider = settingsProvider
        let initialName = settingsProvider().resolvedDeviceName
        let state: ActiveSyncState
        let groupKey: Data
        if let existing = try? db.activeSyncState(),
           !existing.spaceId.isEmpty,
           existing.keyEpoch >= 1,
           SyncCrypto.loadGroupKey(spaceId: existing.spaceId, keyEpoch: existing.keyEpoch) == nil {
            // 换机或备份还原导致旧空间主密钥丢失/不可解密时，100% 保留本地历史并切至全新独立空间（绝不在旧 spaceId 下塞新密钥）
            db.clearPendingRotationPlan()
            db.clearPendingPairConfirm()
            let freshSpaceId = SyncCrypto.uuidV7()
            let freshKey = SyncCrypto.generateGroupKey()
            try SyncCrypto.saveGroupKey(freshKey, spaceId: freshSpaceId, keyEpoch: 1)
            let freshKeys = try SyncCrypto.deriveKeys(groupKey: freshKey, spaceId: freshSpaceId, keyEpoch: 1)
            state = try db.resetToFreshLocalSpace(spaceId: freshSpaceId, spaceName: "\(initialName) 的同步空间", newKeys: freshKeys)
            groupKey = freshKey
        } else {
            let loaded = try db.loadOrCreateLocalSyncState(spaceName: "\(initialName) 的同步空间")
            if SyncCrypto.loadGroupKey(spaceId: loaded.spaceId, keyEpoch: loaded.keyEpoch) == nil {
                try SyncCrypto.saveGroupKey(SyncCrypto.generateGroupKey(), spaceId: loaded.spaceId, keyEpoch: loaded.keyEpoch)
            }
            guard let resolvedKey = SyncCrypto.loadGroupKey(spaceId: loaded.spaceId, keyEpoch: loaded.keyEpoch) else {
                throw SyncCryptoError.invalidGroupKey
            }
            state = loaded
            groupKey = resolvedKey
        }
        activeSpaceId = state.spaceId
        activeSpaceName = state.spaceName
        activeKeyEpoch = state.keyEpoch
        keys = try SyncCrypto.deriveKeys(groupKey: groupKey, spaceId: state.spaceId, keyEpoch: state.keyEpoch)
        identity = try SyncCrypto.loadOrCreateDeviceIdentity(deviceId: self.deviceId)
        db.localIdentity = identity
        identityPin = identity.spkiPin
        _ = try? db.ensureLocalMemberAttestations(keys: keys)
        lanClient = LANHTTPClient(identity: identity)
        blobService = BlobTransferService(database: db)
        pairing = PairingCoordinator(database: db, deviceId: self.deviceId, deviceName: initialName, identityPin: identityPin)
        localLanPort = SyncCrypto.stableLanPort(deviceId: self.deviceId)
        lastObservedRemovedAtMs = db.listRemovedPeers().map(\.removedAtMs).max() ?? 0
        hubAppliedSeq = db.hubCursor().applied
        pairedPeers = db.listSyncPeers(includeRevoked: false)
        configurePolicy()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.handleWake() } }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            var seenInterfaces = Set<String>()
            let interfaces = path.availableInterfaces.compactMap { iface -> String? in
                let label: String
                switch iface.type {
                case .wifi: label = "Wi‑Fi(\(iface.name))"
                case .wiredEthernet: label = "有线网络(\(iface.name))"
                default: return nil
                }
                return seenInterfaces.insert(label).inserted ? label : nil
            }
            let st = path.status == .satisfied ? "网络可用" : "网络不可用"
            let detail = ([st] + interfaces).joined(separator: " · ")
            let subnets = Self.activeIPv4Subnets()
            Task { @MainActor in
                guard let self else { return }
                self.lanNetworkDetails = detail
                self.handleLANNetworkChanged(subnets)
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))

        Task { [weak self, blobService] in
            await blobService.setProgressHandler { [weak self] snapshots in
                await MainActor.run {
                    guard let self else { return }
                    self.transfers = snapshots
                    let nextRunningKeys = Set(snapshots.filter { $0.state == "running" }.map(\.id))
                    let hadCompletedTransfer = !self.lastRunningTransferKeys.subtracting(nextRunningKeys).isEmpty
                    self.lastRunningTransferKeys = nextRunningKeys
                    // 进行中仅刷新内存卡片进度与速率（零 SQLite 读）；传输结束收起时补一次状态重载对齐最新库态
                    if hadCompletedTransfer {
                        self.onSyncStatusChanged?()
                    } else {
                        self.onTransferProgressChanged?()
                    }
                }
            }
        }
    }

    func configurePolicy() {
        let s = settingsProvider()
        db.configureSyncPolicy(deviceId: deviceId, autoUploadMaxMB: s.autoUploadMaxMB, syncSensitive: s.syncSensitive)
    }

    func publishPeerDirectoryState(notifyIfOnlineChanged: Bool = true) {
        lanPeers = peerDirectory.lanPeers
        nearbyDevices = peerDirectory.nearbyDevices
        refreshCachedPairedPeers()
        let nextOnline = peerDirectory.onlinePeerIds
        if nextOnline != lastPublishedOnlinePeerIds {
            lastPublishedOnlinePeerIds = nextOnline
            if notifyIfOnlineChanged {
                onSyncStatusChanged?()
            }
        }
    }

    /// 新成员落库后刷新缓存并复用最近一次 Bonjour 发现结果即时晋升直连路由。
    func handlePeersDiscoveredOrUpdated() {
        refreshCachedPairedPeers()
        if !lastBrowseResults.isEmpty {
            handleBrowseResults(lastBrowseResults)
        }
        scheduleLanPump()
    }

    func refreshCachedPairedPeers() {
        let db = self.db
        Task.detached(priority: .utility) { [weak self] in
            let peers = db.listSyncPeers(includeRevoked: false)
            await MainActor.run { [weak self] in
                guard let self, self.pairedPeers != peers else { return }
                self.pairedPeers = peers
            }
        }
    }

    func updateCachedHubAppliedSeq(_ seq: Int64) {
        if hubAppliedSeq != seq {
            hubAppliedSeq = seq
        }
    }

    var onlinePeerIds: Set<String> {
        peerDirectory.onlinePeerIds
    }

    func currentSpaceIdShort() -> String { String(activeSpaceId.prefix(8)) }
    func currentHubToken() -> String { SyncCrypto.loadHubToken(spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) ?? "" }
    func updateHubToken(_ token: String) { try? SyncCrypto.saveHubToken(token, spaceId: activeSpaceId, keyEpoch: activeKeyEpoch) }

    func updateSpaceName(_ rawName: String) {
        let trimmed = String(rawName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        let effective = trimmed.isEmpty ? "我的同步空间" : trimmed
        if let updated = try? db.updateSpaceName(effective, deviceId: deviceId, keys: keys) {
            activeSpaceName = updated.spaceName
            notifyLocalMutation()
            onSyncStatusChanged?()
        }
    }

    /// 对端设备名在 mDNS / LAN / Hub 侧更新时同步刷库与内存列表，驱动 UI 实时更新。
    func applyPeerDeviceNameIfChanged(deviceId targetId: String, name: String) {
        let lower = targetId.lowercased()
        guard lower != self.deviceId else { return }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !trimmed.isEmpty else { return }
        let dbChanged = db.updatePeerDeviceName(deviceId: lower, deviceName: trimmed)
        let dirChanged = peerDirectory.updatePeerDeviceName(deviceId: lower, name: trimmed)
        if dirChanged {
            publishPeerDirectoryState(notifyIfOnlineChanged: false)
        }
        if dbChanged || dirChanged {
            objectWillChange.send()
            onSyncStatusChanged?()
        }
    }

    static func formatSASCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 6 else { return trimmed }
        return "\(trimmed.prefix(3)) \(trimmed.suffix(3))"
    }

    static func formatPlatformName(_ platform: String) -> String {
        let lower = platform.lowercased()
        if lower.contains("mac") { return "macOS" }
        if lower.contains("win") { return "Windows" }
        if lower.contains("android") { return "Android" }
        return platform.isEmpty ? "未知设备" : platform
    }

    func pairingQrPayload() -> String {
        let s = settingsProvider()
        let host = Self.primaryLocalIPv4() ?? ProcessInfo.processInfo.hostName
        let payload = PairingQRCode(
            requestId: UUID().uuidString.lowercased(),
            targetDeviceId: deviceId,
            targetDeviceName: deviceName,
            targetTLSSPKISHA256: identityPin,
            spaceId: activeSpaceId,
            host: host,
            port: Int(localLanPort),
            hubURL: s.hubUrl.isEmpty ? nil : s.hubUrl,
            hubTLSSPKISHA256: s.resolvedHubTlsSpkiPin.isEmpty ? nil : s.resolvedHubTlsSpkiPin
        )
        guard let encoded = try? JSONEncoder.protocolV3.encode(payload) else { return "" }
        return "purepaste://pair?data=\(SyncCrypto.base64UrlEncode(encoded))"
    }

    // MARK: - 生命周期与配置变更

    func start() {
        lastConfig = nil
        applySettings()
    }

    func applySettings() {
        configurePolicy()
        let s = settingsProvider()
        let name = s.resolvedDeviceName
        Task { [pairing] in await pairing.updateDeviceName(name) }

        let next = TransportConfigKey(
            syncEnabled: s.syncEnabled, lanEnabled: s.lanEnabled, cloudEnabled: s.cloudEnabled,
            hubUrl: s.hubUrl, hubPin: s.resolvedHubTlsSpkiPin, deviceName: name
        )
        let prev = lastConfig
        lastConfig = next

        guard s.syncEnabled else {
            stop()
            lanStatusText = "多端同步未开启"
            return
        }
        if prev == nil || prev?.syncEnabled != next.syncEnabled || prev?.lanEnabled != next.lanEnabled || prev?.deviceName != next.deviceName {
            if s.lanEnabled { startLAN() } else { stopLAN(); lanStatusText = "局域网直连已关闭" }
        }
        if prev == nil || prev?.syncEnabled != next.syncEnabled || prev?.cloudEnabled != next.cloudEnabled || prev?.hubUrl != next.hubUrl || prev?.hubPin != next.hubPin || prev?.deviceName != next.deviceName {
            if let prev,
               prev.hubUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
                != next.hubUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() {
                // 切换 Hub 地址时清空旧服务器游标，避免新旧序列号空间不一致导致漏拉取
                db.saveTargetCursor(targetId: "hub", cursor: SyncWindowCursor())
                updateCachedHubAppliedSeq(0)
                hubLatestSeq = 0
            }
            if s.cloudEnabled, !s.hubUrl.isEmpty { connectHub() } else { disconnectHub(scheduleReconnect: false) }
        }
        notifyLocalMutation()
    }

    func stop() {
        stopLAN()
        disconnectHub(scheduleReconnect: false)
        prepPump.cancel()
        lanPump.cancel()
        hubPump.cancel()
        blobPump.cancel()
    }

    func reconnectNow() {
        hubEpochStale = false
        reconnectDelayIndex = 0
        hubReconnectTask?.cancel(); hubReconnectTask = nil
        stop()
        start()
    }

    /// 仅重连自建 Go Hub，不中断局域网监听与 mDNS 发现。
    func reconnectHubOnly() {
        hubEpochStale = false
        reconnectDelayIndex = 0
        hubReconnectTask?.cancel(); hubReconnectTask = nil
        disconnectHub(scheduleReconnect: false)
        let s = settingsProvider()
        if s.syncEnabled && s.cloudEnabled && !s.hubUrl.isEmpty {
            connectHub()
            scheduleHubPump()
        }
        onSyncStatusChanged?()
    }

    func reconnectAllLANPeers() {
        for peerId in peerDirectory.routedPeerIds {
            lanClient.cancelOutstandingRequests(for: peerId)
        }
        refreshNearbyDevices()
        notifyLocalMutation()
    }

    func reconnectPeer(_ peerId: String) {
        let lower = peerId.lowercased()
        lanClient.cancelOutstandingRequests(for: lower)
        if peerDirectory.route(for: lower) != nil {
            Task { await syncWithLANPeer(peerId: lower) }
        } else {
            probeOfflinePairedPeers(targetPeerId: lower)
        }
    }

    func refreshNearbyDevices() {
        guard settingsProvider().syncEnabled, settingsProvider().lanEnabled else {
            stopLAN(); lanStatusText = "局域网直连已关闭"; return
        }
        startBrowser()
        probeOfflinePairedPeers()
    }

    private func handleWake() {
        reconnectDelayIndex = 0
        if settingsProvider().syncEnabled { reconnectNow() }
    }

    func notifyLocalMutation() {
        guard settingsProvider().syncEnabled else { return }
        scheduleSyncPump()
        scheduleBlobPump()
    }

    func kickDispatch() {
        notifyLocalMutation()
    }

    func downloadRemoteBlob(syncKey: String, userInitiated: Bool = false) async throws {
        if userInitiated { manualDownloadSyncKeys.insert(syncKey) }
        db.requestManualAction(syncKey: syncKey, channel: "lan", action: .download)
        onSyncStatusChanged?()
        await runBlobPump()
    }

    /// 超阈值大文件直写用户选定的外部位置（不落盘 files/received/，不占应用内部配额，记为 local_state='external'）。
    func downloadRemoteBlobToExternal(syncKey: String, destinationURL: URL) async throws {
        guard let work = db.primaryRequiredBlobWork(syncKey: syncKey) else {
            throw ProtocolV3Error.invalidRecord("blob_missing")
        }
        let onlineIds = peerDirectory.onlinePeerIds
        let activePeersById = Dictionary(uniqueKeysWithValues: db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
        let lanSource = pickBestLANSource(syncKey: syncKey, activePeersById: activePeersById)
        let hubSource = (work.blob.cloudAvailable && !hubEpochStale) ? hub : nil
        guard lanSource != nil || hubSource != nil else {
            throw HubClientError.disconnected
        }
        do {
            let (usedPeerId, _) = try await blobService.downloadBlob(
                blob: work.blob, keys: keys,
                lanPeer: lanSource, hub: hubSource,
                onlinePeerIds: onlineIds,
                externalDestination: destinationURL
            )
            if let usedPeerId, let itemKey = work.itemKey {
                await sendLANCompleteAck(peerId: usedPeerId, itemKey: itemKey)
            }
            onSyncStatusChanged?()
        } catch is CancellationError {
            onSyncStatusChanged?()
            throw CancellationError()
        } catch {
            if lanSource != nil, let hubSource {
                _ = try await blobService.downloadBlob(
                    blob: work.blob, keys: keys,
                    lanPeer: nil, hub: hubSource,
                    onlinePeerIds: onlineIds,
                    externalDestination: destinationURL
                )
                onSyncStatusChanged?()
                return
            }
            onSyncStatusChanged?()
            throw error
        }
    }

    func syncSingleItemNow(item: ClipboardItem, targetChannel: String) {
        let s = settingsProvider()
        let action: CardSyncAction
        if targetChannel == "hub" {
            action = item.cloudPresentation(
                hubConfigured: s.cloudEnabled && !s.hubUrl.isEmpty,
                hubConnected: hubConnected,
                syncSensitive: s.syncSensitive
            ).action
        } else {
            action = item.lanPresentation(
                onlinePeerCount: onlinePeerIds.count,
                lanEnabled: s.lanEnabled,
                syncSensitive: s.syncSensitive
            ).action
        }
        handleCardSyncAction(item: item, channel: targetChannel, action: action == .none ? .upload : action)
    }

    func retryTransfer(_ transferId: String, syncKey: String) {
        let channel = transferId.hasSuffix(":hub") ? "hub" : "lan"
        db.requestManualAction(syncKey: syncKey, channel: channel, action: .retry)
        notifyLocalMutation()
    }

    func cancelTransfer(_ transferId: String) {
        let parts = transferId.split(separator: ":", maxSplits: 1).map(String.init)
        let syncKey = parts.first
        let channel = parts.count > 1 ? parts[1] : nil
        if let syncKey {
            let matchingActive = transfers.first { $0.id == transferId }
            if matchingActive?.direction == "upload" && (channel == "hub" || matchingActive?.channel == "hub") {
                db.markCloudUploadCanceled(syncKey: syncKey)
            } else {
                db.clearNeedsBlobPull(syncKey: syncKey)
                manualDownloadSyncKeys.remove(syncKey)
            }
            Task { [blobService] in
                await blobService.cancel(syncKey: syncKey, channel: channel)
            }
        }
        transfers.removeAll { $0.id == transferId }
        onTransferProgressChanged?()
        onSyncStatusChanged?()
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state == "completed" || $0.state == "failed" }
        onSyncStatusChanged?()
    }

    func clearRegenerableCaches() async -> (removedFiles: Int, reclaimedBytes: Int64) {
        let fm = FileManager.default
        var count = 0
        var bytes: Int64 = 0
        for sub in ["thumbnails", "cloud-cache", "files/zips"] {
            let dir = db.dataDir.appendingPathComponent(sub, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for u in items {
                bytes += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if (try? fm.removeItem(at: u)) != nil { count += 1 }
            }
        }
        return (count, bytes)
    }

    func handleCardSyncAction(item: ClipboardItem, channel: String, action: CardSyncAction) {
        guard action != .none else { return }
        if action == .download { manualDownloadSyncKeys.insert(item.syncKey) }
        db.requestManualAction(syncKey: item.syncKey, channel: channel, action: action)
        onSyncStatusChanged?()
        notifyLocalMutation()
    }

    // MARK: - 正交三路同步调度泵（prepPump 后台准备与密封 / lanPump 多对端并发 / hubPump 独立云端推拉 + blobPump）

    func scheduleSyncPump() {
        schedulePrepPump()
        scheduleLanPump()
        scheduleHubPump()
    }

    func schedulePrepPump() { prepPump.trigger() }
    func scheduleLanPump() { lanPump.trigger() }
    func scheduleHubPump() { hubPump.trigger() }

    /// 后台准备泵：先登记轻量本机图片/应用图标 Blob 并一次密封（杜绝先推空壳再补挂二次重推），再异步定型大文件草稿 ZIP。
    private func runPrepPass() async {
        guard settingsProvider().syncEnabled else { return }
        let database = db
        let currentKeys = keys
        let blobSvc = blobService

        let registeredImmediate = await Self.registerImmediateMediaBlobsOffMain(db: database, blobService: blobSvc, keys: currentKeys)
        let sealedFirst = await Self.sealPendingSnapshotsOffMain(db: database, keys: currentKeys, limit: 64)
        if sealedFirst > 0 || registeredImmediate {
            scheduleLanPump()
            scheduleHubPump()
            if registeredImmediate {
                scheduleBlobPump()
            }
        }

        let finalizedDrafts = await Self.finalizePendingDraftFilesOffMain(db: database, blobService: blobSvc, keys: currentKeys)
        if finalizedDrafts {
            _ = await Self.sealPendingSnapshotsOffMain(db: database, keys: currentKeys, limit: 64)
            scheduleLanPump()
            scheduleHubPump()
            scheduleBlobPump()
        }
    }

    nonisolated private static func sealPendingSnapshotsOffMain(db: Database, keys: DerivedKeys, limit: Int) async -> Int {
        (try? db.preparePendingSnapshots(keys: keys, limit: limit)) ?? 0
    }

    /// 首次密封前登记本机图片与缓存来源应用图标 Blob，保证文本/图片条目单次密封、单次推送。
    nonisolated private static func registerImmediateMediaBlobsOffMain(
        db: Database,
        blobService: BlobTransferService,
        keys: DerivedKeys
    ) async -> Bool {
        var changed = false
        let imgItems = db.itemsNeedingImageBlobRegistration()
        let iconItems = db.itemsNeedingSourceIconRegistration()

        for imgItem in imgItems {
            let url = db.dataDir.appendingPathComponent(imgItem.content)
            if FileManager.default.fileExists(atPath: url.path),
               let blob = try? await blobService.prepareLocalFileBlob(
                syncKey: imgItem.syncKey, fileURL: url, role: "image",
                optional: false, isZip: false, fileName: url.lastPathComponent, keys: keys
               ) {
                try? db.registerLocalBlob(syncKey: imgItem.syncKey, blob: blob)
                changed = true
            }
        }
        for entry in iconItems {
            let iconURL = db.dataDir.appendingPathComponent("app-icons/\(entry.iconHash).png")
            if FileManager.default.fileExists(atPath: iconURL.path),
               let blob = try? await blobService.prepareLocalFileBlob(
                syncKey: entry.syncKey, fileURL: iconURL, role: "source_icon",
                optional: true, isZip: false, fileName: "\(entry.iconHash).png", keys: keys
               ) {
                try? db.registerLocalBlob(syncKey: entry.syncKey, blob: blob)
                changed = true
            }
        }
        return changed
    }

    /// 后台定型大文件/目录草稿（prep_state='pending_content'），绝不阻塞文本/图片首次密封与推送。
    nonisolated private static func finalizePendingDraftFilesOffMain(
        db: Database,
        blobService: BlobTransferService,
        keys: DerivedKeys
    ) async -> Bool {
        var changed = false
        let drafts = db.pendingDraftFileItems()
        for draft in drafts {
            do {
                _ = try await blobService.finalizeFilesItem(item: draft, keys: keys)
                changed = true
            } catch {
                db.markDraftPrepError(syncKey: draft.syncKey, error: error.localizedDescription)
                Self.logger.error("文件草稿定型失败 sync_key=\(draft.syncKey, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return changed
    }

    /// 独立局域网同步泵：续传待提交 confirm、下发待补发密钥轮换，并多对端并发执行双向同步（单台慢设备绝不拖住其他对端或云端 Hub）。
    private func runLanPass() async {
        guard settingsProvider().syncEnabled else { return }
        await resumePendingPairConfirmIfNeeded()
        let peerIds = peerDirectory.routedPeerIds
        guard !peerIds.isEmpty else { return }
        for peerId in peerIds {
            await deliverPendingRotationIfNeeded(peerId: peerId)
        }
        let tasks = peerIds.map { peerId in
            Task { @MainActor [weak self] in
                await self?.syncWithLANPeer(peerId: peerId)
            }
        }
        for task in tasks {
            await task.value
        }
    }

    /// 独立云端同步泵：不受大文件 ZIP 定型或局域网慢对端阻塞。
    private func runHubPass() async {
        guard settingsProvider().syncEnabled, settingsProvider().cloudEnabled, hub != nil, !hubEpochStale else { return }
        await syncWithHub()
    }

    func scheduleBlobPump() { blobPump.trigger() }

    func runBlobPump() async {
        let s = settingsProvider()
        guard s.syncEnabled else { return }
        // 1. Hub Blob 上传（循环排空、校验自动上传阈值并按 blob_id 防单轮重复重试）
        if s.cloudEnabled, hub != nil, !hubEpochStale {
            let maxAutoUploadBytes = Int64(max(0, s.autoUploadMaxMB)) * 1_024 * 1_024
            var attemptedUploadBlobIds = Set<String>()
            for _ in 0..<32 {
                guard hub != nil, !hubEpochStale else { break }
                let batch = db.pendingHubBlobUploads(maxAutoUploadBytes: maxAutoUploadBytes, limit: 16).filter {
                    attemptedUploadBlobIds.insert($0.blob.blobId).inserted
                }
                if batch.isEmpty { break }
                for work in batch {
                    guard let currentHub = self.hub, !hubEpochStale else { break }
                    do {
                        let bumpedSeq = try await blobService.uploadBlobToHub(work: work, hub: currentHub, keys: keys)
                        if bumpedSeq > 0 {
                            // 若当前窗口闭合且紧邻本次冻结 bump，顺手推进游标避免下次 WS 触发多余拉取；
                            // 同时同步内存 hubAppliedSeq，避免传输中心卡在 N-1 / N；若期间有他端并发写入则立即补拉缺口。
                            let (appliedSeq, hasGap): (Int64, Bool) = db.updateTargetCursor(targetId: "hub") { cur in
                                if cur.catchupBefore == nil && bumpedSeq == cur.syncedSeq + 1 {
                                    cur.syncedSeq = bumpedSeq
                                    cur.windowHigh = max(cur.windowHigh, bumpedSeq)
                                }
                                return (cur.syncedSeq, bumpedSeq > cur.syncedSeq)
                            }
                            hubLatestSeq = max(hubLatestSeq, bumpedSeq)
                            updateCachedHubAppliedSeq(appliedSeq)
                            if hasGap {
                                scheduleHubPump()
                            }
                        }
                    } catch HubClientError.http(403, "device_revoked") {
                        await leaveAfterRemoval(expectedSpaceId: activeSpaceId)
                        return
                    } catch HubClientError.http(409, "key_epoch_mismatch") {
                        enterHubEpochStaleState()
                        return
                    } catch {
                        // Hub 连接已断开或已换新实例时立即结束旧上传循环，避免继续拿着旧客户端空转
                        if self.hub !== currentHub { break }
                    }
                    onSyncStatusChanged?()
                }
            }
        }
        // 2. 必选主内容 Blob 下载（优先持有该条目的在线 LAN peer，失败回退 Hub；循环排空并防单轮重复重试）
        var attemptedDownloadKeys = Set<String>()
        let onlineIds = peerDirectory.onlinePeerIds
        for _ in 0..<32 {
            let activePeersById = Dictionary(uniqueKeysWithValues: db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
            let batch = db.pendingBlobDownloads(limit: 16).filter {
                attemptedDownloadKeys.insert("\($0.blob.syncKey):\($0.blob.blobId)").inserted
            }
            if batch.isEmpty { break }
            for work in batch {
                let lanSource = pickBestLANSource(syncKey: work.blob.syncKey, activePeersById: activePeersById)
                guard lanSource != nil || (work.blob.cloudAvailable && hub != nil && !hubEpochStale) else { continue }
                let wasManual = manualDownloadSyncKeys.remove(work.blob.syncKey) != nil
                do {
                    let (usedPeerId, newlyReadyItem) = try await blobService.downloadBlob(
                        blob: work.blob, keys: keys,
                        lanPeer: lanSource, hub: (work.blob.cloudAvailable && !hubEpochStale) ? hub : nil,
                        onlinePeerIds: onlineIds
                    )
                    if let usedPeerId, let itemKey = work.itemKey {
                        await sendLANCompleteAck(peerId: usedPeerId, itemKey: itemKey)
                    }
                    if !wasManual, let newlyReadyItem {
                        onCommittedRemoteItem?(newlyReadyItem)
                    }
                    onSyncStatusChanged?()
                } catch is CancellationError {
                    // 用户主动取消单条目下载，绝不静默回退到 Hub 继续拉取
                    onSyncStatusChanged?()
                    continue
                } catch {
                    if lanSource != nil, work.blob.cloudAvailable, let hub, !hubEpochStale {
                        do {
                            let (_, newlyReadyItem) = try await blobService.downloadBlob(
                                blob: work.blob, keys: keys, lanPeer: nil, hub: hub, onlinePeerIds: onlineIds
                            )
                            if !wasManual, let newlyReadyItem {
                                onCommittedRemoteItem?(newlyReadyItem)
                            }
                            onSyncStatusChanged?()
                        } catch is CancellationError {
                            onSyncStatusChanged?()
                            continue
                        } catch {
                            // 单条失败不阻塞队列中其它条目
                        }
                    }
                }
            }
        }
        // 3. 装饰性可选来源图标（source_icon）独立后台尽力补图：按 blob_id 最多重试 2 次，绝不触发自动写回或修改主条目状态
        let activePeersById = Dictionary(uniqueKeysWithValues: db.listSyncPeers(includeRevoked: false).map { ($0.deviceId, $0) })
        for work in db.pendingOptionalIconDownloads(limit: 8) {
            let tries = optionalIconAttemptCounts[work.blob.blobId] ?? 0
            guard tries < 2 else { continue }
            optionalIconAttemptCounts[work.blob.blobId] = tries + 1
            let lanSource = pickBestLANSource(syncKey: work.blob.syncKey, activePeersById: activePeersById)
            let hubSource = (work.blob.cloudAvailable && !hubEpochStale) ? hub : nil
            guard lanSource != nil || hubSource != nil else { continue }
            if (try? await blobService.downloadBlob(blob: work.blob, keys: keys, lanPeer: lanSource, hub: hubSource, onlinePeerIds: onlineIds)) != nil {
                optionalIconAttemptCounts.removeValue(forKey: work.blob.blobId)
                onSyncStatusChanged?()
            } else if lanSource != nil, let hubSource {
                if (try? await blobService.downloadBlob(blob: work.blob, keys: keys, lanPeer: nil, hub: hubSource, onlinePeerIds: onlineIds)) != nil {
                    optionalIconAttemptCounts.removeValue(forKey: work.blob.blobId)
                    onSyncStatusChanged?()
                }
            }
        }
    }

    private func pickBestLANSource(
        syncKey: String,
        activePeersById: [String: StoredSyncPeer]
    ) -> (String, NWEndpoint, String, String, LANHTTPClient)? {
        let holders = db.completePeerIdsForItem(syncKey: syncKey)
        guard !holders.isEmpty else { return nil }
        for route in peerDirectory.allRoutes where holders.contains(route.deviceId) {
            if let peer = activePeersById[route.deviceId] {
                return (peer.deviceId, route.endpoint, peer.tlsSPKISHA256, deviceId, lanClient)
            }
        }
        return nil
    }

    struct LocalIPv4Subnet: Sendable, Equatable {
        let interface: String
        let gateway: String?
        let ip: String
        let addr: UInt32
        let mask: UInt32
    }

    nonisolated static func activeIPv4Subnets() -> [LocalIPv4Subnet] {
        var addrList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrList) == 0, let first = addrList else { return [] }
        defer { freeifaddrs(addrList) }
        let routers = routersByLocalAddress()
        var result: [LocalIPv4Subnet] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = cur?.pointee {
            defer { cur = iface.ifa_next }
            guard let sa = iface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(iface.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: iface.ifa_name).lowercased()
            if ["utun", "awdl", "llw", "lo", "bridge", "gif", "stf", "anpi", "vmenet"].contains(where: name.hasPrefix) { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(decoding: hostname.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !ip.hasPrefix("169.254.") else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask: UInt32
            if let nm = iface.ifa_netmask, nm.pointee.sa_family == UInt8(AF_INET) {
                mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            } else {
                mask = 0xFFFF_FF00
            }
            let router = routers[name]?[ip].flatMap { host -> String? in
                guard let gw = ipv4AddressUInt32(host), gw != addr, mask != 0,
                      (gw & mask) == (addr & mask) else { return nil }
                return host
            }
            result.append(LocalIPv4Subnet(interface: name, gateway: router, ip: ip, addr: addr, mask: mask))
        }
        return result.sorted { ($0.interface, $0.addr) < ($1.interface, $1.addr) }
    }

    // 切网时旧服务可能尚未移除，网关必须与现用网卡及本机地址同时匹配。
    private nonisolated static func routersByLocalAddress() -> [String: [String: String]] {
        guard let store = SCDynamicStoreCreate(nil, "com.purepaste.lan" as CFString, nil, nil),
              let services = SCDynamicStoreCopyMultiple(store, nil, ["State:/Network/Service/[^/]+/IPv4"] as CFArray)
                as? [String: [String: Any]] else { return [:] }
        var routers: [String: [String: String]] = [:]
        for service in services.values {
            guard let name = service["InterfaceName"] as? String,
                  let addresses = service["Addresses"] as? [String],
                  let router = service["Router"] as? String, router != "0.0.0.0" else { continue }
            for address in addresses {
                routers[name.lowercased(), default: [:]][address] = router
            }
        }
        return routers
    }

    nonisolated static func ipv4AddressUInt32(_ host: String) -> UInt32? {
        var inAddr = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &inAddr) }) == 1 else { return nil }
        return UInt32(bigEndian: inAddr.s_addr)
    }

    nonisolated static func isIPv4InSubnets(_ host: String, subnets: [LocalIPv4Subnet]) -> Bool {
        guard let addr = ipv4AddressUInt32(host) else { return false }
        return subnets.contains { $0.mask != 0 && (addr & $0.mask) == ($0.addr & $0.mask) }
    }

    static func primaryLocalIPv4() -> String? {
        activeIPv4Subnets().first?.ip
    }
}
