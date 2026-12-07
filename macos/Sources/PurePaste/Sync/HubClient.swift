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

private final class HubBinaryActivityDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.purepaste.hub-chunk-watchdog")
    private var timer: DispatchSourceTimer?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var finished = false
    private weak var session: URLSession?
    private let activityTimeout: TimeInterval
    private let maximumBytes: Int
    private let tlsSpkiPin: String?

    init(activityTimeout: TimeInterval = 30, maximumBytes: Int = ProtocolV3.blobChunkBytes + 64, tlsSpkiPin: String? = nil) {
        self.activityTimeout = activityTimeout
        self.maximumBytes = maximumBytes
        self.tlsSpkiPin = tlsSpkiPin
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disp, cred) = evaluateHubServerTrust(challenge, expectedPin: tlsSpkiPin)
        completionHandler(disp, cred)
    }

    func run(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = .greatestFiniteMagnitude
            cfg.timeoutIntervalForResource = .greatestFiniteMagnitude
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            self.session = s
            resetWatchdog()
            s.dataTask(with: request).resume()
        }
    }

    private func resetWatchdog() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + self.activityTimeout)
            t.setEventHandler { [weak self] in self?.finish(.failure(URLError(.timedOut))) }
            self.timer = t
            t.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(HubClientError.invalidResponse)); return
        }
        lock.withLock { self.response = http }
        resetWatchdog()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let overflow = lock.withLock { () -> Bool in
            guard !finished else { return false }
            guard buffer.count + data.count <= maximumBytes else { return true }
            buffer.append(data)
            return false
        }
        if overflow { finish(.failure(ProtocolV3Error.payloadTooLarge)); dataTask.cancel(); return }
        resetWatchdog()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if bytesSent > 0 { resetWatchdog() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)); return }
        guard let http = lock.withLock({ response }) else { finish(.failure(HubClientError.invalidResponse)); return }
        let data = lock.withLock { buffer }
        finish(.success((data, http)))
    }

    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        let cont = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard !finished else { return nil }
            finished = true
            let c = continuation; continuation = nil
            return c
        }
        guard let cont else { return }
        queue.async { [weak self] in self?.timer?.cancel(); self?.timer = nil }
        session?.invalidateAndCancel()
        cont.resume(with: result)
    }
}

// MARK: - Hub v3 响应模型

public struct HubHealth: Codable, Sendable {
    public struct Quota: Codable, Sendable {
        public let maxBytes: Int64
        public let maxItems: Int
        public let retentionDays: Int
        public let blobTTLDays: Int
        enum CodingKeys: String, CodingKey {
            case maxBytes = "max_bytes"; case maxItems = "max_items"
            case retentionDays = "retention_days"; case blobTTLDays = "blob_ttl_days"
        }
    }
    public let protocolVersion: Int
    public let supportedProtocolVersions: [Int]
    public let cryptoProfile: Int
    public let envelopeVersion: Int
    public let serverVersion: String?
    public let quota: Quota
    public let serverTime: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case supportedProtocolVersions = "supported_protocol_versions"
        case cryptoProfile = "crypto_profile"; case envelopeVersion = "envelope_version"
        case serverVersion = "server_version"
        case quota; case serverTime = "server_time"
    }

    public func validate() throws {
        guard protocolVersion == 3, supportedProtocolVersions.contains(3), cryptoProfile == 1, envelopeVersion == 1 else {
            throw ProtocolV3Error.unsupportedProtocol
        }
    }
}

public struct HubDeviceSnapshot: Codable, Sendable, Identifiable, Hashable {
    public var id: String { deviceId }
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let appVersion: String
    public let tlsSpkiSha256: String?
    public let online: Bool
    public let current: Bool
    public let lastSeenAt: String?
    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"; case deviceName = "device_name"; case platform
        case appVersion = "app_version"; case tlsSpkiSha256 = "tls_spki_sha256"
        case online, current; case lastSeenAt = "last_seen_at"
    }
}

public struct HubStatusSnapshot: Codable, Sendable {
    public let usedBytes: Int64
    public let maxBytes: Int64
    public let itemCount: Int64
    public let maxItems: Int64
    public let blobCount: Int64
    public let oldestItemAt: String?
    public let retentionDays: Int
    public let blobTTLDays: Int
    public let latestSeq: Int64
    public let prunedThroughSeq: Int64
    public let spaceResetGeneration: Int64
    enum CodingKeys: String, CodingKey {
        case usedBytes = "used_bytes"; case maxBytes = "max_bytes"
        case itemCount = "item_count"; case maxItems = "max_items"
        case blobCount = "blob_count"; case oldestItemAt = "oldest_item_at"
        case retentionDays = "retention_days"; case blobTTLDays = "blob_ttl_days"
        case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
        case spaceResetGeneration = "space_reset_generation"
    }
}

public struct HubDevicesResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let devices: [HubDeviceSnapshot]
    public let hubStatus: HubStatusSnapshot
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case devices; case hubStatus = "hub_status"
    }
}

