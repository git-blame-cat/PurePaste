import CryptoKit
import Foundation
import Network
import NIOHTTP1

public struct BlobChunkManifest: Codable, Sendable {
    public struct Chunk: Codable, Sendable {
        public let index: Int
        public let length: Int
        public let sha256: String
    }
    public let protocolVersion: Int
    public let spaceId: String
    public let keyEpoch: Int
    public let chunkCount: Int
    public let chunks: [Chunk]
    public let ciphertextTotalBytes: Int64
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"; case spaceId = "space_id"; case keyEpoch = "key_epoch"
        case chunkCount = "chunk_count"; case chunks; case ciphertextTotalBytes = "ciphertext_total_bytes"
    }

    public init(
        spaceId: String, keyEpoch: Int, chunkCount: Int,
        chunks: [Chunk], ciphertextTotalBytes: Int64
    ) {
        protocolVersion = ProtocolV2.version
        self.spaceId = spaceId
        self.keyEpoch = keyEpoch
        self.chunkCount = chunkCount
        self.chunks = chunks
        self.ciphertextTotalBytes = ciphertextTotalBytes
    }
}

public struct BlobDownloadedChunk: Sendable {
    public let data: Data
    public let sha256: String
}

public struct BlobUploadStatus: Sendable {
    public let verified: Set<Int>
    public let frozen: Bool
    public let chunkCount: Int?
}

public enum BlobTransportError: LocalizedError, Sendable, Equatable {
    case staleLANRoute(peerId: String, expectedGeneration: UInt64)

    public var code: String { "stale_lan_blob_route" }

    public var errorDescription: String? {
        switch self {
        case .staleLANRoute(let peerId, let generation):
            "LAN Blob 路由已失效：\(peerId)@\(generation)"
        }
    }
}

public protocol BlobTransport: Sendable {
    var maximumConcurrency: Int { get }
    var targetScope: String { get }
    func uploadStatus(blobId: String, keyEpoch: Int) async throws -> BlobUploadStatus
    func put(blobId: String, index: Int, chunk: Data, digest: String, count: Int, epoch: Int) async throws
    func get(blobId: String, index: Int) async throws -> BlobDownloadedChunk
    func complete(blobId: String, manifest: BlobChunkManifest) async throws
    func cancelOutstandingRequests()
}

public struct HubBlobTransport: BlobTransport {
    public let client: HubClient
    public var maximumConcurrency: Int { 2 }
    public var targetScope: String { "hub" }
    public func cancelOutstandingRequests() {}

    public func uploadStatus(blobId: String, keyEpoch: Int) async throws -> BlobUploadStatus {
        do {
            let (_, response) = try await client.rawRequest(path: "/v2/blobs/\(blobId)", method: "HEAD")
            switch response.statusCode {
            case 200:
                guard response.value(forHTTPHeaderField: "X-Key-Epoch").flatMap(Int.init) == keyEpoch,
                      let count = response.value(forHTTPHeaderField: "X-Chunk-Count").flatMap(Int.init),
                      count > 0, count <= 1_000_000,
                      let manifestDigest = response.value(forHTTPHeaderField: "X-Blob-Manifest-Sha256"),
                      Self.validDigest(manifestDigest),
                      response.value(forHTTPHeaderField: "X-Ciphertext-Total-Bytes").flatMap(Int64.init).map({ $0 >= 0 }) == true else {
                    throw HubClientError.invalidResponse
                }
                return .init(verified: Set(0..<count), frozen: true, chunkCount: count)
            case 206:
                guard response.value(forHTTPHeaderField: "X-Key-Epoch").flatMap(Int.init) == keyEpoch else {
                    throw HubClientError.invalidResponse
                }
                if let count = response.value(forHTTPHeaderField: "X-Chunk-Count").flatMap(Int.init),
                   !(1...1_000_000).contains(count) {
                    throw HubClientError.invalidResponse
                }
                return .init(
                    verified: BlobRangeCodec.decode(response.value(forHTTPHeaderField: "X-Uploaded-Ranges") ?? ""),
                    frozen: false, chunkCount: nil
                )
            default:
                throw HubClientError.invalidResponse
            }
        } catch HubClientError.http(404, _) { return .init(verified: [], frozen: false, chunkCount: nil) }
    }

    public func put(blobId: String, index: Int, chunk: Data, digest: String, count: Int, epoch: Int) async throws {
        _ = try await client.rawRequest(
            path: "/v2/blobs/\(blobId)/chunks/\(index)", method: "PUT", body: chunk,
            extraHeaders: [
                "Content-Type": "application/octet-stream", "X-Chunk-Sha256": digest,
                "X-Chunk-Length": String(chunk.count), "X-Chunk-Count": String(count),
                "X-Key-Epoch": String(epoch)
            ]
        )
    }

