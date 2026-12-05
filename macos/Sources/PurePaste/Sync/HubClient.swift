import Foundation

private final class HubBinaryDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.purepaste.hub-binary-watchdog")
    private var timer: DispatchSourceTimer?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var finished = false
    private weak var session: URLSession?
    private let activityTimeout: TimeInterval
    private let maximumBytes: Int

    init(activityTimeout: TimeInterval = 30, maximumBytes: Int = ProtocolV2.blobChunkBytes + 64) {
        self.activityTimeout = activityTimeout; self.maximumBytes = maximumBytes
    }

    func run(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let configuration = URLSessionConfiguration.ephemeral
            // Blob 没有整请求墙钟；真正的死链路由下方 watchdog 按实际响应字节进展判定。
            configuration.timeoutIntervalForRequest = .greatestFiniteMagnitude
            configuration.timeoutIntervalForResource = .greatestFiniteMagnitude
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            resetWatchdog()
            session.dataTask(with: request).resume()
        }
    }

    private func resetWatchdog() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + self.activityTimeout)
            timer.setEventHandler { [weak self] in self?.finish(.failure(URLError(.timedOut))) }
            self.timer = timer; timer.resume()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(.failure(HubClientError.invalidResponse)); return
        }
        lock.lock(); self.response = response; lock.unlock()
        resetWatchdog(); completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let overflow = lock.withLock { () -> Bool in
            guard !finished else { return false }
            guard data.count <= maximumBytes, buffer.count <= maximumBytes - data.count else { return true }
            buffer.append(data); return false
        }
        if overflow { finish(.failure(ProtocolV2Error.eventTooLarge)); dataTask.cancel(); return }
        resetWatchdog()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        if bytesSent > 0 { resetWatchdog() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)); return }
        let result = lock.withLock { response.map { (buffer, $0) } }
        guard let result else { finish(.failure(HubClientError.invalidResponse)); return }
        finish(.success(result))
    }

    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard !finished else { return nil }
            finished = true; let value = self.continuation; self.continuation = nil; return value
        }
        guard let continuation else { return }
        queue.async { [weak self] in self?.timer?.cancel(); self?.timer = nil }
        session?.invalidateAndCancel(); continuation.resume(with: result)
    }
}

public struct HubHello: Codable, Sendable {
    public let type: String
    public let protocolVersion: Int
    public let cryptoProfile: Int
    public let latestSeq: Int64
    public let minAvailableSeq: Int64
    public let serverTime: String
    enum CodingKeys: String, CodingKey {
        case type; case protocolVersion = "protocol_version"; case cryptoProfile = "crypto_profile"
        case latestSeq = "latest_seq"; case minAvailableSeq = "min_available_seq"; case serverTime = "server_time"
    }
}

