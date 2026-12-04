import Foundation
import NIOHTTP1

public actor LANBlobStore {
    private let root: URL
    private var leasedBytes: Int64 = 0

    public init(dataDirectory: URL) throws {
        root = dataDirectory.appendingPathComponent("files/lan-blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func handle(_ request: LANHTTPRequest) -> LANHTTPResponse {
        let path = request.head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.head.uri
        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 3, components[0] == "v2", components[1] == "blobs",
              isBlobId(components[2]) else {
            return .json(status: .badRequest, body: ProtocolV2.protocolError(code: "invalid_blob_id", message: "Blob ID 无效"))
        }
        let blobId = components[2]
        do {
            let scope = try scope(from: request)
            if request.head.method == .HEAD, components.count == 3 { return try head(blobId, scope: scope) }
            if components.count == 5, components[3] == "chunks", let index = Int(components[4]), index >= 0 {
                if request.head.method == .PUT { return try put(blobId: blobId, index: index, request: request, scope: scope) }
                if request.head.method == .GET { return try get(blobId: blobId, index: index, scope: scope) }
            }
            if request.head.method == .POST, components.count == 4, components[3] == "complete" {
                return try complete(blobId: blobId, request: request, scope: scope)
            }
            return .json(status: .notFound, body: ProtocolV2.protocolError(code: "route_not_found", message: "Blob 接口不存在"))
        } catch let error as BlobStoreError {
            return .json(status: error.status, body: ProtocolV2.protocolError(code: error.code, message: error.localizedDescription))
        } catch {
            return .json(status: .internalServerError, body: ProtocolV2.protocolError(code: "blob_io_error", message: error.localizedDescription))
        }
    }

    private func head(_ blobId: String, scope: BlobScope) throws -> LANHTTPResponse {
        let directory = blobDirectory(blobId, scope: scope)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        var headers = HTTPHeaders()
        headers.add(name: "X-Key-Epoch", value: String(scope.keyEpoch))
        if FileManager.default.fileExists(atPath: manifestURL.path),
           let data = try? Data(contentsOf: manifestURL),
           validManifestJSONShape(data),
           let manifest = try? JSONDecoder.protocolV2.decode(BlobChunkManifest.self, from: data),
           validManifestStructure(manifest, scope: scope) {
            headers.add(name: "X-Chunk-Count", value: String(manifest.chunkCount))
            headers.add(name: "X-Ciphertext-Total-Bytes", value: String(manifest.ciphertextTotalBytes))
            headers.add(name: "X-Blob-Manifest-Sha256", value: SyncCrypto.sha256Hex(data))
            return .init(status: .ok, headers: headers)
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return .init(status: .notFound)
        }
        let values = Set(names.compactMap { name -> Int? in
            guard name.hasSuffix(".verified.json"), let index = Int(name.dropLast(14)), index >= 0,
                  let metadataData = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let metadata = try? JSONDecoder.protocolV2.decode(ChunkMetadata.self, from: metadataData),
                  metadata.index == index, metadata.length >= 30,
                  metadata.length <= ProtocolV2.blobChunkBytes + 30, isDigest(metadata.sha256),
                  let chunk = try? Data(contentsOf: directory.appendingPathComponent("\(index).chunk")),
                  chunk.count == metadata.length, SyncCrypto.sha256Hex(chunk) == metadata.sha256 else { return nil }
            return index
        })
        headers.add(name: "X-Uploaded-Ranges", value: BlobRangeCodec.encode(values))
        return .init(status: .partialContent, headers: headers)
    }

    private func put(blobId: String, index: Int, request: LANHTTPRequest, scope: BlobScope) throws -> LANHTTPResponse {
        let directory = blobDirectory(blobId, scope: scope)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("manifest.json").path) {
            throw BlobStoreError(.conflict, "blob_frozen", "Blob 已冻结")
        }
        guard let digest = request.head.headers.first(name: "X-Chunk-Sha256"), isDigest(digest),
              let length = request.head.headers.first(name: "X-Chunk-Length").flatMap(Int.init), length == request.body.count,
              length >= 30, length <= ProtocolV2.blobChunkBytes + 30,
              let count = request.head.headers.first(name: "X-Chunk-Count").flatMap(Int.init), count > 0, index < count,
              count <= 1_000_000,
              SyncCrypto.sha256Hex(request.body) == digest else {
            throw BlobStoreError(.badRequest, "invalid_chunk", "分块长度或摘要无效")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ensureStagingMetadata(directory: directory, scope: scope, chunkCount: count)
        let destination = directory.appendingPathComponent("\(index).chunk")
        if let existing = try? Data(contentsOf: destination) {
            guard existing.count == length, SyncCrypto.sha256Hex(existing) == digest else {
                throw BlobStoreError(.conflict, "chunk_conflict", "同一分块索引内容冲突")
            }
            try writeChunkMetadata(
                directory: directory, metadata: .init(index: index, length: length, sha256: digest)
            )
            return .json(body: Data("{\"protocol_version\":2,\"state\":\"already_verified\"}".utf8))
        }
        let lease = try acquireLease(bytes: doubled(Int64(length)))
        defer { releaseLease(lease) }
        try request.body.write(to: destination, options: .atomic)
        try writeChunkMetadata(
            directory: directory, metadata: .init(index: index, length: length, sha256: digest)
        )
        return .json(status: .created, body: Data("{\"protocol_version\":2,\"state\":\"verified\"}".utf8))
    }

    private func get(blobId: String, index: Int, scope: BlobScope) throws -> LANHTTPResponse {
        let directory = blobDirectory(blobId, scope: scope)
        let manifestURL = directory.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL), validManifestJSONShape(manifestData),
              let manifest = try? JSONDecoder.protocolV2.decode(BlobChunkManifest.self, from: manifestData),
              validManifestStructure(manifest, scope: scope), index < manifest.chunkCount else {
            throw BlobStoreError(.conflict, "blob_not_frozen", "Blob 尚未冻结")
        }
        let expected = manifest.chunks[index]
        let url = directory.appendingPathComponent("\(index).chunk")
        guard let data = try? Data(contentsOf: url), data.count == expected.length,
              SyncCrypto.sha256Hex(data) == expected.sha256 else {
            throw BlobStoreError(.notFound, "chunk_not_found", "分块不存在或已损坏")
        }
        var headers = HTTPHeaders(); headers.add(name: "Content-Type", value: "application/octet-stream")
        headers.add(name: "X-Chunk-Sha256", value: expected.sha256)
        headers.add(name: "X-Chunk-Length", value: String(expected.length))
        return .init(status: .ok, headers: headers, body: data)
    }

    private func complete(blobId: String, request: LANHTTPRequest, scope: BlobScope) throws -> LANHTTPResponse {
        let body = request.body
        let directory = blobDirectory(blobId, scope: scope)
        let destination = directory.appendingPathComponent("manifest.json")
        guard validManifestJSONShape(body) else {
            throw BlobStoreError(.badRequest, "invalid_manifest", "Blob 清单字段无效")
        }
        if let existing = try? Data(contentsOf: destination) {
            guard existing == body else { throw BlobStoreError(.conflict, "blob_frozen", "Blob 已以另一清单冻结") }
            let manifest = try JSONDecoder.protocolV2.decode(BlobChunkManifest.self, from: body)
            guard validManifestStructure(manifest, scope: scope) else {
                throw BlobStoreError(.conflict, "blob_frozen", "既有 Blob 清单无效")
            }
            return try completeResponse(blobId: blobId, manifest: manifest, body: body, status: "already_frozen")
        }
        let manifest = try JSONDecoder.protocolV2.decode(BlobChunkManifest.self, from: body)
        guard validManifestStructure(manifest, scope: scope) else {
            throw BlobStoreError(.badRequest, "invalid_manifest", "Blob 清单不连续")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ensureStagingMetadata(directory: directory, scope: scope, chunkCount: manifest.chunkCount)
        var total: Int64 = 0
        for chunk in manifest.chunks {
            guard chunk.length >= 30, chunk.length <= ProtocolV2.blobChunkBytes + 30,
                  isDigest(chunk.sha256) else {
                throw BlobStoreError(.badRequest, "invalid_manifest", "Blob 清单摘要或长度无效")
            }
            let url = directory.appendingPathComponent("\(chunk.index).chunk")
            guard let data = try? Data(contentsOf: url), data.count == chunk.length,
                  SyncCrypto.sha256Hex(data) == chunk.sha256 else {
                throw BlobStoreError(.conflict, "manifest_chunk_mismatch", "分块与清单不一致")
            }
            let (next, overflow) = total.addingReportingOverflow(Int64(data.count))
            guard !overflow else { throw BlobStoreError(.badRequest, "invalid_manifest", "密文总长度溢出") }
            total = next
        }
        guard total == manifest.ciphertextTotalBytes else {
            throw BlobStoreError(.conflict, "ciphertext_length_mismatch", "密文总长度不一致")
        }
        let lease = try acquireLease(bytes: doubled(Int64(body.count)))
        defer { releaseLease(lease) }
        try body.write(to: destination, options: .atomic)
        return try completeResponse(blobId: blobId, manifest: manifest, body: body, status: "frozen")
    }

    private func scope(from request: LANHTTPRequest) throws -> BlobScope {
        guard let spaceId = request.head.headers.first(name: "X-Space-Id"),
              spaceId == spaceId.lowercased(), spaceId.count == 36, UUID(uuidString: spaceId) != nil,
              let epoch = request.head.headers.first(name: "X-Key-Epoch").flatMap(Int.init), epoch >= 1 else {
            throw BlobStoreError(.badRequest, "invalid_blob_scope", "Blob 空间或密钥轮换代无效")
        }
        return .init(spaceId: spaceId, keyEpoch: epoch)
    }

    private func blobDirectory(_ id: String, scope: BlobScope) -> URL {
        root.appendingPathComponent(scope.spaceId, isDirectory: true)
            .appendingPathComponent(String(scope.keyEpoch), isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    private func acquireLease(bytes: Int64) throws -> Int64 {
        guard bytes >= 0 else { throw BlobStoreError(.insufficientStorage, "blob_quota_exceeded", "Blob 配额不足") }
        let available = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let (needed, overflow) = leasedBytes.addingReportingOverflow(bytes)
        guard !overflow, available >= needed else {
            throw BlobStoreError(.insufficientStorage, "blob_quota_exceeded", "Blob 配额不足")
        }
        leasedBytes = needed
        return bytes
    }

    private func releaseLease(_ bytes: Int64) { leasedBytes = max(0, leasedBytes - bytes) }

    private func doubled(_ value: Int64) throws -> Int64 {
        let (result, overflow) = value.multipliedReportingOverflow(by: 2)
        guard !overflow else { throw BlobStoreError(.insufficientStorage, "blob_quota_exceeded", "Blob 配额不足") }
        return result
    }

    private func ensureStagingMetadata(directory: URL, scope: BlobScope, chunkCount: Int) throws {
        let destination = directory.appendingPathComponent("staging.json")
        let expected = StagingMetadata(spaceId: scope.spaceId, keyEpoch: scope.keyEpoch, chunkCount: chunkCount)
        let data = try JSONEncoder.protocolV2.encode(expected)
        if let existing = try? Data(contentsOf: destination) {
            guard existing == data else {
                throw BlobStoreError(.conflict, "blob_staging_conflict", "Blob 分块数量或空间不一致")
            }
            return
        }
        let lease = try acquireLease(bytes: doubled(Int64(data.count)))
        defer { releaseLease(lease) }
        try data.write(to: destination, options: .atomic)
    }

    private func writeChunkMetadata(directory: URL, metadata: ChunkMetadata) throws {
        let destination = directory.appendingPathComponent("\(metadata.index).verified.json")
        let data = try JSONEncoder.protocolV2.encode(metadata)
        if let existing = try? Data(contentsOf: destination) {
            guard existing == data else {
                throw BlobStoreError(.conflict, "chunk_conflict", "分块验证元数据冲突")
            }
            return
        }
        let lease = try acquireLease(bytes: doubled(Int64(data.count)))
        defer { releaseLease(lease) }
        try data.write(to: destination, options: .atomic)
    }

    private func isBlobId(_ value: String) -> Bool {
        isDigest(value)
    }

    private func isDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private func validManifestStructure(_ manifest: BlobChunkManifest, scope: BlobScope) -> Bool {
        guard manifest.protocolVersion == ProtocolV2.version, manifest.spaceId == scope.spaceId,
              manifest.keyEpoch == scope.keyEpoch, manifest.chunkCount > 0, manifest.chunkCount <= 1_000_000,
              manifest.chunkCount == manifest.chunks.count,
              manifest.chunks.enumerated().allSatisfy({ offset, chunk in
            chunk.index == offset && chunk.length >= 30 && chunk.length <= ProtocolV2.blobChunkBytes + 30 &&
            isDigest(chunk.sha256)
              }) else { return false }
        var total: Int64 = 0
        for chunk in manifest.chunks {
            let (next, overflow) = total.addingReportingOverflow(Int64(chunk.length))
            guard !overflow else { return false }
            total = next
        }
        return total == manifest.ciphertextTotalBytes
    }

    private func validManifestJSONShape(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body),
              let root = object as? [String: Any],
              Set(root.keys) == Set([
                  "protocol_version", "space_id", "key_epoch", "chunk_count", "chunks", "ciphertext_total_bytes"
              ]),
              let chunks = root["chunks"] as? [[String: Any]] else { return false }
        let chunkKeys = Set(["index", "length", "sha256"])
        return chunks.allSatisfy { Set($0.keys) == chunkKeys }
    }

    private func completeResponse(
        blobId: String, manifest: BlobChunkManifest, body: Data, status: String
    ) throws -> LANHTTPResponse {
        .json(body: try JSONEncoder.protocolV2.encode(BlobCompleteResponse(
            blobId: blobId, manifestSHA256: SyncCrypto.sha256Hex(body),
            ciphertextTotalBytes: manifest.ciphertextTotalBytes,
            chunkCount: manifest.chunkCount, status: status
        )))
    }
}

private struct BlobScope {
    let spaceId: String
    let keyEpoch: Int
}

private struct StagingMetadata: Codable {
    let protocolVersion = ProtocolV2.version
    let spaceId: String
    let keyEpoch: Int
    let chunkCount: Int
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case spaceId = "space_id"
        case keyEpoch = "key_epoch"
        case chunkCount = "chunk_count"
    }
}

private struct ChunkMetadata: Codable {
    let index: Int
    let length: Int
    let sha256: String
}

private struct BlobCompleteResponse: Encodable {
    let protocolVersion = ProtocolV2.version
    let blobId: String
    let manifestSHA256: String
    let ciphertextTotalBytes: Int64
    let chunkCount: Int
    let status: String
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case blobId = "blob_id"
        case manifestSHA256 = "manifest_sha256"
        case ciphertextTotalBytes = "ciphertext_total_bytes"
        case chunkCount = "chunk_count"
        case status
    }
}

private struct BlobStoreError: LocalizedError {
    let status: HTTPResponseStatus
    let code: String
    let message: String
    init(_ status: HTTPResponseStatus, _ code: String, _ message: String) { self.status = status; self.code = code; self.message = message }
    var errorDescription: String? { message }
}