    public func get(blobId: String, index: Int) async throws -> BlobDownloadedChunk {
        let response = try await client.rawBinaryRequest(path: "/v2/blobs/\(blobId)/chunks/\(index)")
        guard let digest = response.1.value(forHTTPHeaderField: "X-Chunk-Sha256"), Self.validDigest(digest),
              let length = response.1.value(forHTTPHeaderField: "X-Chunk-Length").flatMap(Int.init),
              length == response.0.count, SyncCrypto.sha256Hex(response.0) == digest else {
            throw ProtocolV2Error.invalidRecord("blob_chunk_headers")
        }
        return .init(data: response.0, sha256: digest)
    }

    public func complete(blobId: String, manifest: BlobChunkManifest) async throws {
        try manifest.validate()
        _ = try await client.rawRequest(
            path: "/v2/blobs/\(blobId)/complete", method: "POST",
            body: JSONEncoder.protocolV2.encode(manifest), extraHeaders: ["Content-Type": "application/json"]
        )
    }

    private static func validDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
}

public struct LANBlobTransport: BlobTransport {
    public typealias RouteValidator = @Sendable (_ peerId: String, _ routeGeneration: UInt64) async -> Bool

    public let client: LANHTTPClient
    public let endpoint: Network.NWEndpoint
    public let pin: String
    public let authenticator: LANRequestAuthenticator
    public let peerId: String
    public let routeGeneration: UInt64
    public let routeValidator: RouteValidator
    public var maximumConcurrency: Int { 4 }
    public var targetScope: String { "peer:\(peerId)" }

    public init(
        client: LANHTTPClient,
        endpoint: Network.NWEndpoint,
        pin: String,
        authenticator: LANRequestAuthenticator,
        peerId: String,
        routeGeneration: UInt64,
        routeValidator: @escaping RouteValidator
    ) {
        self.client = client; self.endpoint = endpoint; self.pin = pin; self.authenticator = authenticator
        self.peerId = peerId; self.routeGeneration = routeGeneration; self.routeValidator = routeValidator
    }

    public func cancelOutstandingRequests() { client.cancelOutstandingRequests(for: peerId) }

    public func uploadStatus(blobId: String, keyEpoch: Int) async throws -> BlobUploadStatus {
        try await validateRoute()
        let path = "/v2/blobs/\(blobId)"
        let response = try await client.request(
            endpoint: endpoint, pinnedSPKI: pin, method: .HEAD, pathAndQuery: path,
            headers: authenticator.headers(method: .HEAD, pathAndQuery: path), dialKey: peerId
        )
        try await validateRoute()
        switch response.status {
        case .notFound:
            return .init(verified: [], frozen: false, chunkCount: nil)
        case .ok:
            guard response.headers.first(name: "X-Key-Epoch").flatMap(Int.init) == keyEpoch,
                  let count = response.headers.first(name: "X-Chunk-Count").flatMap(Int.init),
                  count > 0, count <= 1_000_000,
                  let manifestDigest = response.headers.first(name: "X-Blob-Manifest-Sha256"),
                  manifestDigest.count == 64,
                  manifestDigest.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
                  response.headers.first(name: "X-Ciphertext-Total-Bytes").flatMap(Int64.init).map({ $0 >= 0 }) == true else {
                throw HubClientError.invalidResponse
            }
            return .init(verified: Set(0..<count), frozen: true, chunkCount: count)
        case .partialContent:
            guard response.headers.first(name: "X-Key-Epoch").flatMap(Int.init) == keyEpoch else {
                throw HubClientError.invalidResponse
            }
            if let count = response.headers.first(name: "X-Chunk-Count").flatMap(Int.init),
               !(1...1_000_000).contains(count) {
                throw HubClientError.invalidResponse
            }
            return .init(
                verified: BlobRangeCodec.decode(response.headers.first(name: "X-Uploaded-Ranges") ?? ""),
                frozen: false, chunkCount: nil
            )
        default:
            throw HubClientError.invalidResponse
        }
    }