public struct HubHealth: Codable, Sendable {
    public struct Quota: Codable, Sendable {
        public let maxBytes: Int64
        public let retentionDays: Int
        public let blobTTLDays: Int
        enum CodingKeys: String, CodingKey {
            case maxBytes = "max_bytes"; case retentionDays = "retention_days"; case blobTTLDays = "blob_ttl_days"
        }
    }
    public struct SpaceStats: Codable, Sendable {
        public let usedBytes: Int64
        public let eventCount: Int64
        public let blobCount: Int64
        public let oldestEventAt: String?
        public let stagingBlobCount: Int64
        public let frozenBlobCount: Int64
        enum CodingKeys: String, CodingKey {
            case usedBytes = "used_bytes"; case eventCount = "event_count"; case blobCount = "blob_count"
            case oldestEventAt = "oldest_event_at"; case stagingBlobCount = "staging_blob_count"
            case frozenBlobCount = "frozen_blob_count"
        }
    }
    public struct Limits: Codable, Sendable {
        public let eventPlaintextBytes: Int
        public let eventRecordJSONBytes: Int
        public let eventBatchJSONBytes: Int
        public let eventBatchCount: Int
        public let wsReadLimitMinBytes: Int
        public let blobChunkBytes: Int
        enum CodingKeys: String, CodingKey {
            case eventPlaintextBytes = "event_plaintext_bytes"
            case eventRecordJSONBytes = "event_record_json_bytes"
            case eventBatchJSONBytes = "event_batch_json_bytes"
            case eventBatchCount = "event_batch_count"
            case wsReadLimitMinBytes = "ws_read_limit_min_bytes"
            case blobChunkBytes = "blob_chunk_bytes"
        }
    }
    public struct Capabilities: Codable, Sendable {
        public let hubApplyAck: Bool
        public let frozenBlobComplete: Bool
        public let pairingCommitReveal: Bool
        enum CodingKeys: String, CodingKey {
            case hubApplyAck = "hub_apply_ack"; case frozenBlobComplete = "frozen_blob_complete"
            case pairingCommitReveal = "pairing_commit_reveal"
        }
    }
    public let protocolVersion: Int
    public let supportedProtocolVersions: [Int]
    public let cryptoProfile: Int
    public let envelopeVersion: Int
    public let tlsMin: String
    public let transports: [String]
    public let limits: Limits
    public let capabilities: Capabilities
    public let quota: Quota
    public let spaceStats: SpaceStats?
    public let serverTime: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case supportedProtocolVersions = "supported_protocol_versions"
        case cryptoProfile = "crypto_profile"; case envelopeVersion = "envelope_version"
        case tlsMin = "tls_min"; case transports, limits, capabilities, quota
        case spaceStats = "space_stats"; case serverTime = "server_time"
    }

    public func validate() throws {
        guard protocolVersion == 2, supportedProtocolVersions.contains(2), cryptoProfile == 1,
              envelopeVersion == 1, tlsMin == "1.2", transports.contains("https"), transports.contains("wss"),
              limits.eventPlaintextBytes == ProtocolV2.eventPlaintextLimit,
              limits.eventRecordJSONBytes == ProtocolV2.eventRecordLimit,
              limits.eventBatchJSONBytes == ProtocolV2.eventBatchLimit,
              limits.eventBatchCount == ProtocolV2.eventBatchCount,
              limits.wsReadLimitMinBytes >= 2 * 1_024 * 1_024,
              limits.blobChunkBytes == ProtocolV2.blobChunkBytes, capabilities.hubApplyAck,
              capabilities.frozenBlobComplete, capabilities.pairingCommitReveal,
              quota.maxBytes >= 0, quota.retentionDays >= 0, quota.blobTTLDays >= 0,
              Database.parseTimestamp(serverTime) != nil,
              spaceStats.map({ $0.usedBytes >= 0 && $0.eventCount >= 0 && $0.blobCount >= 0
                  && $0.stagingBlobCount >= 0 && $0.frozenBlobCount >= 0 }) ?? false else {
            throw ProtocolV2Error.unsupportedProtocol
        }
    }
}

public struct HubDeviceSnapshot: Codable, Sendable, Identifiable, Hashable {
    public var id: String { deviceId }
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let appVersion: String
    public let online: Bool
    public let current: Bool
    public let lastSeenAt: String?
    enum CodingKeys: String, CodingKey {
        case deviceId = "device_id"; case deviceName = "device_name"; case platform
        case appVersion = "app_version"; case online, current; case lastSeenAt = "last_seen_at"
    }
}

public struct HubStatusSnapshot: Codable, Sendable {
    public let usedBytes: Int64
    public let maxBytes: Int64
    public let eventCount: Int64
    public let blobCount: Int64
    public let oldestEventAt: String?
    public let retentionDays: Int
    enum CodingKeys: String, CodingKey {
        case usedBytes = "used_bytes"; case maxBytes = "max_bytes"; case eventCount = "event_count"
        case blobCount = "blob_count"; case oldestEventAt = "oldest_event_at"; case retentionDays = "retention_days"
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

public struct HubRecordSnapshot: Codable, Sendable, Identifiable, Hashable {
    public var id: Int64 { sequence }
    public let sequence: Int64
    public let syncKey: String
    public let opType: String
    public let deviceId: String
    public let keyEpoch: Int
    public let envelope: String
    public let createdAt: String
    enum CodingKeys: String, CodingKey {
        case sequence = "seq"; case syncKey = "sync_key"; case opType = "op_type"
        case deviceId = "device_id"; case keyEpoch = "key_epoch"; case envelope; case createdAt = "created_at"
    }
}

public struct HubRecordsResponse: Codable, Sendable {
    public let protocolVersion: Int
    public let records: [HubRecordSnapshot]
    public let nextBeforeSequence: Int64?
    public let hasMore: Bool
    public let total: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case records
        case nextBeforeSequence = "next_before_seq"; case hasMore = "has_more"; case total
    }
}

public enum HubClientError: LocalizedError {
    case insecureURL
    case invalidResponse
    case http(Int, String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .insecureURL: "Hub 只允许 https/wss"
        case .invalidResponse: "Hub 返回了无效的 v2 响应"
        case .http(let status, let code): "Hub 请求失败（\(status)：\(code)）"
        case .disconnected: "Hub WebSocket 已断开"
        }
    }
}

