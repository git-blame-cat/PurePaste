import Foundation
import Security

private func evaluateHubServerTrust(
    _ challenge: URLAuthenticationChallenge,
    expectedPin: String?
) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          let trust = challenge.protectionSpace.serverTrust else {
        return (.performDefaultHandling, nil)
    }
    guard let expectedPin, !expectedPin.isEmpty else {
        return (.performDefaultHandling, nil)
    }
    guard let expectedBytes = SyncCrypto.base64UrlDecode(expectedPin), expectedBytes.count == 32,
          let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
          let leaf = chain.first else {
        return (.cancelAuthenticationChallenge, nil)
    }
    let der = SecCertificateCopyData(leaf) as Data
    guard let actualBytes = try? SyncCrypto.certificateSPKISHA256(derBytes: [UInt8](der)),
          actualBytes.count == 32,
          SyncCrypto.secureCompare(actualBytes, expectedBytes) else {
        return (.cancelAuthenticationChallenge, nil)
    }
    return (.useCredential, URLCredential(trust: trust))
}

private final class HubSPKIPinDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let expectedPin: String?
    init(expectedPin: String?) { self.expectedPin = expectedPin }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disp, cred) = evaluateHubServerTrust(challenge, expectedPin: expectedPin)
        completionHandler(disp, cred)
    }
}

/// 单连接池复用 + 单任务 30s 活跃看门狗的 Hub 二进制分块会话（彻底消除逐块新建/销毁 URLSession 导致的冷 TLS 握手与 TCP 慢启动）。
private final class HubTransferSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        let activityTimeout: TimeInterval
        let maximumBytes: Int
        let onBytesSent: (@Sendable (Int64) -> Void)?
        let onBytesReceived: (@Sendable (Int64) -> Void)?
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var response: HTTPURLResponse?
        var buffer = Data()
        var timer: DispatchSourceTimer?
        var finished = false

        init(
            activityTimeout: TimeInterval,
            maximumBytes: Int,
            onBytesSent: (@Sendable (Int64) -> Void)?,
            onBytesReceived: (@Sendable (Int64) -> Void)?
        ) {
            self.activityTimeout = activityTimeout
            self.maximumBytes = maximumBytes
            self.onBytesSent = onBytesSent
            self.onBytesReceived = onBytesReceived
        }
    }

    private let lock = NSLock()
    private let watchdogQueue = DispatchQueue(label: "com.purepaste.hub-chunk-watchdog")
    private let tlsSpkiPin: String?
    private var entries: [Int: Entry] = [:]
    private var session: URLSession!

    init(tlsSpkiPin: String?) {
        self.tlsSpkiPin = tlsSpkiPin
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = .greatestFiniteMagnitude
        cfg.timeoutIntervalForResource = .greatestFiniteMagnitude
        self.session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    func cancelAll() {
        session.getAllTasks { tasks in
            for task in tasks { task.cancel() }
        }
    }

    func invalidate() {
        let pending = lock.withLock { () -> [Entry] in
            let list = Array(entries.values)
            entries.removeAll()
            return list
        }
        for entry in pending {
            completeEntry(entry, result: .failure(CancellationError()))
        }
        session.invalidateAndCancel()
    }

    func run(
        _ request: URLRequest,
        activityTimeout: TimeInterval = 30,
        maximumBytes: Int = ProtocolV3.blobChunkBytes + 64,
        onBytesSent: (@Sendable (Int64) -> Void)? = nil,
        onBytesReceived: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let task = session.dataTask(with: request)
        let taskId = task.taskIdentifier
        let entry = Entry(
            activityTimeout: activityTimeout,
            maximumBytes: maximumBytes,
            onBytesSent: onBytesSent,
            onBytesReceived: onBytesReceived
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock {
                    entry.continuation = cont
                    entries[taskId] = entry
                }
                resetWatchdog(taskId: taskId, task: task, entry: entry)
                task.resume()
            }
        } onCancel: {
            task.cancel()
            if let removed = lock.withLock({ entries.removeValue(forKey: taskId) }) {
                completeEntry(removed, result: .failure(CancellationError()))
            }
        }
    }

    private func resetWatchdog(taskId: Int, task: URLSessionTask, entry: Entry) {
        watchdogQueue.async { [weak self] in
            guard let self else { return }
            let active = self.lock.withLock { !entry.finished }
            guard active else { return }
            entry.timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: self.watchdogQueue)
            t.schedule(deadline: .now() + entry.activityTimeout)
            t.setEventHandler { [weak self] in
                task.cancel()
                if let removed = self?.lock.withLock({ self?.entries.removeValue(forKey: taskId) }) {
                    self?.completeEntry(removed, result: .failure(URLError(.timedOut)))
                }
            }
            entry.timer = t
            t.resume()
        }
    }

    private func completeEntry(_ entry: Entry, result: Result<(Data, HTTPURLResponse), Error>) {
        let cont = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard !entry.finished else { return nil }
            entry.finished = true
            let c = entry.continuation
            entry.continuation = nil
            return c
        }
        watchdogQueue.async {
            entry.timer?.cancel()
            entry.timer = nil
        }
        cont?.resume(with: result)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disp, cred) = evaluateHubServerTrust(challenge, expectedPin: tlsSpkiPin)
        completionHandler(disp, cred)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let taskId = dataTask.taskIdentifier
        guard let entry = lock.withLock({ entries[taskId] }) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            _ = lock.withLock { entries.removeValue(forKey: taskId) }
            completeEntry(entry, result: .failure(HubClientError.invalidResponse))
            return
        }
        lock.withLock { entry.response = http }
        resetWatchdog(taskId: taskId, task: dataTask, entry: entry)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let taskId = dataTask.taskIdentifier
        let state = lock.withLock { () -> (Entry?, Bool) in
            guard let entry = entries[taskId], !entry.finished else { return (nil, false) }
            guard entry.buffer.count + data.count <= entry.maximumBytes else {
                entries.removeValue(forKey: taskId)
                return (entry, true)
            }
            entry.buffer.append(data)
            return (entry, false)
        }
        guard let entry = state.0 else { return }
        if state.1 {
            dataTask.cancel()
            completeEntry(entry, result: .failure(ProtocolV3Error.payloadTooLarge))
            return
        }
        resetWatchdog(taskId: taskId, task: dataTask, entry: entry)
        entry.onBytesReceived?(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard bytesSent > 0 else { return }
        let taskId = task.taskIdentifier
        guard let entry = lock.withLock({ entries[taskId] }) else { return }
        resetWatchdog(taskId: taskId, task: task, entry: entry)
        entry.onBytesSent?(bytesSent)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        guard let entry = lock.withLock({ entries.removeValue(forKey: taskId) }) else { return }
        if let error {
            completeEntry(entry, result: .failure(error))
            return
        }
        let payload = lock.withLock { (entry.buffer, entry.response) }
        guard let http = payload.1 else {
            completeEntry(entry, result: .failure(HubClientError.invalidResponse))
            return
        }
        completeEntry(entry, result: .success((payload.0, http)))
    }
}

