import CryptoKit
import Darwin
import Foundation
import Network

public struct ActiveTransferSnapshot: Sendable, Hashable {
    public let syncKey: String
    public let channel: String // "lan" | "hub"
    public let direction: String // "upload" | "download"
    public let title: String
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double
    public let state: String // "running" | "completed" | "failed"
    public let lastError: String?

    public init(
        syncKey: String,
        channel: String,
        direction: String,
        title: String,
        completedBytes: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double = 0,
        state: String,
        lastError: String?
    ) {
        self.syncKey = syncKey
        self.channel = channel
        self.direction = direction
        self.title = title
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.state = state
        self.lastError = lastError
    }

    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(completedBytes) / Double(totalBytes))
    }
}

/// Protocol Suite v3 零副本流式分块 Blob 引擎：
/// - 准备阶段逐 4 MiB 块计算明文 SHA-256（防流式直传脏块毒丸）；
/// - 使用确定性 Chunk Nonce，按块 FileHandle.seek 零密文副本直传（Hub 2 路 / LAN 4 路）；
/// - 跳过已压缩后缀与 is_zip=true 的 Zstd 压缩；
/// - 上传前调用 POST /v3/blobs/check 秒传去重，遇 409 chunk_conflict 自动退避重查 HEAD。
public actor BlobTransferService {
    private static let incompressibleExts: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif",
        "mp4", "mov", "mkv", "avi", "mp3", "aac", "m4a", "flac", "ogg",
        "zip", "gz", "bz2", "xz", "7z", "rar", "zst", "apk", "ipa", "dmg", "pkg", "pdf"
    ]

    private struct LanServeTracker {
        var servedChunks: Set<Int>
        var servedBytes: Int64
        var startedAt: Date
        var lastPublishAt: Date
        var lastActivityAt: Date
        var idleTimeoutSeconds: TimeInterval
        var cleanupTask: Task<Void, Never>?
    }

    private let db: Database
    private var active: [String: ActiveTransferSnapshot] = [:]
    private var activeCancelers: [String: [UUID: @Sendable () -> Void]] = [:]
    private var lanServeTrackers: [String: LanServeTracker] = [:]
    private var onProgress: (@Sendable ([ActiveTransferSnapshot]) async -> Void)?

    public init(database: Database) {
        self.db = database
    }

    public func setProgressHandler(_ handler: @escaping @Sendable ([ActiveTransferSnapshot]) async -> Void) {
        onProgress = handler
    }

    public func currentSnapshots() -> [ActiveTransferSnapshot] {
        Array(active.values).sorted { $0.syncKey < $1.syncKey }
    }

    /// 按 syncKey 精确取消在途上传或下载，不影响其它条目队列，并立刻清空该条目活跃快照。
    public func cancel(syncKey: String, channel: String? = nil) async {
        let cancelers = activeCancelers.removeValue(forKey: syncKey) ?? [:]
        for cb in cancelers.values { cb() }
        if let channel {
            active.removeValue(forKey: "\(syncKey):\(channel)")
        } else {
            active.removeValue(forKey: "\(syncKey):lan")
            active.removeValue(forKey: "\(syncKey):hub")
        }
        await onProgress?(currentSnapshots())
    }

    private func registerCanceler(syncKey: String, id: UUID, canceler: @escaping @Sendable () -> Void) {
        activeCancelers[syncKey, default: [:]][id] = canceler
    }

    private func unregisterCanceler(syncKey: String, id: UUID) {
        activeCancelers[syncKey]?.removeValue(forKey: id)
        if activeCancelers[syncKey]?.isEmpty == true {
            activeCancelers.removeValue(forKey: syncKey)
        }
    }

    private func runCancellable<T: Sendable>(
        syncKey: String,
        track: Bool,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard track else { return try await operation() }
        let task = Task(priority: .userInitiated) { try await operation() }
        let tokenId = UUID()
        registerCanceler(syncKey: syncKey, id: tokenId) { task.cancel() }
        defer { unregisterCanceler(syncKey: syncKey, id: tokenId) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func publish(_ snapshot: ActiveTransferSnapshot) async {
        active["\(snapshot.syncKey):\(snapshot.channel)"] = snapshot
        await onProgress?(currentSnapshots())
    }

    private func clearActive(syncKey: String, channel: String) async {
        active.removeValue(forKey: "\(syncKey):\(channel)")
        await onProgress?(currentSnapshots())
    }

    /// 对端开始拉取分块时调用：若检测到重头拉取 chunk 0 且已有旧账，立即清零重新计时，避免取消后重下进度错位。
    public func beginLanChunkServe(blob: StoredSyncBlob, chunkIndex: Int) async {
        guard !blob.optional else { return }
        let key = blob.syncKey
        let now = Date()
        if chunkIndex == 0, let existing = lanServeTrackers[key], existing.servedBytes > 0 {
            existing.cleanupTask?.cancel()
            lanServeTrackers[key] = LanServeTracker(
                servedChunks: [], servedBytes: 0, startedAt: now, lastPublishAt: .distantPast,
                lastActivityAt: now, idleTimeoutSeconds: 4.0, cleanupTask: nil
            )
        } else if lanServeTrackers[key] == nil {
            lanServeTrackers[key] = LanServeTracker(
                servedChunks: [], servedBytes: 0, startedAt: now, lastPublishAt: .distantPast,
                lastActivityAt: now, idleTimeoutSeconds: 4.0, cleanupTask: nil
            )
        }
    }

    /// LAN 服务端流式推进发送进度（120ms 节流，每文件仅启动 1 个看门狗循环避免按 64 KiB 重复重建定时器）。
    public func recordLanBytesWritten(blob: StoredSyncBlob, chunkIndex: Int, plainDelta: Int64, chunkFinished: Bool) async {
        guard !blob.optional else { return }
        let now = Date()
        let key = blob.syncKey
        var tracker = lanServeTrackers[key] ?? LanServeTracker(
            servedChunks: [], servedBytes: 0, startedAt: now, lastPublishAt: .distantPast,
            lastActivityAt: now, idleTimeoutSeconds: 4.0, cleanupTask: nil
        )
        if plainDelta > 0 {
            tracker.servedBytes = min(blob.plaintextBytes, tracker.servedBytes + plainDelta)
        }
        if chunkFinished {
            tracker.servedChunks.insert(chunkIndex)
        }
        let isDone = tracker.servedChunks.count >= blob.chunkCount || tracker.servedBytes >= blob.plaintextBytes
        tracker.lastActivityAt = now
        tracker.idleTimeoutSeconds = isDone ? 1.2 : 4.0
        let shouldPublish = isDone || chunkFinished || now.timeIntervalSince(tracker.lastPublishAt) >= 0.12
        if shouldPublish {
            tracker.lastPublishAt = now
            let elapsed = max(0.05, now.timeIntervalSince(tracker.startedAt))
            let bps = Double(tracker.servedBytes) / elapsed
            let title = blob.fileName ?? (blob.role == "image" ? "图片" : "文件")
            await publish(.init(
                syncKey: key, channel: "lan", direction: "upload", title: title,
                completedBytes: tracker.servedBytes, totalBytes: blob.plaintextBytes,
                bytesPerSecond: bps, state: "running", lastError: nil
            ))
        }
        // 正常由对端 POST /lan/v3/acks(complete) 立即收尾，单看门狗循环仅在静默超时后兜底清理
        if tracker.cleanupTask == nil {
            tracker.cleanupTask = Task { [weak self] in
                await self?.runLanServeWatchdog(syncKey: key)
            }
        }
        lanServeTrackers[key] = tracker
    }

    private func runLanServeWatchdog(syncKey: String) async {
        while !Task.isCancelled {
            guard let tracker = lanServeTrackers[syncKey] else { return }
            let remaining = tracker.idleTimeoutSeconds - Date().timeIntervalSince(tracker.lastActivityAt)
            if remaining <= 0 {
                await finishLanServeTracker(syncKey: syncKey)
                return
            }
            let sleepMs = max(100, Int64((remaining * 1000.0).rounded(.up)))
            try? await Task.sleep(for: .milliseconds(sleepMs))
        }
    }

    /// 收到对端 complete ACK 后立刻收起发送进度条，与对端亮绿标精确同步。
    public func completeLanServe(syncKey: String) async {
        lanServeTrackers[syncKey]?.cleanupTask?.cancel()
        await finishLanServeTracker(syncKey: syncKey)
    }

    private func finishLanServeTracker(syncKey: String) async {
        lanServeTrackers.removeValue(forKey: syncKey)
        if active["\(syncKey):lan"]?.direction == "upload" {
            await clearActive(syncKey: syncKey, channel: "lan")
        }
    }

    public static func shouldCompressBlob(fileName: String?, isZip: Bool) -> Bool {
        if isZip { return false }
        guard let ext = fileName.map({ URL(fileURLWithPath: $0).pathExtension.lowercased() }), !ext.isEmpty else {
            return true
        }
        return !incompressibleExts.contains(ext)
    }

    // MARK: - 准备本地 Blob（图片 / 单文件 / 多文件目录单 ZIP + 每块明文 SHA-256）

    private func scanFileChunks(fileURL: URL) throws -> (plainSHA: String, chunkHashes: [String], totalBytes: Int64, chunkSize: Int, chunkCount: Int) {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let chunkSize = ProtocolV3.blobChunkBytes
        let chunkCount = max(1, Int((totalBytes + Int64(chunkSize) - 1) / Int64(chunkSize)))

        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        var wholeHasher = SHA256()
        var chunkHashes: [String] = []
        chunkHashes.reserveCapacity(chunkCount)

        for idx in 0..<chunkCount {
            let chunk = try fh.read(upToCount: chunkSize) ?? Data()
            wholeHasher.update(data: chunk)
            chunkHashes.append(SyncCrypto.sha256Hex(chunk))
            if idx == 0 && totalBytes == 0 { break }
        }
        let plainSHA = SyncCrypto.hex(Data(wholeHasher.finalize()))
        return (plainSHA, chunkHashes, totalBytes, chunkSize, chunkCount)
    }

    public func prepareLocalFileBlob(
        syncKey: String,
        fileURL: URL,
        role: String,
        optional: Bool,
        isZip: Bool,
        fileName: String?,
        keys: DerivedKeys
    ) throws -> StoredSyncBlob {
        let scan = try scanFileChunks(fileURL: fileURL)
        let blobId = try SyncCrypto.blobId(plaintextSHA256Hex: scan.plainSHA, blobIdKey: keys.blobIdKey)
        return StoredSyncBlob(
            syncKey: syncKey, blobId: blobId, role: role, optional: optional,
            plaintextSHA256: scan.plainSHA, chunkHashes: scan.chunkHashes,
            plaintextBytes: scan.totalBytes, ciphertextBytes: scan.totalBytes + Int64(scan.chunkCount * 30),
            chunkSize: scan.chunkSize, chunkCount: scan.chunkCount, isZip: isZip,
            fileName: fileName ?? fileURL.lastPathComponent,
            localPath: fileURL.path, cloudAvailable: false, localAvailable: true
        )
    }

    /// 后台两阶段定型文件/目录：单文件一次扫描同时产出整文件与分块 SHA-256；多文件/目录打包单 ZIP 后定型。
    public func finalizeFilesItem(item: ClipboardItem, keys: DerivedKeys) throws -> String {
        let entries = item.verifiedFileEntries
        guard !entries.isEmpty else { throw ProtocolV3Error.invalidRecord("empty_files") }
        let existingURLs = entries.filter(\.exists).map { URL(fileURLWithPath: $0.path) }
        guard !existingURLs.isEmpty else { throw ProtocolV3Error.invalidRecord("files_missing") }

        let singleRegularFile = existingURLs.count == 1 && !entries[0].isDir
        let treeHash: String
        let finalSyncKey: String
        let blob: StoredSyncBlob

        if singleRegularFile {
            // 单文件一次顺序扫盘同时算出整文件 SHA-256 与每块明文 SHA-256，消除 2 遍全盘读取
            let url = existingURLs[0]
            let scan = try scanFileChunks(fileURL: url)
            treeHash = scan.plainSHA
            finalSyncKey = SyncCrypto.filesSyncKey(contentHash: treeHash)
            let blobId = try SyncCrypto.blobId(plaintextSHA256Hex: scan.plainSHA, blobIdKey: keys.blobIdKey)
            blob = StoredSyncBlob(
                syncKey: finalSyncKey, blobId: blobId, role: "file", optional: false,
                plaintextSHA256: scan.plainSHA, chunkHashes: scan.chunkHashes,
                plaintextBytes: scan.totalBytes, ciphertextBytes: scan.totalBytes + Int64(scan.chunkCount * 30),
                chunkSize: scan.chunkSize, chunkCount: scan.chunkCount, isZip: false,
                fileName: url.lastPathComponent, localPath: url.path,
                cloudAvailable: false, localAvailable: true
            )
        } else {
            // 枚举规范化条目树计算 tree_sha256
            var manifestEntries: [(isDir: Bool, relPath: String, fileSHA256: String)] = []
            for url in existingURLs {
                var isDirObj: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirObj) else { continue }
                let rootName = url.lastPathComponent
                if isDirObj.boolValue {
                    manifestEntries.append((true, rootName, ""))
                    let basePath = url.standardizedFileURL.resolvingSymlinksInPath().path
                    let basePrefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
                    if let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
                        for case let child as URL in en {
                            let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                            if vals?.isSymbolicLink == true { continue }
                            let childPath = child.standardizedFileURL.resolvingSymlinksInPath().path
                            guard childPath.hasPrefix(basePrefix) else { continue }
                            let rel = String(childPath.dropFirst(basePrefix.count))
                            guard !rel.isEmpty else { continue }
                            let fullRel = "\(rootName)/\(rel)"
                            if vals?.isDirectory == true {
                                manifestEntries.append((true, fullRel, ""))
                            } else {
                                let h = try sha256File(child)
                                manifestEntries.append((false, fullRel, h))
                            }
                        }
                    }
                } else {
                    manifestEntries.append((false, rootName, try sha256File(url)))
                }
            }
            treeHash = SyncCrypto.filesTreeContentHash(entries: manifestEntries)
            let zipURL = db.dataDir.appendingPathComponent("files/zips/\(treeHash).zip")
            if !FileManager.default.fileExists(atPath: zipURL.path) {
                _ = try StreamingZIP.createSnapshot(
                    from: existingURLs,
                    destination: zipURL,
                    quotaBytes: 20 * 1024 * 1024 * 1024
                )
            }
            finalSyncKey = SyncCrypto.filesSyncKey(contentHash: treeHash)
            let displayName = existingURLs.count == 1 ? "\(existingURLs[0].lastPathComponent).zip" : "\(existingURLs[0].lastPathComponent) 等\(existingURLs.count)项.zip"
            blob = try prepareLocalFileBlob(
                syncKey: finalSyncKey, fileURL: zipURL, role: "file",
                optional: false, isZip: true, fileName: displayName, keys: keys
            )
        }
        return try db.finalizeDraftFilesItem(
            draftSyncKey: item.syncKey, finalSyncKey: finalSyncKey,
            contentHash: treeHash, totalBytes: blob.plaintextBytes,
            blob: blob, keys: keys
        )
    }

    // MARK: - 零副本按块加密读取（nonisolated 支持 4 路真并发供块，不阻塞 Actor / MainActor）

    public nonisolated func readEncryptedChunk(blob: StoredSyncBlob, index: Int, keys: DerivedKeys) throws -> (ciphertext: Data, sha256Hex: String) {
        guard let path = blob.localPath, FileManager.default.fileExists(atPath: path) else {
            throw ProtocolV3Error.invalidRecord("local_blob_missing")
        }
        guard index >= 0 && index < blob.chunkCount else {
            throw ProtocolV3Error.invalidRecord("chunk_index_oob")
        }
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? fh.close() }
        let offset = UInt64(index) * UInt64(blob.chunkSize)
        try fh.seek(toOffset: offset)
        let plain = try fh.read(upToCount: blob.chunkSize) ?? Data()

        // 防脏块毒丸：读出块明文 SHA-256 必须匹配准备阶段记录的摘要
        if index < blob.chunkHashes.count {
            let actualHash = SyncCrypto.sha256Hex(plain)
            guard actualHash == blob.chunkHashes[index] else {
                db.markBlobBlocked(syncKey: blob.syncKey, blobId: blob.blobId, reason: "源文件在同步期间已被修改")
                throw ProtocolV3Error.protocolFailure(code: "source_modified", message: "源文件在同步期间已被修改，已中止上传以防损坏")
            }
        }

        let nonce = try SyncCrypto.deterministicChunkNonce(
            encKey: keys.encKey, blobIdHex: blob.blobId,
            spaceId: keys.spaceId, keyEpoch: keys.keyEpoch,
            chunkIndex: index, chunkCount: blob.chunkCount
        )
        let allowZstd = Self.shouldCompressBlob(fileName: blob.fileName, isZip: blob.isZip)
        let cipher = try SyncCrypto.sealEnvelopeAutoCompress(
            plaintext: plain, encKey: keys.encKey,
            allowCompress: allowZstd, nonceData: nonce,
            aadBuilder: { flags in
                SyncCrypto.blobChunkAAD(
                    spaceId: keys.spaceId, keyEpoch: keys.keyEpoch,
                    blobId: blob.blobId, chunkIndex: index, chunkCount: blob.chunkCount, flags: flags
                )
            }
        )
        return (cipher, SyncCrypto.sha256Hex(cipher))
    }

    // MARK: - Hub 上传（秒传检测 + 2 路并发流式直传 + 409 重试）

    @discardableResult
    public func uploadBlobToHub(work: PendingBlobWork, hub: HubClient, keys: DerivedKeys) async throws -> Int64 {
        let blob = work.blob
        let title = blob.fileName ?? (blob.role == "image" ? "图片" : "文件")
        await publish(.init(syncKey: blob.syncKey, channel: "hub", direction: "upload", title: title, completedBytes: 0, totalBytes: blob.plaintextBytes, state: "running", lastError: nil))

        do {
            // 1. 批量秒传检测 / HEAD 断点查询
            let avail = try await hub.checkBlobs([blob.blobId])
            if avail.contains(blob.blobId) {
                db.markBlobCloudAvailable(syncKey: blob.syncKey, blobId: blob.blobId, available: true)
                await clearActive(syncKey: blob.syncKey, channel: "hub")
                return 0
            }

            let head = try await hub.headBlob(blob.blobId)
            if head.exists && head.frozen {
                db.markBlobCloudAvailable(syncKey: blob.syncKey, blobId: blob.blobId, available: true)
                await clearActive(syncKey: blob.syncKey, channel: "hub")
                return 0
            }

            let uploadedInitially = head.uploadedRanges
            // 真 2 路并发按块流式读取加密并上传，受单条目可取消句柄包裹，绝不波及队列其它条目
            let maxConcurrency = 2
            let uploadResult = try await runCancellable(syncKey: blob.syncKey, track: !blob.optional) { [self] in
                var manifest = [(index: Int, length: Int, sha256: String)]()
                manifest.reserveCapacity(blob.chunkCount)
                var totalCipherBytes: Int64 = 0
                var completedPlain: Int64 = min(blob.plaintextBytes, Int64(uploadedInitially.count) * Int64(blob.chunkSize))
                let transferStartedAt = Date()
                var transferredThisRun: Int64 = 0
                var alreadyFrozen = false

                try await withThrowingTaskGroup(of: (index: Int, length: Int, sha256: String, uploadedBytes: Int64, frozen: Bool).self) { group in
                    var nextIdx = 0
                    var inFlight = 0

                    func enqueueOne() {
                        let idx = nextIdx
                        nextIdx += 1
                        inFlight += 1
                        let skipUpload = uploadedInitially.contains(idx)
                        group.addTask(priority: .userInitiated) { [self] in
                            try Task.checkCancellation()
                            let (cipher, sha) = try self.readEncryptedChunk(blob: blob, index: idx, keys: keys)
                            if skipUpload {
                                return (idx, cipher.count, sha, 0, false)
                            }
                            var attempts = 0
                            while true {
                                try Task.checkCancellation()
                                do {
                                    try await hub.putBlobChunk(blobId: blob.blobId, index: idx, chunkCount: blob.chunkCount, ciphertext: cipher, sha256Hex: sha)
                                    let chunkPlain = min(Int64(blob.chunkSize), max(0, blob.plaintextBytes - Int64(idx) * Int64(blob.chunkSize)))
                                    return (idx, cipher.count, sha, chunkPlain, false)
                                } catch HubClientError.http(409, "blob_frozen") {
                                    return (idx, cipher.count, sha, 0, true)
                                } catch HubClientError.http(409, "chunk_conflict") where attempts < 2 {
                                    attempts += 1
                                    try await Task.sleep(for: .milliseconds(300 * attempts))
                                    let rehead = try await hub.headBlob(blob.blobId)
                                    if rehead.frozen {
                                        return (idx, cipher.count, sha, 0, true)
                                    }
                                }
                            }
                        }
                    }

                    while nextIdx < blob.chunkCount && inFlight < maxConcurrency {
                        enqueueOne()
                    }
                    while let done = try await group.next() {
                        inFlight -= 1
                        if done.frozen {
                            alreadyFrozen = true
                            group.cancelAll()
                            break
                        }
                        manifest.append((done.index, done.length, done.sha256))
                        totalCipherBytes += Int64(done.length)
                        if done.uploadedBytes > 0 {
                            completedPlain = min(blob.plaintextBytes, completedPlain + done.uploadedBytes)
                            transferredThisRun += done.uploadedBytes
                            let bps = Double(transferredThisRun) / max(0.05, Date().timeIntervalSince(transferStartedAt))
                            await self.publish(.init(syncKey: blob.syncKey, channel: "hub", direction: "upload", title: title, completedBytes: completedPlain, totalBytes: blob.plaintextBytes, bytesPerSecond: bps, state: "running", lastError: nil))
                        }
                        if nextIdx < blob.chunkCount {
                            enqueueOne()
                        }
                    }
                }
                manifest.sort { $0.index < $1.index }
                return (alreadyFrozen: alreadyFrozen, manifest: manifest, totalCipherBytes: totalCipherBytes)
            }

            if uploadResult.alreadyFrozen {
                db.markBlobCloudAvailable(syncKey: blob.syncKey, blobId: blob.blobId, available: true)
                await clearActive(syncKey: blob.syncKey, channel: "hub")
                return 0
            }

            let latestSeq = try await hub.completeBlob(blobId: blob.blobId, chunkCount: blob.chunkCount, chunks: uploadResult.manifest, ciphertextTotal: uploadResult.totalCipherBytes)
            db.markBlobCloudAvailable(syncKey: blob.syncKey, blobId: blob.blobId, available: true)
            await clearActive(syncKey: blob.syncKey, channel: "hub")
            return latestSeq
        } catch {
            await clearActive(syncKey: blob.syncKey, channel: "hub")
            throw error
        }
    }

    // MARK: - 下载（LAN 优先，失败回退 Hub，遇 404 立即原子降级）

    public func downloadBlob(
        blob: StoredSyncBlob,
        keys: DerivedKeys,
        lanPeer: (deviceId: String, endpoint: NWEndpoint, spkiPin: String, localDeviceId: String, client: LANHTTPClient)?,
        hub: HubClient?,
        onlinePeerIds: Set<String> = []
    ) async throws -> (usedPeerId: String?, newlyReadyItem: ClipboardItem?) {
        let title = blob.fileName ?? (blob.role == "image" ? "图片" : "文件")
        let channel = lanPeer != nil ? "lan" : "hub"
        if !blob.optional {
            await publish(.init(syncKey: blob.syncKey, channel: channel, direction: "download", title: title, completedBytes: 0, totalBytes: blob.plaintextBytes, state: "running", lastError: nil))
        }

        let tempFile = db.dataDir.appendingPathComponent("files/.dl-\(blob.blobId)-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        do {
            // 真 4 路（LAN）/ 2 路（Hub）并发分块下载 + 严格按块序顺序落盘并边写边算整文件 SHA-256（零二次全盘重读与多余 fsync），支持毫秒级单条目取消
            let dlResult = try await runCancellable(syncKey: blob.syncKey, track: !blob.optional) { [self, db] in
                let fd = Darwin.open(tempFile.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
                guard fd >= 0 else {
                    throw ProtocolV3Error.invalidRecord("temp_file_open_failed")
                }
                defer { Darwin.close(fd) }

                var receivedBytes: Int64 = 0
                var writtenTotal: Int64 = 0
                var usedPeerId: String? = nil
                var fullHasher = SHA256()
                var pendingChunks: [Int: Data] = [:]
                var nextWriteIdx = 0
                let dlStartedAt = Date()
                let maxConcurrency = lanPeer != nil ? 4 : 2

                try await withThrowingTaskGroup(of: (index: Int, plain: Data, peerId: String?).self) { group in
                    var nextIdx = 0
                    var inFlight = 0

                    func enqueueOne() {
                        let idx = nextIdx
                        nextIdx += 1
                        inFlight += 1
                        group.addTask(priority: .userInitiated) { [db] in
                            try Task.checkCancellation()
                            let cipher: Data
                            var chunkPeerId: String? = nil
                            if let peer = lanPeer {
                                let path = "/lan/v3/blobs/\(blob.blobId)/chunks/\(idx)"
                                let ts = String(Int(Date().timeIntervalSince1970))
                                let sig = SyncCrypto.lanHmacSignature(
                                    method: "GET", pathAndQuery: path, timestamp: ts,
                                    deviceId: peer.localDeviceId, spaceId: keys.spaceId,
                                    keyEpoch: keys.keyEpoch, lanAuthKey: keys.lanAuthKey
                                )
                                let resp = try await peer.client.send(
                                    endpoint: peer.endpoint, peerId: peer.deviceId, pinnedSPKI: peer.spkiPin,
                                    method: .GET, pathAndQuery: path,
                                    headers: [
                                        ("X-Device-Id", peer.localDeviceId),
                                        ("X-Space-Id", keys.spaceId),
                                        ("X-Key-Epoch", "\(keys.keyEpoch)"),
                                        ("X-Timestamp", ts),
                                        ("X-Lan-Signature", sig)
                                    ],
                                    timeoutSeconds: 30
                                )
                                if resp.status == .notFound {
                                    db.handleBlob404(
                                        syncKey: blob.syncKey, blobId: blob.blobId,
                                        sourceTargetId: "peer:\(peer.deviceId)",
                                        isOptional: blob.optional, onlinePeerIds: onlinePeerIds
                                    )
                                    throw HubClientError.http(404, "blob_not_found")
                                }
                                guard resp.status == .ok else { throw HubClientError.http(Int(resp.status.code), "lan_chunk_failed") }
                                cipher = resp.body
                                chunkPeerId = peer.deviceId
                            } else if let hub {
                                do {
                                    let (data, _) = try await hub.getBlobChunk(blobId: blob.blobId, index: idx)
                                    cipher = data
                                } catch HubClientError.http(404, _) {
                                    db.handleBlob404(
                                        syncKey: blob.syncKey, blobId: blob.blobId,
                                        sourceTargetId: "hub",
                                        isOptional: blob.optional, onlinePeerIds: onlinePeerIds
                                    )
                                    throw HubClientError.http(404, "blob_not_found")
                                }
                            } else {
                                throw HubClientError.disconnected
                            }

                            let (plain, flags) = try SyncCrypto.openEnvelope(
                                envelope: cipher, encKey: keys.encKey,
                                maximumPlaintextBytes: ProtocolV3.blobChunkBytes,
                                aadBuilder: { flags in
                                    SyncCrypto.blobChunkAAD(
                                        spaceId: keys.spaceId, keyEpoch: keys.keyEpoch,
                                        blobId: blob.blobId, chunkIndex: idx, chunkCount: blob.chunkCount, flags: flags
                                    )
                                }
                            )
                            if blob.isZip && flags != 0 {
                                throw ProtocolV3Error.invalidRecord("zip_outer_must_not_be_zstd")
                            }
                            return (idx, plain, chunkPeerId)
                        }
                    }

                    while nextIdx < blob.chunkCount && inFlight < maxConcurrency {
                        enqueueOne()
                    }
                    while let done = try await group.next() {
                        inFlight -= 1
                        if usedPeerId == nil { usedPeerId = done.peerId }
                        receivedBytes += Int64(done.plain.count)
                        pendingChunks[done.index] = done.plain
                        while let ordered = pendingChunks.removeValue(forKey: nextWriteIdx) {
                            try Self.writeAll(fd: fd, data: ordered)
                            fullHasher.update(data: ordered)
                            writtenTotal += Int64(ordered.count)
                            nextWriteIdx += 1
                        }
                        if !blob.optional {
                            let bps = Double(receivedBytes) / max(0.05, Date().timeIntervalSince(dlStartedAt))
                            await self.publish(.init(syncKey: blob.syncKey, channel: channel, direction: "download", title: title, completedBytes: receivedBytes, totalBytes: blob.plaintextBytes, bytesPerSecond: bps, state: "running", lastError: nil))
                        }
                        if nextIdx < blob.chunkCount {
                            enqueueOne()
                        }
                    }
                }
                guard writtenTotal == blob.plaintextBytes && pendingChunks.isEmpty else {
                    throw ProtocolV3Error.protocolFailure(code: "blob_size_mismatch", message: "下载文件大小不匹配")
                }
                let actualSHA = SyncCrypto.hex(Data(fullHasher.finalize()))
                return (actualSHA: actualSHA, usedPeerId: usedPeerId)
            }

            let actualSHA = dlResult.actualSHA
            let usedPeerId = dlResult.usedPeerId
            guard actualSHA == blob.plaintextSHA256 else {
                throw ProtocolV3Error.protocolFailure(code: "plaintext_sha256_mismatch", message: "下载文件完整性校验失败")
            }

            // 按角色原子发布（ZIP 保留 archive.zip 为 local_path，解压至同级 extracted/）
            let publishedPath: String
            var contentOverride: String? = nil
            var fileTypesOverride: String? = nil
            var thumbnailFile: String? = nil
            var width: Int? = nil
            var height: Int? = nil

            if blob.role == "source_icon" {
                let dest = db.dataDir.appendingPathComponent("app-icons/\(actualSHA).png")
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.moveItem(at: tempFile, to: dest)
                }
                publishedPath = dest.path
            } else if blob.role == "image" {
                let rel = "images/\(actualSHA).png"
                let dest = db.dataDir.appendingPathComponent(rel)
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.moveItem(at: tempFile, to: dest)
                }
                publishedPath = dest.path
                contentOverride = rel
                if let imgData = try? Data(contentsOf: dest),
                   let thumb = ClipboardEngine.makeThumbnail(
                    imageData: imgData,
                    sourceRevision: SyncCrypto.uuidV7(),
                    dataDirectory: db.dataDir
                   ) {
                    width = thumb.width > 0 ? thumb.width : nil
                    height = thumb.height > 0 ? thumb.height : nil
                    thumbnailFile = thumb.relativePath
                }
            } else if blob.isZip {
                let receivedDir = db.dataDir.appendingPathComponent("files/received/\(blob.syncKey)", isDirectory: true)
                try FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
                let archiveURL = receivedDir.appendingPathComponent("archive.zip")
                if FileManager.default.fileExists(atPath: archiveURL.path) {
                    try? FileManager.default.removeItem(at: archiveURL)
                }
                try FileManager.default.moveItem(at: tempFile, to: archiveURL)
                let extractDir = receivedDir.appendingPathComponent("extracted", isDirectory: true)
                if FileManager.default.fileExists(atPath: extractDir.path) {
                    try? FileManager.default.removeItem(at: extractDir)
                }
                _ = try StreamingZIP.extractSnapshot(
                    archive: archiveURL,
                    destination: extractDir,
                    quotaBytes: 20 * 1024 * 1024 * 1024
                )
                let topLevel = (try? FileManager.default.contentsOfDirectory(
                    at: extractDir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: []
                ))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
                let paths = topLevel.map(\.path)
                let types = topLevel.map { url -> String in
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    return isDir.boolValue ? "d" : "f"
                }
                publishedPath = archiveURL.path
                contentOverride = (try? String(data: JSONEncoder().encode(paths), encoding: .utf8)) ?? "[]"
                fileTypesOverride = types.joined(separator: ",")
            } else {
                let folder = db.dataDir.appendingPathComponent("files/received/\(blob.syncKey)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let safeName = URL(fileURLWithPath: blob.fileName ?? "file-\(blob.blobId.prefix(8))").lastPathComponent
                let dest = folder.appendingPathComponent(safeName)
                if FileManager.default.fileExists(atPath: dest.path) { try? FileManager.default.removeItem(at: dest) }
                try FileManager.default.moveItem(at: tempFile, to: dest)
                publishedPath = dest.path
                contentOverride = (try? String(data: JSONEncoder().encode([dest.path]), encoding: .utf8)) ?? "[]"
                fileTypesOverride = "f"
            }

            let readyItem = db.markBlobLocalReady(
                syncKey: blob.syncKey, blobId: blob.blobId,
                localPath: publishedPath, isOptional: blob.optional,
                contentOverride: contentOverride, fileTypesOverride: fileTypesOverride,
                thumbnailFile: thumbnailFile, width: width, height: height,
                sourcePeerId: usedPeerId
            )
            if !blob.optional { await clearActive(syncKey: blob.syncKey, channel: channel) }
            return (usedPeerId, readyItem)
        } catch {
            if !blob.optional { await clearActive(syncKey: blob.syncKey, channel: channel) }
            throw error
        }
    }

    private nonisolated static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ProtocolV3Error.invalidRecord("write_failed_\(errno)")
                }
                if n == 0 {
                    throw ProtocolV3Error.invalidRecord("write_zero")
                }
                written += n
            }
        }
    }

    private func sha256File(_ url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return SyncCrypto.hex(Data(hasher.finalize()))
    }
}