public struct HubRecordsResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let records: [WireSyncItem]
    public let nextBeforeSequence: Int64?
    public let hasMore: Bool
    public let total: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case records
        case nextBeforeSequence = "next_before_seq"; case hasMore = "has_more"; case total
    }
}

public struct HubSpaceResetResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let spaceResetGeneration: Int64
    public let deletedItems: Int64
    public let deletedBlobs: Int64
    public let latestSeq: Int64
    public let prunedThroughSeq: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case spaceResetGeneration = "space_reset_generation"
        case deletedItems = "deleted_items"; case deletedBlobs = "deleted_blobs"
        case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
    }
}

public struct HubHelloFrame: Codable, Sendable {
    public let protocolVersion: Int
    public let spaceId: String
    public let keyEpoch: Int
    public let spaceResetGeneration: Int64
    public let latestSeq: Int64
    public let prunedThroughSeq: Int64
    public let latestRemovedAtMs: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case spaceId = "space_id"; case keyEpoch = "key_epoch"
        case spaceResetGeneration = "space_reset_generation"; case latestSeq = "latest_seq"
        case prunedThroughSeq = "pruned_through_seq"; case latestRemovedAtMs = "latest_removed_at_ms"
    }
}

public struct HubChangedFrame: Codable, Sendable {
    public let protocolVersion: Int
    public let spaceResetGeneration: Int64
    public let cursorFromSeq: Int64
    public let latestSeq: Int64
    public let prunedThroughSeq: Int64
    public let latestRemovedAtMs: Int64
    public let items: [WireSyncItem]
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case spaceResetGeneration = "space_reset_generation"
        case cursorFromSeq = "cursor_from_seq"; case latestSeq = "latest_seq"
        case prunedThroughSeq = "pruned_through_seq"; case latestRemovedAtMs = "latest_removed_at_ms"
        case items
    }
}

public struct HubSpaceResetFrame: Codable, Sendable {
    public let spaceResetGeneration: Int64
    public let latestSeq: Int64
    public let prunedThroughSeq: Int64
    enum CodingKeys: String, CodingKey {
        case spaceResetGeneration = "space_reset_generation"
        case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
    }
}

public struct HubEpochCutoverFrame: Codable, Sendable {
    public let keyEpoch: Int
    public let latestSeq: Int64
    public let prunedThroughSeq: Int64
    enum CodingKeys: String, CodingKey {
        case keyEpoch = "key_epoch"; case latestSeq = "latest_seq"; case prunedThroughSeq = "pruned_through_seq"
    }
}

public enum HubWSMessage: Sendable {
    case hello(HubHelloFrame)
    case changed(HubChangedFrame)
    case spaceReset(HubSpaceResetFrame)
    case epochCutover(HubEpochCutoverFrame)
    case disconnected(String)
}

public struct HubBlobHeadResult: Sendable {
    public let exists: Bool
    public let frozen: Bool
    public let uploadedRanges: Set<Int>
    public let chunkCount: Int
}

public enum HubClientError: LocalizedError, Sendable {
    case insecureURL
    case invalidResponse
    case http(Int, String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .insecureURL: "Hub 只允许 https/wss 连接"
        case .invalidResponse: "Hub 返回了无效的 Protocol v3 响应"
        case .http(let status, let code): "Hub 请求失败（\(status)：\(code)）"
        case .disconnected: "Hub WebSocket 已断开"
        }
    }
}