// MARK: - Hub v3 响应模型

struct HubHealth: Codable, Sendable {
    struct Quota: Codable, Sendable {
        let maxBytes: Int64
        let maxItems: Int
        let retentionDays: Int
        let blobTTLDays: Int
        enum CodingKeys: String, CodingKey {
            case maxBytes = "max_bytes"; case maxItems = "max_items"
            case retentionDays = "retention_days"; case blobTTLDays = "blob_ttl_days"
        }
    }
    let protocolVersion: Int
    let supportedProtocolVersions: [Int]
    let cryptoProfile: Int
    let envelopeVersion: Int
    let serverVersion: String?
    let capabilities: [String: Bool]?
    let quota: Quota
    let serverTime: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case supportedProtocolVersions = "supported_protocol_versions"
        case cryptoProfile = "crypto_profile"; case envelopeVersion = "envelope_version"
        case serverVersion = "server_version"
        case capabilities
        case quota; case serverTime = "server_time"
    }

    func validate() throws {
        guard protocolVersion == 3, supportedProtocolVersions.contains(3), cryptoProfile == 1, envelopeVersion == 1 else {
            throw ProtocolV3Error.unsupportedProtocol
        }
    }
}

struct HubDeviceSnapshot: Codable, Sendable, Identifiable, Hashable {
    var id: String { deviceId }
    let deviceId: String
    let deviceName: String
    let platform: String
    let appVersion: String
    let tlsSpkiSha256: String?
    let online: Bool
    let current: Bool
    let lastSeenAt: String?
    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"; case deviceName = "device_name"; case platform
        case appVersion = "app_version"; case tlsSpkiSha256 = "tls_spki_sha256"
        case online, current; case lastSeenAt = "last_seen_at"
    }
}