    public func put(blobId: String, index: Int, chunk: Data, digest: String, count: Int, epoch: Int) async throws {
        try await validateRoute()
        let path = "/v2/blobs/\(blobId)/chunks/\(index)"
        var headers = authenticator.headers(method: .PUT, pathAndQuery: path)
        headers.add(name: "Content-Type", value: "application/octet-stream")
        headers.add(name: "X-Chunk-Sha256", value: digest); headers.add(name: "X-Chunk-Length", value: String(chunk.count))
        headers.add(name: "X-Chunk-Count", value: String(count)); headers.add(name: "X-Key-Epoch", value: String(epoch))
        let response = try await client.request(
            endpoint: endpoint, pinnedSPKI: pin, method: .PUT, pathAndQuery: path,
            headers: headers, body: chunk, dialKey: peerId
        )
        try await validateRoute()
        guard (200..<300).contains(Int(response.status.code)) else { throw HubClientError.http(Int(response.status.code), "blob_put_failed") }
    }

    public func get(blobId: String, index: Int) async throws -> BlobDownloadedChunk {
        try await validateRoute()
        let path = "/v2/blobs/\(blobId)/chunks/\(index)"
        let response = try await client.request(
            endpoint: endpoint, pinnedSPKI: pin, method: .GET, pathAndQuery: path,
            headers: authenticator.headers(method: .GET, pathAndQuery: path), dialKey: peerId
        )
        try await validateRoute()
        guard response.status == .ok,
              let digest = response.headers.first(name: "X-Chunk-Sha256"), digest.count == 64,
              digest.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }),
              let length = response.headers.first(name: "X-Chunk-Length").flatMap(Int.init),
              length == response.body.count, SyncCrypto.sha256Hex(response.body) == digest else {
            throw HubClientError.http(Int(response.status.code), "blob_get_failed")
        }
        return .init(data: response.body, sha256: digest)
    }

    public func complete(blobId: String, manifest: BlobChunkManifest) async throws {
        try await validateRoute()
        try manifest.validate()
        let path = "/v2/blobs/\(blobId)/complete"
        let body = try JSONEncoder.protocolV2.encode(manifest)
        let response = try await client.request(
            endpoint: endpoint, pinnedSPKI: pin, method: .POST, pathAndQuery: path,
            headers: authenticator.headers(method: .POST, pathAndQuery: path), body: body, dialKey: peerId
        )
        try await validateRoute()
        guard (200..<300).contains(Int(response.status.code)) else { throw HubClientError.http(Int(response.status.code), "blob_complete_failed") }
    }

    private func validateRoute() async throws {
        guard await routeValidator(peerId, routeGeneration) else {
            throw BlobTransportError.staleLANRoute(peerId: peerId, expectedGeneration: routeGeneration)
        }
    }
}

private extension BlobChunkManifest {
    func validate() throws {
        guard protocolVersion == ProtocolV2.version,
              spaceId == spaceId.lowercased(), spaceId.count == 36, UUID(uuidString: spaceId) != nil,
              keyEpoch >= 1, chunkCount > 0, chunkCount <= 1_000_000,
              chunks.count == chunkCount,
              chunks.enumerated().allSatisfy({ $0.element.index == $0.offset }),
              ciphertextTotalBytes >= 0 else {
            throw ProtocolV2Error.invalidRecord("blob_manifest")
        }
        var total: Int64 = 0
        for chunk in chunks {
            guard chunk.length >= 30, chunk.length <= ProtocolV2.blobChunkBytes + 30,
                  chunk.sha256.count == 64,
                  chunk.sha256.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
                throw ProtocolV2Error.invalidRecord("blob_manifest_chunk")
            }
            let (next, overflow) = total.addingReportingOverflow(Int64(chunk.length))
            guard !overflow else { throw ProtocolV2Error.invalidRecord("ciphertext_total_bytes") }
            total = next
        }
        guard total == ciphertextTotalBytes else {
            throw ProtocolV2Error.invalidRecord("ciphertext_total_bytes")
        }
    }
}