public actor HubClient {
    private let baseURL: URL
    private let deviceId: String
    private let spaceId: String
    private let keyEpoch: Int
    private let token: String
    private let tlsSpkiPin: String?
    private let session: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var pingTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    public init(baseURL: URL, deviceId: String, spaceId: String, keyEpoch: Int, token: String, tlsSpkiPin: String? = nil) throws {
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
    }

    private func cancelWebSocket() {
        generation &+= 1
        pingTask?.cancel(); pingTask = nil
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
    }

    public func disconnect() {
        cancelWebSocket()
        session.invalidateAndCancel()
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
        req.setValue("\(ProtocolV3.protocolVersion)", forHTTPHeaderField: "X-PurePaste-Protocol")
        if auth {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
            req.setValue(spaceId, forHTTPHeaderField: "X-Space-Id")
            req.setValue("\(keyEpoch)", forHTTPHeaderField: "X-Key-Epoch")
        }
        return req
    }

    private func sendJSON<T: Decodable>(_ req: URLRequest) async throws -> T {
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

    public func fetchHealth() async throws -> HubHealth {
        let req = try makeRequest(path: "/v3/health", method: "GET", auth: false)
        let health: HubHealth = try await sendJSON(req)
        try health.validate()
        return health
    }

    public func sync(_ body: HubSyncRequest) async throws -> HubSyncResponse {
        var req = try makeRequest(path: "/v3/sync", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder.protocolV3.encode(body)
        return try await sendJSON(req)
    }

    public func fetchDevices() async throws -> HubDevicesResponse {
        let req = try makeRequest(path: "/v3/devices", method: "GET")
        return try await sendJSON(req)
    }

    public func updateCurrentDevice(name: String, platform: String, appVersion: String, spkiPin: String) async throws {
        var req = try makeRequest(path: "/v3/devices/current", method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "protocol_version": ProtocolV3.protocolVersion,
            "device_name": name, "platform": platform,
            "app_version": appVersion, "tls_spki_sha256": spkiPin
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let httpResp = resp as? HTTPURLResponse
            throw parseHTTPError(status: httpResp?.statusCode ?? 0, data: data, headerCode: httpResp?.value(forHTTPHeaderField: "X-PurePaste-Error"))
        }
    }

    public func deleteDevice(deviceId targetId: String) async throws {
        let req = try makeRequest(path: "/v3/devices/\(targetId.lowercased())", method: "DELETE")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) || http.statusCode == 404 else {
            let httpResp = resp as? HTTPURLResponse
            throw parseHTTPError(status: httpResp?.statusCode ?? 0, data: data, headerCode: httpResp?.value(forHTTPHeaderField: "X-PurePaste-Error"))
        }
    }

    public func fetchRecords(before: Int64? = nil, limit: Int = 30) async throws -> HubRecordsResponse {
        var query = [URLQueryItem(name: "limit", value: "\(limit)")]
        if let before, before > 0 { query.append(URLQueryItem(name: "before", value: "\(before)")) }
        let req = try makeRequest(path: "/v3/records", method: "GET", query: query)
        return try await sendJSON(req)
    }

    public func resetSpace() async throws -> HubSpaceResetResponse {
        var req = try makeRequest(path: "/v3/space/reset", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolV3.protocolVersion,
            "confirm_space_id": spaceId
        ])
        return try await sendJSON(req)
    }

    public func epochCutover(fromEpoch: Int, toEpoch: Int, rotationId: String) async throws {
        var req = try makeRequest(path: "/v3/space/cutover", method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "protocol_version": ProtocolV3.protocolVersion,
            "space_id": spaceId,
            "from_key_epoch": fromEpoch,
            "to_key_epoch": toEpoch,
            "rotation_id": rotationId.lowercased()
        ])
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let httpResp = resp as? HTTPURLResponse
            throw parseHTTPError(status: httpResp?.statusCode ?? 0, data: data, headerCode: httpResp?.value(forHTTPHeaderField: "X-PurePaste-Error"))
        }
    }

    // MARK: - Blob 端点

    public func checkBlobs(_ blobIds: [String]) async throws -> Set<String> {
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

    public func headBlob(_ blobId: String) async throws -> HubBlobHeadResult {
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

    public func putBlobChunk(blobId: String, index: Int, chunkCount: Int, ciphertext: Data, sha256Hex: String) async throws {
        var req = try makeRequest(path: "/v3/blobs/\(blobId)/chunks/\(index)", method: "PUT")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(chunkCount)", forHTTPHeaderField: "X-Chunk-Count")
        req.setValue("\(ciphertext.count)", forHTTPHeaderField: "X-Chunk-Length")
        req.setValue(sha256Hex, forHTTPHeaderField: "X-Chunk-Sha256")
        req.httpBody = ciphertext
        let delegate = HubBinaryActivityDelegate(activityTimeout: 30, maximumBytes: 64 * 1024, tlsSpkiPin: tlsSpkiPin)
        let (data, http) = try await delegate.run(req)
        guard (200...299).contains(http.statusCode) else {
            throw parseHTTPError(status: http.statusCode, data: data)
        }
    }

    public func getBlobChunk(blobId: String, index: Int) async throws -> (Data, String) {
        let req = try makeRequest(path: "/v3/blobs/\(blobId)/chunks/\(index)", method: "GET")
        let delegate = HubBinaryActivityDelegate(activityTimeout: 30, maximumBytes: ProtocolV3.blobChunkBytes + 64, tlsSpkiPin: tlsSpkiPin)
        let (data, http) = try await delegate.run(req)
        guard http.statusCode == 200 else {
            throw parseHTTPError(status: http.statusCode, data: data)
        }
        let sha = http.value(forHTTPHeaderField: "X-Chunk-Sha256") ?? ""
        return (data, sha)
    }

    @discardableResult
    public func completeBlob(blobId: String, chunkCount: Int, chunks: [(index: Int, length: Int, sha256: String)], ciphertextTotal: Int64) async throws -> Int64 {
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
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let httpResp = resp as? HTTPURLResponse
            throw parseHTTPError(status: httpResp?.statusCode ?? 0, data: data, headerCode: httpResp?.value(forHTTPHeaderField: "X-PurePaste-Error"))
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let seq = obj["latest_seq"] as? NSNumber {
            return seq.int64Value
        }
        return 0
    }

    // MARK: - WebSocket 实时通道（/v3/ws）

    public func connectWebSocket(onMessage: @escaping @Sendable (HubWSMessage) async -> Void) throws {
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
        req.setValue("\(ProtocolV3.protocolVersion)", forHTTPHeaderField: "X-PurePaste-Protocol")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        req.setValue(spaceId, forHTTPHeaderField: "X-Space-Id")
        req.setValue("\(keyEpoch)", forHTTPHeaderField: "X-Key-Epoch")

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