struct HubStatusSnapshot: Codable, Sendable {
    let usedBytes: Int64
    let maxBytes: Int64
    let itemCount: Int64
    let maxItems: Int64
    let blobCount: Int64
    let oldestItemAt: String?
    let retentionDays: Int
    let blobTTLDays: Int
    let latestSeq: Int64
    let prunedThroughSeq: Int64
    let spaceResetGeneration: Int64
    enum CodingKeys: String, CodingKey {
        case usedBytes = "used_bytes"; case maxBytes = "max_bytes"
        case itemCount = "item_count"; case maxItems = "max_items"
        case blobCount = "blob_count"; case oldestItemAt = "oldest_item_at"
        case retentionDays = "retention_days"; case blobTTLDays = "blob_ttl_days"
        case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
        case spaceResetGeneration = "space_reset_generation"
    }
}

struct HubDevicesResponse: Codable, Sendable {
    let protocolVersion: Int
    let devices: [HubDeviceSnapshot]
    let hubStatus: HubStatusSnapshot
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case devices; case hubStatus = "hub_status"
    }
}

struct HubRecordsResponse: Codable, Sendable {
    let protocolVersion: Int
    let records: [WireSyncItem]
    let nextBeforeSequence: Int64?
    let hasMore: Bool
    let total: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case records
        case nextBeforeSequence = "next_before_seq"; case hasMore = "has_more"; case total
    }
}

struct HubSpaceResetResponse: Codable, Sendable {
    let protocolVersion: Int
    let spaceResetGeneration: Int64
    let deletedItems: Int64
    let deletedBlobs: Int64
    let latestSeq: Int64
    let prunedThroughSeq: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case spaceResetGeneration = "space_reset_generation"
        case deletedItems = "deleted_items"; case deletedBlobs = "deleted_blobs"
        case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
    }
}

struct HubHelloFrame: Codable, Sendable {
    let protocolVersion: Int
    let spaceId: String
    let keyEpoch: Int
    let spaceResetGeneration: Int64
    let latestSeq: Int64
    let prunedThroughSeq: Int64
    let latestRemovedAtMs: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case spaceId = "space_id"; case keyEpoch = "key_epoch"
        case spaceResetGeneration = "space_reset_generation"; case latestSeq = "latest_seq"
        case prunedThroughSeq = "pruned_through_seq"; case latestRemovedAtMs = "latest_removed_at_ms"
    }
}

struct HubChangedFrame: Codable, Sendable {
    let protocolVersion: Int
    let spaceResetGeneration: Int64
    let cursorFromSeq: Int64
    let latestSeq: Int64
    let prunedThroughSeq: Int64
    let latestRemovedAtMs: Int64
    let items: [WireSyncItem]
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case spaceResetGeneration = "space_reset_generation"
        case cursorFromSeq = "cursor_from_seq"; case latestSeq = "latest_seq"
        case prunedThroughSeq = "pruned_through_seq"; case latestRemovedAtMs = "latest_removed_at_ms"
        case items
    }
}

struct HubSpaceResetFrame: Codable, Sendable {
    let spaceResetGeneration: Int64
    let latestSeq: Int64
    let prunedThroughSeq: Int64
    enum CodingKeys: String, CodingKey {
        case spaceResetGeneration = "space_reset_generation"
        case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
    }
}

struct HubEpochCutoverFrame: Codable, Sendable {
    let keyEpoch: Int
    let latestSeq: Int64
    let prunedThroughSeq: Int64
    enum CodingKeys: String, CodingKey {
        case keyEpoch = "key_epoch"; case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
    }
}

enum HubWSMessage: Sendable {
    case hello(HubHelloFrame)
    case changed(HubChangedFrame)
    case spaceReset(HubSpaceResetFrame)
    case epochCutover(HubEpochCutoverFrame)
    case disconnected(String)
}

struct HubBlobHeadResult: Sendable {
    let exists: Bool
    let frozen: Bool
    let uploadedRanges: Set<Int>
    let chunkCount: Int
}

enum HubClientError: LocalizedError, Sendable {
    case insecureURL
    case invalidResponse
    case http(Int, String)
    case disconnected

    var errorDescription: String? {
        switch self {
        case .insecureURL: "Hub 只允许 https/wss 连接"
        case .invalidResponse: "Hub 返回了无效的 Protocol v3 响应"
        case .http(let status, let code): "Hub 请求失败（\(status)：\(code)）"
        case .disconnected: "Hub WebSocket 已断开"
        }
    }
}