public actor BlobTransferService {
    public typealias ProgressHandler = @Sendable () async -> Void

    private let db: Database
    private var cancelled = Set<String>()
    private var activeTransfers = Set<String>()
    private var activeGenerations: [String: Int] = [:]
    private var activeVerifiedRanges: [String: Set<Int>] = [:]
    private var activeTargetScopes: [String: String] = [:]
    private var activeTransports: [String: any BlobTransport] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var progressHandler: ProgressHandler?

    public init(database: Database) { db = database }

    public func setProgressHandler(_ handler: ProgressHandler?) async {
        progressHandler = handler
        await notifyProgress()
    }

    public func cancel(transferId: String) async {
        cancelled.insert(transferId)
        db.cancelBlobRouteJobs(transferId: transferId)
        if persistPaused(transferId: transferId, reason: "cancelled") { await notifyProgress() }
    }
    public func retry(transferId: String) {
        cancelled.remove(transferId)
        db.retryBlobRouteJobs(transferId: transferId)
    }

    public func cancelAll() async {
        cancelled.formUnion(activeTransfers)
        var changed = false
        for transferId in activeTransfers {
            activeTransports[transferId]?.cancelOutstandingRequests()
            db.cancelBlobRouteJobs(transferId: transferId)
            changed = persistPaused(transferId: transferId, reason: "cancelled_for_space_switch") || changed
        }
        if changed { await notifyProgress() }
    }

    /// 路由代次变化或 peer 撤销时只停止该 target 的在途 Blob；路线重排由 SyncEngine/Database 负责。
    public func cancel(targetScope: String) async {
        let transferIds = activeTargetScopes.compactMap { transferId, scope in
            scope == targetScope ? transferId : nil
        }
        guard !transferIds.isEmpty else { return }
        var changed = false
        for transferId in transferIds {
            activeTransports[transferId]?.cancelOutstandingRequests()
            changed = persistPaused(
                transferId: transferId, reason: "cancelled_for_target_route_change"
            ) || changed
        }
        if changed { await notifyProgress() }
    }

    public func waitForIdle() async {
        guard !activeTransfers.isEmpty else { return }
        await withCheckedContinuation { continuation in idleWaiters.append(continuation) }
    }

    public func upload(
        syncKey: String,
        sourceRevision: String,
        targetScope: String,
        snapshot: URL,
        isGeneratedZIP: Bool,
        keys: DerivedKeys,
        transport: any BlobTransport,
        transferId: String = SyncCrypto.uuidV7(),
        leaseId: String? = nil
    ) async throws -> (blobId: String, plaintextSHA256: String) {
        guard activeTransfers.insert(transferId).inserted else {
            throw ProtocolV2Error.invalidRecord("transfer_already_active")
        }
        defer { finishTransfer(transferId) }
        guard targetScope == transport.targetScope else {
            throw ProtocolV2Error.invalidRecord("blob_target_scope")
        }
        activeTargetScopes[transferId] = targetScope
        activeTransports[transferId] = transport
        cancelled.remove(transferId)
        let (plainHash, byteCount) = try Self.hashFile(snapshot)
        let blobId = try SyncCrypto.blobId(plaintextSHA256Hex: plainHash, blobIdKey: keys.blobIdKey)
        let chunkCount = max(1, Int((byteCount + Int64(ProtocolV2.blobChunkBytes) - 1) / Int64(ProtocolV2.blobChunkBytes)))
        let generation = try db.registerBlobTransfer(
            transferId: transferId, syncKey: syncKey, blobId: blobId, plaintextSHA256: plainHash,
            direction: "upload", sourceKind: transport.maximumConcurrency == 4 ? "lan" : "hub",
            snapshotFile: snapshot.path, plaintextBytes: byteCount, ciphertextBytes: 0,
            chunkCount: chunkCount, isGeneratedZIP: isGeneratedZIP,
            sourceRevision: sourceRevision, leaseId: leaseId
        )
        try db.enqueueBlobRouteJob(
            syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId,
            targetScope: targetScope, transferId: transferId, snapshotFile: snapshot.path,
            isGeneratedZIP: isGeneratedZIP
        )
        try db.markBlobRouteJobRunning(
            syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId, targetScope: targetScope
        )
        activeGenerations[transferId] = generation
        activeVerifiedRanges[transferId] = []
        await notifyProgress()
        var completed = Set<Int>()
        do {
            if cancelled.contains(transferId) || Task.isCancelled { throw CancellationError() }
            let status = try await transport.uploadStatus(blobId: blobId, keyEpoch: keys.keyEpoch)
            let already = status.verified
            guard !status.frozen || status.chunkCount == chunkCount else {
                throw ProtocolV2Error.invalidRecord("frozen_blob_chunk_count")
            }
            guard already.allSatisfy({ $0 >= 0 && $0 < chunkCount }) else {
                throw ProtocolV2Error.invalidRecord("uploaded_ranges")
            }
            var manifest = [BlobChunkManifest.Chunk?](repeating: nil, count: chunkCount)
            completed = already
            activeVerifiedRanges[transferId] = completed
            var next = 0
            try await withThrowingTaskGroup(of: BlobChunkManifest.Chunk.self) { group in
            var inFlight = 0
            while inFlight < transport.maximumConcurrency, next < chunkCount {
                let index = next; next += 1
                let encrypted = try encryptedChunk(snapshot: snapshot, index: index, count: chunkCount, blobId: blobId, keys: keys)
                let chunk = BlobChunkManifest.Chunk(index: index, length: encrypted.count, sha256: SyncCrypto.sha256Hex(encrypted))
                manifest[index] = chunk
                if already.contains(index) { completed.insert(index); continue }
                inFlight += 1
                group.addTask {
                    try Task.checkCancellation()
                    try await transport.put(blobId: blobId, index: index, chunk: encrypted, digest: chunk.sha256, count: chunkCount, epoch: keys.keyEpoch)
                    return chunk
                }
            }
            while let chunk = try await group.next() {
                inFlight -= 1
                if cancelled.contains(transferId) { group.cancelAll(); throw CancellationError() }
                completed.insert(chunk.index)
                activeVerifiedRanges[transferId] = completed
                guard try db.updateBlobTransfer(
                    transferId: transferId, verifiedRanges: BlobRangeCodec.encode(completed),
                    state: "running", generation: generation
                ) else { throw ProtocolV2Error.invalidRecord("stale_transfer_generation") }
                await notifyProgress()
                if cancelled.contains(transferId) || Task.isCancelled {
                    group.cancelAll(); throw CancellationError()
                }
                while inFlight < transport.maximumConcurrency, next < chunkCount {
                    let index = next; next += 1
                    let encrypted = try encryptedChunk(snapshot: snapshot, index: index, count: chunkCount, blobId: blobId, keys: keys)
                    let pending = BlobChunkManifest.Chunk(index: index, length: encrypted.count, sha256: SyncCrypto.sha256Hex(encrypted))
                    manifest[index] = pending
                    if already.contains(index) { completed.insert(index); continue }
                    inFlight += 1
                    group.addTask {
                        try Task.checkCancellation()
                        try await transport.put(blobId: blobId, index: index, chunk: encrypted, digest: pending.sha256, count: chunkCount, epoch: keys.keyEpoch)
                        return pending
                    }
                }
            }
            }
            if cancelled.contains(transferId) || Task.isCancelled { throw CancellationError() }
            // 已存在的块仍需确定摘要；从冻结快照重新派生，不重传。
            for index in 0..<chunkCount where manifest[index] == nil {
                let encrypted = try encryptedChunk(snapshot: snapshot, index: index, count: chunkCount, blobId: blobId, keys: keys)
                manifest[index] = .init(index: index, length: encrypted.count, sha256: SyncCrypto.sha256Hex(encrypted))
            }
            let chunks = manifest.compactMap { $0 }
            let ciphertextTotal = try Self.totalCiphertextBytes(chunks)
            let complete = BlobChunkManifest(
                spaceId: keys.spaceId, keyEpoch: keys.keyEpoch, chunkCount: chunkCount, chunks: chunks,
                ciphertextTotalBytes: ciphertextTotal
            )
            if !status.frozen {
                try await transport.complete(blobId: blobId, manifest: complete)
            }
            try publishLocalManifest(blobId: blobId, manifest: complete)
            guard try db.updateBlobTransfer(
                transferId: transferId, verifiedRanges: BlobRangeCodec.encode(Set(0..<chunkCount)),
                state: "completed", generation: generation
            ) else { throw ProtocolV2Error.invalidRecord("stale_transfer_generation") }
            activeGenerations.removeValue(forKey: transferId)
            await notifyProgress()
            return (blobId, plainHash)
        } catch {
            let wasCancelled = error is CancellationError || cancelled.contains(transferId) || Task.isCancelled
            if wasCancelled {
                db.cancelBlobRouteJobs(transferId: transferId)
            } else {
                db.failBlobRouteJob(
                    syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId,
                    targetScope: targetScope, error: error.localizedDescription, retryAfter: 2
                )
            }
            let changed = (try? db.updateBlobTransfer(
                transferId: transferId, verifiedRanges: BlobRangeCodec.encode(completed),
                state: wasCancelled ? "paused" : "failed",
                error: wasCancelled ? "cancelled" : error.localizedDescription, generation: generation
            )) == true
            if changed { await notifyProgress() }
            if wasCancelled { throw CancellationError() }
            throw error
        }
    }

    public func download(
        syncKey: String,
        sourceRevision: String,
        blobId: String,
        expectedPlaintextSHA256: String,
        expectedPlaintextBytes: Int64,
        chunkCount: Int,
        isGeneratedZIP: Bool,
        destination: URL,
        keys: DerivedKeys,
        transports: [any BlobTransport],
        transferId: String = SyncCrypto.uuidV7()
    ) async throws -> String {
        guard expectedPlaintextBytes >= 0 else { throw ProtocolV2Error.invalidRecord("plaintext_bytes") }
        let expectedChunkCount = expectedPlaintextBytes == 0 ? 1 : Int(
            (expectedPlaintextBytes - 1) / Int64(ProtocolV2.blobChunkBytes) + 1
        )
        guard !transports.isEmpty, chunkCount == expectedChunkCount, chunkCount <= 1_000_000,
              Self.validDigest(expectedPlaintextSHA256), Self.validDigest(blobId) else {
            throw ProtocolV2Error.invalidRecord("blob_manifest")
        }
        let chunks = Self.downloadChunks(plaintextBytes: expectedPlaintextBytes, chunkCount: chunkCount)
        guard activeTransfers.insert(transferId).inserted else {
            throw ProtocolV2Error.invalidRecord("transfer_already_active")
        }
        defer { finishTransfer(transferId) }
        activeTargetScopes[transferId] = transports[0].targetScope
        activeTransports[transferId] = transports[0]
        cancelled.remove(transferId)

        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let partialKey = SyncCrypto.sha256Hex(Data(transferId.utf8))
        let partial = parent.appendingPathComponent(".\(destination.lastPathComponent).\(partialKey).partial")
        let ciphertextBytes = try Self.totalCiphertextBytes(chunks)
        let generation = try db.registerBlobTransfer(
            transferId: transferId, syncKey: syncKey, blobId: blobId, plaintextSHA256: expectedPlaintextSHA256,
            direction: "download", sourceKind: transports[0].maximumConcurrency == 4 ? "lan" : "hub",
            snapshotFile: partial.path, plaintextBytes: expectedPlaintextBytes,
            ciphertextBytes: ciphertextBytes, chunkCount: chunks.count,
            isGeneratedZIP: isGeneratedZIP,
            sourceRevision: sourceRevision
        )
        activeGenerations[transferId] = generation
        activeVerifiedRanges[transferId] = []
        await notifyProgress()
        var lastError: Error = URLError(.resourceUnavailable)
        for transport in transports {
            do {
                activeTargetScopes[transferId] = transport.targetScope
                activeTransports[transferId] = transport
                try? FileManager.default.removeItem(at: partial)
                activeVerifiedRanges[transferId] = []
                try await download(
                    blobId: blobId, expectedPlaintextSHA256: expectedPlaintextSHA256,
                    expectedPlaintextBytes: expectedPlaintextBytes, chunks: chunks, destination: destination,
                    partial: partial, keys: keys, transport: transport, transferId: transferId,
                    generation: generation, isGeneratedZIP: isGeneratedZIP
                )
                return transport.targetScope
            } catch {
                lastError = error
                try? FileManager.default.removeItem(at: partial)
                if cancelled.contains(transferId) || Task.isCancelled {
                    lastError = CancellationError(); break
                }
            }
        }
        let persistedRanges = BlobRangeCodec.encode(activeVerifiedRanges[transferId] ?? [])
        let changed = (try? db.updateBlobTransfer(
            transferId: transferId, verifiedRanges: persistedRanges,
            state: lastError is CancellationError ? "paused" : "failed",
            error: lastError.localizedDescription, generation: generation
        )) == true
        if changed { await notifyProgress() }
        throw lastError
    }

    private func download(
        blobId: String,
        expectedPlaintextSHA256: String,
        expectedPlaintextBytes: Int64,
        chunks: [DownloadChunk],
        destination: URL,
        partial: URL,
        keys: DerivedKeys,
        transport: any BlobTransport,
        transferId: String,
        generation: Int,
        isGeneratedZIP: Bool
    ) async throws {
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        var hasher = SHA256(); var total: Int64 = 0; var verified = Set<Int>()
        for windowStart in stride(from: 0, to: chunks.count, by: transport.maximumConcurrency) {
            if cancelled.contains(transferId) { throw CancellationError() }
            let window = Array(chunks[windowStart..<min(chunks.count, windowStart + transport.maximumConcurrency)])
            let plaintexts = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                for chunk in window {
                    group.addTask {
                        let received = try await transport.get(blobId: blobId, index: chunk.index)
                        guard received.data.count >= 30,
                              received.data.count <= ProtocolV2.blobChunkBytes + 30,
                              Self.validDigest(received.sha256),
                              SyncCrypto.sha256Hex(received.data) == received.sha256 else {
                            throw ProtocolV2Error.invalidRecord("blob_chunk_digest")
                        }
                        let opened = try SyncCrypto.openEnvelope(
                            envelope: received.data,
                            encKey: keys.encKey,
                            maximumPlaintextBytes: chunk.plaintextLength,
                            aadBuilder: { flags in
                            ProtocolV2.blobAAD(
                                spaceId: keys.spaceId, keyEpoch: keys.keyEpoch, blobId: blobId,
                                chunkIndex: chunk.index, chunkCount: chunks.count, flags: flags
                            )
                        })
                        guard !isGeneratedZIP || opened.1 == 0 else {
                            throw ProtocolV2Error.invalidRecord("zip_blob_compression")
                        }
                        let plain = opened.0
                        guard plain.count == chunk.plaintextLength else {
                            throw ProtocolV2Error.invalidRecord("blob_chunk_plaintext_length")
                        }
                        return (chunk.index, plain)
                    }
                }
                var values: [(Int, Data)] = []
                for try await value in group { values.append(value) }
                return values.sorted { $0.0 < $1.0 }
            }
            if cancelled.contains(transferId) || Task.isCancelled { throw CancellationError() }
            for (index, data) in plaintexts {
                try output.write(contentsOf: data); hasher.update(data: data); total += Int64(data.count); verified.insert(index)
            }
            activeVerifiedRanges[transferId] = verified
            guard try db.updateBlobTransfer(
                transferId: transferId, verifiedRanges: BlobRangeCodec.encode(verified), state: "running", generation: generation
            ) else { throw ProtocolV2Error.invalidRecord("stale_transfer_generation") }
            await notifyProgress()
        }
        try output.synchronize()
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == expectedPlaintextBytes, digest == expectedPlaintextSHA256,
              try SyncCrypto.blobId(plaintextSHA256Hex: digest, blobIdKey: keys.blobIdKey) == blobId else {
            throw ProtocolV2Error.invalidRecord("blob_plaintext")
        }
        // 发布前的 CAS 是 generation 的提交屏障；只有当前 attempt 才可触碰最终路径。
        guard try db.updateBlobTransfer(
            transferId: transferId, verifiedRanges: BlobRangeCodec.encode(Set(0..<chunks.count)),
            state: "running", generation: generation
        ) else { throw ProtocolV2Error.invalidRecord("stale_transfer_generation") }
        await notifyProgress()
        if cancelled.contains(transferId) || Task.isCancelled { throw CancellationError() }
        let replaced = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).replaced-\(UUID().uuidString)")
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.moveItem(at: destination, to: replaced)
        }
        do {
            try FileManager.default.moveItem(at: partial, to: destination)
        } catch {
            if FileManager.default.fileExists(atPath: replaced.path) {
                try? FileManager.default.moveItem(at: replaced, to: destination)
            }
            throw error
        }
        guard try db.updateBlobTransfer(
            transferId: transferId, verifiedRanges: BlobRangeCodec.encode(Set(0..<chunks.count)),
            state: "completed", generation: generation
        ) else {
            try? FileManager.default.removeItem(at: destination)
            if FileManager.default.fileExists(atPath: replaced.path) {
                try? FileManager.default.moveItem(at: replaced, to: destination)
            }
            throw ProtocolV2Error.invalidRecord("stale_transfer_generation")
        }
        activeGenerations.removeValue(forKey: transferId)
        await notifyProgress()
        try? FileManager.default.removeItem(at: replaced)
    }

    private func encryptedChunk(
        snapshot: URL, index: Int, count: Int, blobId: String, keys: DerivedKeys
    ) throws -> Data {
        // 发送端也保留同一组不可变密文块，使后来上线的已配对设备可以从本机 GET 拉取，
        // 而无需重新加密出一套与既有断点摘要不一致的随机 nonce 密文。
        let directory = localBlobDirectory(blobId: blobId, keys: keys)
        let cached = directory.appendingPathComponent("\(index).chunk")
        if let data = try? Data(contentsOf: cached) { return data }
        let handle = try FileHandle(forReadingFrom: snapshot)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(index * ProtocolV2.blobChunkBytes))
        let plain = try handle.read(upToCount: ProtocolV2.blobChunkBytes) ?? Data()
        let encrypted = try SyncCrypto.sealEnvelope(
            plaintext: plain, encKey: keys.encKey,
            aad: ProtocolV2.blobAAD(
                spaceId: keys.spaceId, keyEpoch: keys.keyEpoch, blobId: blobId,
                chunkIndex: index, chunkCount: count, flags: 0
            )
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encrypted.write(to: cached, options: .atomic)
        return encrypted
    }

    private func publishLocalManifest(blobId: String, manifest: BlobChunkManifest) throws {
        let directory = db.dataDir
            .appendingPathComponent("files/lan-blobs", isDirectory: true)
            .appendingPathComponent(manifest.spaceId, isDirectory: true)
            .appendingPathComponent(String(manifest.keyEpoch), isDirectory: true)
            .appendingPathComponent(blobId, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("manifest.json")
        let encoded = try JSONEncoder.protocolV2.encode(manifest)
        if let existing = try? Data(contentsOf: destination) {
            guard existing == encoded else { throw ProtocolV2Error.invalidRecord("local_blob_manifest_conflict") }
            return
        }
        try encoded.write(to: destination, options: .atomic)
    }

    private static func hashFile(_ url: URL) throws -> (String, Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256(); var bytes: Int64 = 0
        while let data = try handle.read(upToCount: 1_024 * 1_024), !data.isEmpty { hasher.update(data: data); bytes += Int64(data.count) }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), bytes)
    }

    private func localBlobDirectory(blobId: String, keys: DerivedKeys) -> URL {
        db.dataDir.appendingPathComponent("files/lan-blobs", isDirectory: true)
            .appendingPathComponent(keys.spaceId, isDirectory: true)
            .appendingPathComponent(String(keys.keyEpoch), isDirectory: true)
            .appendingPathComponent(blobId, isDirectory: true)
    }

    private static func validDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private static func totalCiphertextBytes(_ chunks: [BlobChunkManifest.Chunk]) throws -> Int64 {
        var total: Int64 = 0
        for chunk in chunks {
            let (next, overflow) = total.addingReportingOverflow(Int64(chunk.length))
            guard !overflow else { throw ProtocolV2Error.invalidRecord("ciphertext_total_bytes") }
            total = next
        }
        return total
    }

    private static func totalCiphertextBytes(_ chunks: [DownloadChunk]) throws -> Int64 {
        var total: Int64 = 0
        for chunk in chunks {
            let (next, overflow) = total.addingReportingOverflow(Int64(chunk.plaintextLength + 30))
            guard !overflow else { throw ProtocolV2Error.invalidRecord("ciphertext_total_bytes") }
            total = next
        }
        return total
    }

    private static func downloadChunks(plaintextBytes: Int64, chunkCount: Int) -> [DownloadChunk] {
        (0..<chunkCount).map { index in
            let offset = Int64(index) * Int64(ProtocolV2.blobChunkBytes)
            let plaintextLength = max(0, min(Int64(ProtocolV2.blobChunkBytes), plaintextBytes - offset))
            return .init(index: index, plaintextLength: Int(plaintextLength))
        }
    }

    private func persistPaused(transferId: String, reason: String) -> Bool {
        guard let generation = activeGenerations[transferId] else { return false }
        let ranges = BlobRangeCodec.encode(activeVerifiedRanges[transferId] ?? [])
        return (try? db.updateBlobTransfer(
            transferId: transferId, verifiedRanges: ranges, state: "paused",
            error: reason, generation: generation
        )) == true
    }

    private func notifyProgress() async { await progressHandler?() }

    private func finishTransfer(_ transferId: String) {
        activeTransfers.remove(transferId)
        activeGenerations.removeValue(forKey: transferId)
        activeVerifiedRanges.removeValue(forKey: transferId)
        activeTargetScopes.removeValue(forKey: transferId)
        activeTransports.removeValue(forKey: transferId)
        guard activeTransfers.isEmpty, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll(keepingCapacity: true)
        for continuation in waiters { continuation.resume() }
    }
}

private struct DownloadChunk: Sendable {
    let index: Int
    let plaintextLength: Int
}

public enum BlobRangeCodec {
    public static func encode(_ values: Set<Int>) -> String {
        let sorted = values.filter { $0 >= 0 }.sorted()
        guard var start = sorted.first else { return "" }
        var end = start; var parts: [String] = []
        for value in sorted.dropFirst() {
            if value == end + 1 { end = value; continue }
            parts.append(start == end ? String(start) : "\(start)-\(end)"); start = value; end = value
        }
        parts.append(start == end ? String(start) : "\(start)-\(end)")
        return parts.joined(separator: ",")
    }

    public static func decode(_ value: String) -> Set<Int> {
        var output = Set<Int>()
        for part in value.split(separator: ",") {
            let bounds = part.split(separator: "-", maxSplits: 1).compactMap { Int($0) }
            if bounds.count == 1, bounds[0] >= 0 { output.insert(bounds[0]) }
            if bounds.count == 2, bounds[0] >= 0, bounds[1] >= bounds[0], bounds[1] - bounds[0] <= 1_000_000 {
                output.formUnion(bounds[0]...bounds[1])
            }
        }
        return output
    }
}