public actor HubClient {
    public typealias MessageHandler = @Sendable (HubMessage) async -> Void

    private let baseURL: URL
    private let deviceId: String
    private let spaceId: String
    private let keyEpoch: Int
    private let token: String
    private let session: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var generation: UInt64 = 0
    private var pingTask: Task<Void, Never>?

    public init(baseURL: URL, deviceId: String, spaceId: String, keyEpoch: Int, token: String) throws {
        guard baseURL.scheme?.lowercased() == "https" else { throw HubClientError.insecureURL }
        self.baseURL = baseURL
        self.deviceId = deviceId
        self.spaceId = spaceId
        self.keyEpoch = keyEpoch
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.waitsForConnectivity = true
        self.session = URLSession(configuration: configuration)
    }

    public func health() async throws -> HubHealth {
        let data = try await perform(
            path: "/v2/health", method: "GET", body: nil, authenticated: false,
            acceptsNoContent: false, extraHeaders: ["X-Space-Id": spaceId]
        ).0
        let health = try JSONDecoder.protocolV2.decode(HubHealth.self, from: data)
        try health.validate()
        return health
    }

    public func connect(handler: @escaping MessageHandler) async throws {
        disconnect()
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.scheme = "wss"
        components?.path = normalizedBasePath + "/v2/ws"
        guard let url = components?.url else { throw HubClientError.invalidResponse }
        var request = URLRequest(url: url)
        addAuthentication(to: &request)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = max(2 * 1_024 * 1_024, ProtocolV2.eventBatchLimit)
        generation &+= 1
        let current = generation
        webSocket = task
        task.resume()
        Task { [weak self] in await self?.receiveLoop(task: task, generation: current, handler: handler) }
        pingTask = Task { [weak self] in await self?.pingLoop(task: task, generation: current, handler: handler) }
    }

    public func disconnect() {
        generation &+= 1
        webSocket?.cancel(with: .normalClosure, reason: nil)
        webSocket = nil
        pingTask?.cancel(); pingTask = nil
    }

    public func submit(_ records: [EventRecord]) async throws -> EventSubmitResponse {
        guard !records.isEmpty, records.count <= ProtocolV2.eventBatchCount else { throw HubClientError.invalidResponse }
        let body = try JSONEncoder.protocolV2.encode(EventBatch(events: records))
        guard body.count <= ProtocolV2.eventBatchLimit else { throw ProtocolV2Error.eventTooLarge }
        let data = try await request(path: "/v2/events", method: "POST", body: body)
        return try JSONDecoder.protocolV2.decode(EventSubmitResponse.self, from: data)
    }

    public func fetchEvents(after: Int64, limit: Int = 100) async throws -> HubEventPage {
        let safeLimit = max(1, min(limit, 100))
        let data = try await request(path: "/v2/events?after=\(max(0, after))&limit=\(safeLimit)", method: "GET")
        return try JSONDecoder.protocolV2.decode(HubEventPage.self, from: data)
    }

    public func submitApplyAcks(_ acks: [EventAck]) async throws -> [EventAck] {
        struct Body: Encodable { let protocolVersion = 2; let acks: [EventAck]; enum CodingKeys: String, CodingKey { case protocolVersion = "protocol_version"; case acks } }
        struct Response: Decodable {
            let protocolVersion: Int
            let accepted: [EventAck]
            enum CodingKeys: String, CodingKey { case protocolVersion = "protocol_version"; case accepted }
        }
        guard acks.allSatisfy({ $0.route == "hub_apply" && $0.status == "committed" }) else {
            throw HubClientError.invalidResponse
        }
        let data = try await request(
            path: "/v2/events/apply-acks", method: "POST",
            body: JSONEncoder.protocolV2.encode(Body(acks: acks))
        )
        let response = try JSONDecoder.protocolV2.decode(Response.self, from: data)
        guard response.protocolVersion == 2 else { throw ProtocolV2Error.unsupportedProtocol }
        return response.accepted
    }

    public func registerCurrentDevice(name: String, appVersion: String) async throws {
        struct Body: Encodable {
            let protocolVersion = 2; let deviceName: String; let platform = "macos"; let appVersion: String
            enum CodingKeys: String, CodingKey {
                case protocolVersion = "protocol_version"; case deviceName = "device_name"; case platform
                case appVersion = "app_version"
            }
        }
        _ = try await request(
            path: "/v2/devices/current", method: "PUT",
            body: JSONEncoder.protocolV2.encode(Body(deviceName: name, appVersion: appVersion))
        )
    }

    public func devices() async throws -> Data { try await request(path: "/v2/devices", method: "GET") }

    public func deviceSnapshot() async throws -> HubDevicesResponse {
        let value = try JSONDecoder.protocolV2.decode(HubDevicesResponse.self, from: try await devices())
        let ids = value.devices.map(\.deviceId)
        guard value.protocolVersion == 2,
              value.hubStatus.usedBytes >= 0, value.hubStatus.maxBytes >= 0,
              value.hubStatus.eventCount >= 0, value.hubStatus.blobCount >= 0,
              value.hubStatus.retentionDays >= 0,
              value.hubStatus.oldestEventAt.map({ Database.parseTimestamp($0) != nil }) ?? true,
              Set(ids).count == ids.count,
              value.devices.allSatisfy({ device in
                  device.deviceId == device.deviceId.lowercased()
                      && UUID(uuidString: device.deviceId) != nil
                      && !device.deviceName.isEmpty && !device.platform.isEmpty
                      && (device.lastSeenAt.map({ Database.parseTimestamp($0) != nil }) ?? true)
              }) else { throw ProtocolV2Error.unsupportedProtocol }
        return value
    }

    public func revokeDevice(_ id: String) async throws {
        _ = try await request(path: "/v2/devices/\(id)", method: "DELETE", acceptsNoContent: true)
    }

    public func records(before: Int64?, limit: Int = 30) async throws -> Data {
        let query = before.map { "?before=\($0)&limit=\(max(1, min(limit, 100)))" } ?? "?limit=\(max(1, min(limit, 100)))"
        return try await request(path: "/v2/events/records\(query)", method: "GET")
    }

    public func recordSnapshot(before: Int64?, limit: Int = 30) async throws -> HubRecordsResponse {
        let value = try JSONDecoder.protocolV2.decode(HubRecordsResponse.self, from: try await records(before: before, limit: limit))
        guard value.protocolVersion == 2 else { throw ProtocolV2Error.unsupportedProtocol }
        return value
    }

    public func deleteRecord(sequence: Int64) async throws {
        _ = try await request(path: "/v2/events/\(sequence)", method: "DELETE", acceptsNoContent: true)
    }

    public func clearRecords(through sequence: Int64, deleteBlobs: Bool) async throws -> Data {
        struct Body: Encodable {
            let protocolVersion = 2; let throughSeq: Int64; let confirmSpaceId: String; let deleteBlobs: Bool
            enum CodingKeys: String, CodingKey {
                case protocolVersion = "protocol_version"; case throughSeq = "through_seq"
                case confirmSpaceId = "confirm_space_id"; case deleteBlobs = "delete_blobs"
            }
        }
        return try await request(
            path: "/v2/events/clear", method: "POST",
            body: JSONEncoder.protocolV2.encode(Body(throughSeq: sequence, confirmSpaceId: spaceId, deleteBlobs: deleteBlobs))
        )
    }

    public func putAppIcon(hash: String, envelope: Data) async throws {
        guard (34...131_072).contains(envelope.count),
              SyncCrypto.appIconEnvelopeKeyEpoch(envelope) == keyEpoch else {
            throw HubClientError.invalidResponse
        }
        _ = try await appIconRequest(hash: hash, method: "PUT", body: envelope)
    }

    public func getAppIcon(hash: String) async throws -> Data {
        let (data, response) = try await appIconRequest(hash: hash, method: "GET", body: nil)
        guard response.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("application/octet-stream") == true,
              response.value(forHTTPHeaderField: "X-Key-Epoch") == String(keyEpoch),
              (34...131_072).contains(data.count),
              SyncCrypto.appIconEnvelopeKeyEpoch(data) == keyEpoch else { throw HubClientError.invalidResponse }
        return data
    }

    private func appIconRequest(hash: String, method: String, body: Data?) async throws -> (Data, HTTPURLResponse) {
        guard hash.count == 64, hash == hash.lowercased(), hash.utf8.allSatisfy({
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }), let url = URL(string: normalizedBasePath + "/v2/assets/app-icon/\(hash)", relativeTo: baseURL)?.absoluteURL,
           url.scheme == "https" else { throw HubClientError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        addAuthentication(to: &request)
        request.setValue(String(keyEpoch), forHTTPHeaderField: "X-Key-Epoch")
        if body != nil { request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await HubBinaryDownloadDelegate(maximumBytes: 131_072).run(request)
        guard response.value(forHTTPHeaderField: "X-PurePaste-Protocol") == "2" else {
            throw ProtocolV2Error.unsupportedProtocol
        }
        guard (200..<300).contains(response.statusCode) else {
            throw HubClientError.http(response.statusCode, "app_icon_failed")
        }
        return (data, response)
    }

    public func rawRequest(path: String, method: String, body: Data? = nil, extraHeaders: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        if body != nil, extraHeaders["Content-Type"] == "application/octet-stream" {
            guard let url = URL(string: normalizedBasePath + path, relativeTo: baseURL)?.absoluteURL,
                  url.scheme == "https" else { throw HubClientError.insecureURL }
            var request = URLRequest(url: url); request.httpMethod = method; request.httpBody = body
            addAuthentication(to: &request)
            for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
            let (data, response) = try await HubBinaryDownloadDelegate(maximumBytes: ProtocolV2.eventRecordLimit).run(request)
            guard response.value(forHTTPHeaderField: "X-PurePaste-Protocol") == "2" else {
                throw ProtocolV2Error.unsupportedProtocol
            }
            guard (200..<300).contains(response.statusCode) else {
                throw HubClientError.http(response.statusCode, "blob_chunk_failed")
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (object["protocol_version"] as? NSNumber)?.intValue == 2 else {
                throw ProtocolV2Error.unsupportedProtocol
            }
            return (data, response)
        }
        return try await perform(
            path: path, method: method, body: body, authenticated: true,
            acceptsNoContent: true, extraHeaders: extraHeaders
        )
    }

    public func rawBinaryRequest(path: String, method: String = "GET") async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: normalizedBasePath + path, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "https" else { throw HubClientError.insecureURL }
        var request = URLRequest(url: url); request.httpMethod = method; addAuthentication(to: &request)
        let (data, http) = try await HubBinaryDownloadDelegate().run(request)
        guard http.value(forHTTPHeaderField: "X-PurePaste-Protocol") == "2" else {
            throw HubClientError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else { throw HubClientError.http(http.statusCode, "blob_chunk_failed") }
        guard let length = http.value(forHTTPHeaderField: "X-Chunk-Length").flatMap(Int.init), length == data.count,
              let digest = http.value(forHTTPHeaderField: "X-Chunk-Sha256"), SyncCrypto.sha256Hex(data) == digest else {
            throw HubClientError.invalidResponse
        }
        return (data, http)
    }

    private func receiveLoop(task: URLSessionWebSocketTask, generation expected: UInt64, handler: @escaping MessageHandler) async {
        while generation == expected, webSocket === task {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .data(let value): data = value
                case .string(let value): data = Data(value.utf8)
                @unknown default: throw HubClientError.invalidResponse
                }
                guard data.count <= 2 * 1_024 * 1_024 else { throw ProtocolV2Error.eventTooLarge }
                let decoded = try HubMessage.decode(data)
                await handler(decoded)
            } catch {
                if generation == expected { await handler(.disconnected(String(describing: error))) }
                return
            }
        }
    }

    private func pingLoop(task: URLSessionWebSocketTask, generation expected: UInt64, handler: @escaping MessageHandler) async {
        while generation == expected, webSocket === task, !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(15))
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    task.sendPing { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                await handler(.pong)
            } catch {
                if generation == expected { await handler(.disconnected(String(describing: error))) }
                return
            }
        }
    }

    private var normalizedBasePath: String {
        let path = baseURL.path == "/" ? "" : baseURL.path
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func request(
        path: String, method: String, body: Data? = nil, authenticated: Bool = true,
        acceptsNoContent: Bool = false
    ) async throws -> Data {
        try await perform(
            path: path, method: method, body: body, authenticated: authenticated,
            acceptsNoContent: acceptsNoContent, extraHeaders: [:]
        ).0
    }

    private func perform(
        path: String, method: String, body: Data?, authenticated: Bool,
        acceptsNoContent: Bool, extraHeaders: [String: String]
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: normalizedBasePath + path, relativeTo: baseURL)?.absoluteURL,
              url.scheme == "https" else { throw HubClientError.insecureURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("2", forHTTPHeaderField: "X-PurePaste-Protocol")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if authenticated { addAuthentication(to: &request) }
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw HubClientError.invalidResponse }
        guard http.value(forHTTPHeaderField: "X-PurePaste-Protocol") == "2" else { throw ProtocolV2Error.unsupportedProtocol }
        if acceptsNoContent, http.statusCode == 204 { return (data, http) }
        guard (200..<300).contains(http.statusCode) else {
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { $0["error"] as? [String: Any] }?["code"] as? String ?? "http_error"
            throw HubClientError.http(http.statusCode, code)
        }
        if method == "HEAD", data.isEmpty { return (data, http) }
        guard !data.isEmpty else { throw HubClientError.invalidResponse }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["protocol_version"] as? NSNumber)?.intValue == 2 else {
            throw ProtocolV2Error.unsupportedProtocol
        }
        return (data, http)
    }

    private func addAuthentication(to request: inout URLRequest) {
        request.setValue("2", forHTTPHeaderField: "X-PurePaste-Protocol")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        request.setValue(spaceId, forHTTPHeaderField: "X-Space-Id")
        request.setValue(String(keyEpoch), forHTTPHeaderField: "X-Key-Epoch")
    }
}