actor HubClient {
    private let baseURL: URL
    private let deviceId: String
    private let spaceId: String
    private let keyEpoch: Int
    private let token: String
    private let tlsSpkiPin: String?
    private let session: URLSession
    private let transferSession: HubTransferSession
    private var webSocket: URLSessionWebSocketTask?
    private var pingTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var disconnected: Bool = false
    private(set) var supportsMemberEntity: Bool = false

    init(baseURL: URL, deviceId: String, spaceId: String, keyEpoch: Int, token: String, tlsSpkiPin: String? = nil) throws {
        guard baseURL.scheme?.lowercased() == "https" else { throw HubClientError.insecureURL }
        let pin = tlsSpkiPin?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !pin.isEmpty {
            guard let raw = SyncCrypto.base64UrlDecode(pin), raw.count == 32 else {
                throw ProtocolV3Error.invalidRecord("hub_tls_spki_pin")
            }
        }
        self.baseURL = baseURL
        self.deviceId = deviceId.lowercased()
        self.spaceId = spaceId.lowercased()
        self.keyEpoch = keyEpoch
        self.token = token
        self.tlsSpkiPin = pin.isEmpty ? nil : pin
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg, delegate: HubSPKIPinDelegate(expectedPin: self.tlsSpkiPin), delegateQueue: nil)
        self.transferSession = HubTransferSession(tlsSpkiPin: self.tlsSpkiPin)
    }

    private func cancelWebSocket() {
        generation &+= 1
        pingTask?.cancel(); pingTask = nil
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
    }

    func disconnect() {
        disconnected = true
        cancelWebSocket()
        // 仅取消在途任务，将 invalidateAndCancel() 延迟到 deinit，避免并发调用方对已失效 URLSession 创建任务触发 OC NSGenericException
        session.getAllTasks { tasks in
            for task in tasks { task.cancel() }
        }
        transferSession.cancelAll()
    }

    deinit {
        session.invalidateAndCancel()
        transferSession.invalidate()
    }

    private func applyProtocolHeaders(to req: inout URLRequest, auth: Bool) {
        req.setValue("\(ProtocolV3.protocolVersion)", forHTTPHeaderField: "X-PurePaste-Protocol")
        req.setValue(ProtocolV3.memberEntityCapability, forHTTPHeaderField: ProtocolV3.capabilitiesHeader)
        if auth {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
            req.setValue(spaceId, forHTTPHeaderField: "X-Space-Id")
            req.setValue("\(keyEpoch)", forHTTPHeaderField: "X-Key-Epoch")
        }
    }

    private func makeRequest(path: String, method: String, query: [URLQueryItem] = [], auth: Bool = true) throws -> URLRequest {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HubClientError.invalidResponse
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + path
        if !query.isEmpty { comps.queryItems = query }
        guard let url = comps.url else { throw HubClientError.invalidResponse }
        var req = URLRequest(url: url)
        req.httpMethod = method
        applyProtocolHeaders(to: &req, auth: auth)
        return req
    }

    private func sendRaw(_ req: URLRequest, acceptNotFound: Bool = false) async throws -> Data {
        guard !disconnected else { throw HubClientError.disconnected }
        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard http != nil, (200...299).contains(status) || (acceptNotFound && status == 404) else {
            throw parseHTTPError(status: status, data: data, headerCode: http?.value(forHTTPHeaderField: "X-PurePaste-Error"))
        }
        return data
    }

    private func sendJSON<T: Decodable>(_ req: URLRequest) async throws -> T {
        guard !disconnected else { throw HubClientError.disconnected }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw HubClientError.invalidResponse }
        guard http.value(forHTTPHeaderField: "X-PurePaste-Protocol") == "\(ProtocolV3.protocolVersion)" else {
            throw ProtocolV3Error.unsupportedProtocol
        }
        guard (200...299).contains(http.statusCode) else {
            throw parseHTTPError(status: http.statusCode, data: data, headerCode: http.value(forHTTPHeaderField: "X-PurePaste-Error"))
        }
        return try JSONDecoder.protocolV3.decode(T.self, from: data)
    }

    private func parseHTTPError(status: Int, data: Data, headerCode: String? = nil) -> Error {
        if status == 426 { return ProtocolV3Error.unsupportedProtocol }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any],
           let code = err["code"] as? String {
            return HubClientError.http(status, code)
        }
        if let headerCode, !headerCode.isEmpty {
            return HubClientError.http(status, headerCode)
        }
        return HubClientError.http(status, "http_\(status)")
    }

    func fetchHealth() async throws -> HubHealth {
        let req = try makeRequest(path: "/v3/health", method: "GET", auth: false)
        let health: HubHealth = try await sendJSON(req)
        try health.validate()
        supportsMemberEntity = health.capabilities?[ProtocolV3.memberEntityCapability] == true
        return health
    }

    func sync(_ body: HubSyncRequest) async throws -> HubSyncResponse {
        var req = try makeRequest(path: "/v3/sync", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder.protocolV3.encode(body)
        return try await sendJSON(req)
    }

    func fetchDevices() async throws -> HubDevicesResponse {
        let req = try makeRequest(path: "/v3/devices", method: "GET")
        return try await sendJSON(req)
    }

    func updateCurrentDevice(name: String, platform: String, appVersion: String, spkiPin: String) async throws {
        var req = try makeRequest(path: "/v3/devices/current", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "protocol_version": ProtocolV3.protocolVersion,
            "device_name": name, "platform": platform,
            "app_version": appVersion, "tls_spki_sha256": spkiPin
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        _ = try await sendRaw(req)
    }

    func deleteDevice(deviceId targetId: String) async throws {
        let req = try makeRequest(path: "/v3/devices/\(targetId.lowercased())", method: "DELETE")
        _ = try await sendRaw(req, acceptNotFound: true)
    }

    func fetchRecords(before: Int64? = nil, limit: Int = 30) async throws -> HubRecordsResponse {
        var query = [URLQueryItem(name: "limit", value: "\(limit)")]
        if let before, before > 0 { query.append(URLQueryItem(name: "before", value: "\(before)")) }
        let req = try makeRequest(path: "/v3/records", method: "GET", query: query)
        return try await sendJSON(req)
    }

    func resetSpace() async throws -> HubSpaceResetResponse {
        var req = try makeRequest(path: "/v3/space/reset", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolV3.protocolVersion,
            "confirm_space_id": spaceId
        ])
        return try await sendJSON(req)
    }

    func epochCutover(fromEpoch: Int, toEpoch: Int, rotationId: String) async throws {
        var req = try makeRequest(path: "/v3/space/cutover", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolV3.protocolVersion,
            "space_id": spaceId,
            "from_key_epoch": fromEpoch,
            "to_key_epoch": toEpoch,
            "rotation_id": rotationId.lowercased()
        ])
        _ = try await sendRaw(req)
    }

    // MARK: - Blob 端点

    func checkBlobs(_ blobIds: [String]) async throws -> Set<String> {
        guard !blobIds.isEmpty else { return [] }
        struct Resp: Codable {
            let availableBlobIds: [String]
            enum CodingKeys: String, CodingKey { case availableBlobIds = "available_blob_ids" }
        }
        var req = try makeRequest(path: "/v3/blobs/check", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolV3.protocolVersion,
            "blob_ids": blobIds
        ])
        let res: Resp = try await sendJSON(req)
        return Set(res.availableBlobIds)
    }

    func headBlob(_ blobId: String) async throws -> HubBlobHeadResult {
        guard !disconnected else { throw HubClientError.disconnected }
        let req = try makeRequest(path: "/v3/blobs/\(blobId)", method: "HEAD")
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw HubClientError.invalidResponse }
        if http.statusCode == 404 {
            return HubBlobHeadResult(exists: false, frozen: false, uploadedRanges: [], chunkCount: 0)
        }
        let count = Int(http.value(forHTTPHeaderField: "X-Chunk-Count") ?? "0") ?? 0
        if http.statusCode == 200 {
            return HubBlobHeadResult(exists: true, frozen: true, uploadedRanges: [], chunkCount: count)
        }
        if http.statusCode == 206 {
            let ranges = ProtocolV3.parseRanges(http.value(forHTTPHeaderField: "X-Uploaded-Ranges") ?? "")
            return HubBlobHeadResult(exists: true, frozen: false, uploadedRanges: ranges, chunkCount: count)
        }
        throw HubClientError.http(http.statusCode, "head_blob_failed")
    }

    func putBlobChunk(
        blobId: String,
        index: Int,
        chunkCount: Int,
        ciphertext: Data,
        sha256Hex: String,
        onBytesSent: (@Sendable (Int64) -> Void)? = nil
    ) async throws {
        guard !disconnected else { throw HubClientError.disconnected }
        var req = try makeRequest(path: "/v3/blobs/\(blobId)/chunks/\(index)", method: "PUT")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(chunkCount)", forHTTPHeaderField: "X-Chunk-Count")
        req.setValue("\(ciphertext.count)", forHTTPHeaderField: "X-Chunk-Length")
        req.setValue(sha256Hex, forHTTPHeaderField: "X-Chunk-Sha256")
        req.httpBody = ciphertext
        let (data, http) = try await transferSession.run(req, activityTimeout: 30, maximumBytes: 64 * 1024, onBytesSent: onBytesSent)
        guard (200...299).contains(http.statusCode) else {
            throw parseHTTPError(status: http.statusCode, data: data)
        }
    }

    func getBlobChunk(
        blobId: String,
        index: Int,
        onBytesReceived: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> (Data, String) {
        guard !disconnected else { throw HubClientError.disconnected }
        let req = try makeRequest(path: "/v3/blobs/\(blobId)/chunks/\(index)", method: "GET")
        let (data, http) = try await transferSession.run(
            req,
            activityTimeout: 30,
            maximumBytes: ProtocolV3.blobChunkBytes + 64,
            onBytesReceived: onBytesReceived
        )
        guard http.statusCode == 200 else {
            throw parseHTTPError(status: http.statusCode, data: data)
        }
        let sha = http.value(forHTTPHeaderField: "X-Chunk-Sha256") ?? ""
        return (data, sha)
    }

    @discardableResult
    func completeBlob(blobId: String, chunkCount: Int, chunks: [(index: Int, length: Int, sha256: String)], ciphertextTotal: Int64) async throws -> Int64 {
        var req = try makeRequest(path: "/v3/blobs/\(blobId)/complete", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "protocol_version": ProtocolV3.protocolVersion,
            "space_id": spaceId,
            "key_epoch": keyEpoch,
            "chunk_count": chunkCount,
            "ciphertext_total_bytes": ciphertextTotal,
            "chunks": chunks.map { ["index": $0.index, "length": $0.length, "sha256": $0.sha256] }
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let data = try await sendRaw(req)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let seq = obj["latest_seq"] as? NSNumber {
            return seq.int64Value
        }
        return 0
    }

    // MARK: - WebSocket 实时通道（/v3/ws）

    func connectWebSocket(onMessage: @escaping @Sendable (HubWSMessage) async -> Void) throws {
        guard !disconnected else { throw HubClientError.disconnected }
        cancelWebSocket()
        generation &+= 1
        let gen = generation

        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HubClientError.invalidResponse
        }
        comps.scheme = "wss"
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/v3/ws"
        guard let wsURL = comps.url else { throw HubClientError.invalidResponse }

        var req = URLRequest(url: wsURL)
        applyProtocolHeaders(to: &req, auth: true)

        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 4 * 1024 * 1024
        webSocket = task
        task.resume()

        Task {
            await self.receiveLoop(task: task, gen: gen, onMessage: onMessage)
        }
        pingTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { break }
                let pingJSON = #"{"type":"ping","protocol_version":3}"#
                do { try await task.send(.string(pingJSON)) } catch { break }
            }
        }
    }

    private func receiveLoop(
        task: URLSessionWebSocketTask,
        gen: UInt64,
        onMessage: @escaping @Sendable (HubWSMessage) async -> Void
    ) async {
        while !Task.isCancelled && generation == gen {
            do {
                let message = try await task.receive()
                let text: String
                switch message {
                case .string(let s): text = s
                case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                @unknown default: continue
                }
                guard let data = text.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = obj["type"] as? String else { continue }
                switch type {
                case "hello":
                    if let frame = try? JSONDecoder.protocolV3.decode(HubHelloFrame.self, from: data) {
                        await onMessage(.hello(frame))
                    }
                case "hub_changed":
                    if let frame = try? JSONDecoder.protocolV3.decode(HubChangedFrame.self, from: data) {
                        await onMessage(.changed(frame))
                    }
                case "space_reset":
                    if let frame = try? JSONDecoder.protocolV3.decode(HubSpaceResetFrame.self, from: data) {
                        await onMessage(.spaceReset(frame))
                    }
                case "epoch_cutover":
                    if let frame = try? JSONDecoder.protocolV3.decode(HubEpochCutoverFrame.self, from: data) {
                        await onMessage(.epochCutover(frame))
                    }
                default:
                    break
                }
            } catch {
                if generation == gen {
                    await onMessage(.disconnected(error.localizedDescription))
                }
                break
            }
        }
    }
}