public enum HubMessage: Sendable {
    case hello(HubHello)
    case event(hubSeq: Int64, record: EventRecord)
    case ack(EventAck)
    case pong
    case recordsCleared(minimum: Int64, latest: Int64)
    case disconnected(String)
    case ignored

    static func decode(_ data: Data) throws -> HubMessage {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["protocol_version"] as? NSNumber)?.intValue == 2,
              let type = object["type"] as? String else { throw ProtocolV2Error.unsupportedProtocol }
        switch type {
        case "hello": return .hello(try JSONDecoder.protocolV2.decode(HubHello.self, from: data))
        case "event":
            guard let seq = (object["hub_seq"] as? NSNumber)?.int64Value,
                  let value = object["record"], JSONSerialization.isValidJSONObject(value) else { throw HubClientError.invalidResponse }
            return .event(hubSeq: seq, record: try JSONDecoder.protocolV2.decode(EventRecord.self, from: JSONSerialization.data(withJSONObject: value)))
        case "ack":
            guard let value = object["ack"], JSONSerialization.isValidJSONObject(value) else { throw HubClientError.invalidResponse }
            return .ack(try JSONDecoder.protocolV2.decode(EventAck.self, from: JSONSerialization.data(withJSONObject: value)))
        case "pong": return .pong
        case "records_cleared":
            guard let minimum = (object["min_available_seq"] as? NSNumber)?.int64Value,
                  let latest = (object["latest_seq"] as? NSNumber)?.int64Value,
                  minimum >= 0, latest >= minimum else { throw HubClientError.invalidResponse }
            return .recordsCleared(
                minimum: minimum,
                latest: latest
            )
        default: return .ignored
        }
    }
}
