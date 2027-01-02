import CryptoKit
import Darwin
import Foundation
import Network

/// 0.5s 滑动窗口实时速率计（零性能开销，消除从 t=0 全程平均导致的两端偏差与迟钝响应）。
private struct SlidingSpeedMeter {
    private let windowSeconds: TimeInterval
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    private var firstByteTime: TimeInterval?

    init(windowSeconds: TimeInterval = 0.5) {
        self.windowSeconds = windowSeconds
    }

    mutating func sample(now: TimeInterval, totalBytes: Int64) -> Double {
        if firstByteTime == nil {
            firstByteTime = now
            samples.append((now, 0))
        }
        if let last = samples.last, now - last.time < 0.04 {
            samples[samples.count - 1] = (now, totalBytes)
        } else {
            samples.append((now, totalBytes))
        }
        while samples.count >= 2 && now - samples[1].time >= windowSeconds {
            samples.removeFirst()
        }
        guard let anchor = samples.first else { return 0 }
        let dt = now - anchor.time
        guard dt >= 0.05 else { return 0 }
        let delta = max(0, totalBytes - anchor.bytes)
        return Double(delta) / dt
    }
}

/// 锁保护的统一传输进度与速率计量器（单层 120ms 节流 + 0.5s 滑动窗口，供 Hub 上传 / LAN 与 Hub 下载共用）。
private final class TransferProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var streamedBytes: Int64 = 0
    private var lastPublishUptime: TimeInterval = 0
    private var speed = SlidingSpeedMeter(windowSeconds: 0.5)
    private let initialBytes: Int64
    private let totalBytes: Int64

    init(initialBytes: Int64, totalBytes: Int64) {
        self.initialBytes = initialBytes
        self.totalBytes = totalBytes
    }

    func add(_ delta: Int64, force: Bool = false) -> (completed: Int64, bps: Double)? {
        guard delta > 0 || force else { return nil }
        return lock.withLock {
            if delta > 0 { streamedBytes += delta }
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastPublishUptime >= 0.12 else { return nil }
            lastPublishUptime = now
            let bps = speed.sample(now: now, totalBytes: streamedBytes)
            return (min(totalBytes, initialBytes + streamedBytes), bps)
        }
    }

    func snapshot() -> (completed: Int64, bps: Double) {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            let bps = speed.sample(now: now, totalBytes: streamedBytes)
            return (min(totalBytes, initialBytes + streamedBytes), bps)
        }
    }
}

/// Protocol Suite v3 零副本流式分块 Blob 引擎：
/// - 准备阶段逐 4 MiB 块计算明文 SHA-256（防流式直传脏块毒丸）；
/// - 使用确定性 Chunk Nonce，按块 FileHandle.seek 零密文副本直传（Hub 4 路 / LAN 4 路）；
/// - 跳过已压缩后缀与 is_zip=true 的 Zstd 压缩；
/// - 上传前调用 POST /v3/blobs/check 秒传去重，遇 409 chunk_conflict 自动退避重查 HEAD。
actor BlobTransferService {
    private static let incompressibleExts: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif",
        "mp4", "mov", "mkv", "avi", "mp3", "aac", "m4a", "flac", "ogg",
        "zip", "gz", "bz2", "xz", "7z", "rar", "zst", "apk", "ipa", "dmg", "pkg", "pdf"
    ]

    private final class LanServeTracker: @unchecked Sendable {
        var startedChunks: Set<Int> = []
        var servedChunks: Set<Int> = []
        var servedBytes: Int64 = 0
        var speed = SlidingSpeedMeter(windowSeconds: 0.5)
        var lastPublishUptime: TimeInterval = 0
        var lastActivityUptime: TimeInterval
        var idleTimeoutSeconds: TimeInterval = 4.0
        var cleanupTask: Task<Void, Never>?

        init(now: TimeInterval, firstChunk: Int) {
            self.startedChunks = [firstChunk]
            self.lastActivityUptime = now
        }
    }

    private let db: Database
    private var active: [String: TransferTask] = [:]
    private var activeCancelers: [String: [UUID: @Sendable () -> Void]] = [:]
    private let lanServeLock = NSLock()
    private nonisolated(unsafe) var lanServeTrackers: [String: LanServeTracker] = [:]
    private var onProgress: (@Sendable ([TransferTask]) async -> Void)?

    init(database: Database) {
        self.db = database
    }

    func setProgressHandler(_ handler: @escaping @Sendable ([TransferTask]) async -> Void) {
        onProgress = handler
    }

    func currentSnapshots() -> [TransferTask] {
        Array(active.values).sorted { $0.syncKey < $1.syncKey }
    }

    /// 按 syncKey 精确取消在途上传或下载，不影响其它条目队列，并立刻清空该条目活跃快照。
    func cancel(syncKey: String, channel: String? = nil) async {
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

    private func publish(_ snapshot: TransferTask) async {
        active[snapshot.id] = snapshot
        await onProgress?(currentSnapshots())
    }

    private func clearActive(syncKey: String, channel: String) async {
        active.removeValue(forKey: "\(syncKey):\(channel)")
        await onProgress?(currentSnapshots())
    }

    /// 对端开始拉取分块时调用：仅当 chunk 0 已被服务过或空闲超 1s（真正重头重下）才重置，避免 4 路并发乱序到达把进度清零。
    nonisolated func beginLanChunkServe(blob: StoredSyncBlob, chunkIndex: Int) {
        guard !blob.optional else { return }
        let key = blob.syncKey
        let now = ProcessInfo.processInfo.systemUptime
        lanServeLock.withLock {
            if let existing = lanServeTrackers[key] {
                let isGenuineRestart = chunkIndex == 0 && (existing.startedChunks.contains(0) || now - existing.lastActivityUptime >= 1.0)
                if isGenuineRestart {
                    existing.cleanupTask?.cancel()
                    lanServeTrackers[key] = LanServeTracker(now: now, firstChunk: chunkIndex)
                } else {
                    existing.startedChunks.insert(chunkIndex)
                    existing.lastActivityUptime = now
                }
            } else {
                lanServeTrackers[key] = LanServeTracker(now: now, firstChunk: chunkIndex)
            }
        }
    }

    /// LAN 服务端流式推进发送进度（无 Actor 排队，单层 120ms 节流 + 0.5s 滑动窗口实时测速）。
    nonisolated func recordLanBytesWritten(blob: StoredSyncBlob, chunkIndex: Int, plainDelta: Int64, chunkFinished: Bool) {
        guard !blob.optional else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let key = blob.syncKey
        let publishSnapshot: TransferTask? = lanServeLock.withLock {
            let tracker: LanServeTracker
            if let existing = lanServeTrackers[key] {
                tracker = existing
            } else {
                tracker = LanServeTracker(now: now, firstChunk: chunkIndex)
                lanServeTrackers[key] = tracker
            }
            if plainDelta > 0 {
                tracker.servedBytes = min(blob.plaintextBytes, tracker.servedBytes + plainDelta)
            }
            if chunkFinished {
                tracker.servedChunks.insert(chunkIndex)
            }
            let isDone = tracker.servedChunks.count >= blob.chunkCount || tracker.servedBytes >= blob.plaintextBytes
            tracker.lastActivityUptime = now
            tracker.idleTimeoutSeconds = isDone ? 1.2 : 4.0
            // 正常由对端 POST /lan/v3/acks(complete) 立即收尾，单看门狗循环仅在静默超时后兜底清理
            if tracker.cleanupTask == nil {
                tracker.cleanupTask = Task { [weak self] in
                    await self?.runLanServeWatchdog(syncKey: key, tracker: tracker)
                }
            }
            let shouldPublish = isDone || now - tracker.lastPublishUptime >= 0.12
            guard shouldPublish else { return nil }
            tracker.lastPublishUptime = now
            let bps = tracker.speed.sample(now: now, totalBytes: tracker.servedBytes)
            let title = blob.fileName ?? (blob.role == "image" ? "图片" : "文件")
            return TransferTask(
                syncKey: key, channel: "lan", direction: "upload", title: title,
                completedBytes: tracker.servedBytes, totalBytes: blob.plaintextBytes,
                bytesPerSecond: bps, state: "running", lastError: nil
            )
        }
        if let snapshot = publishSnapshot {
            Task { await self.publish(snapshot) }
        }
    }

    private func runLanServeWatchdog(syncKey: String, tracker: LanServeTracker) async {
        while !Task.isCancelled {
            let remaining: TimeInterval? = lanServeLock.withLock {
                guard let current = lanServeTrackers[syncKey], current === tracker else { return nil }
                return current.idleTimeoutSeconds - (ProcessInfo.processInfo.systemUptime - current.lastActivityUptime)
            }
            guard let remaining else { return }
            if remaining <= 0 {
                await finishLanServeTracker(syncKey: syncKey, expected: tracker)
                return
            }
            let sleepMs = max(100, Int64((remaining * 1000.0).rounded(.up)))
            try? await Task.sleep(for: .milliseconds(sleepMs))
        }
    }

    /// 收到对端 complete ACK 后立刻收起发送进度条，与对端亮绿标精确同步。
    func completeLanServe(syncKey: String) async {
        let removed = lanServeLock.withLock { lanServeTrackers.removeValue(forKey: syncKey) }
        removed?.cleanupTask?.cancel()
        if active["\(syncKey):lan"]?.direction == "upload" {
            await clearActive(syncKey: syncKey, channel: "lan")
        }
    }

    private func finishLanServeTracker(syncKey: String, expected: LanServeTracker) async {
        let removed = lanServeLock.withLock { () -> Bool in
            guard let current = lanServeTrackers[syncKey], current === expected else { return false }
            lanServeTrackers.removeValue(forKey: syncKey)
            return true
        }
        guard removed else { return }
        if active["\(syncKey):lan"]?.direction == "upload" {
            await clearActive(syncKey: syncKey, channel: "lan")
        }
    }

    static func shouldCompressBlob(fileName: String?, isZip: Bool) -> Bool {
        if isZip { return false }
        guard let ext = fileName.map({ URL(fileURLWithPath: $0).pathExtension.lowercased() }), !ext.isEmpty else {
            return true
        }
        return !incompressibleExts.contains(ext)
    }

    // MARK: - 准备本地 Blob（图片 / 单文件 / 多文件目录单 ZIP + 每块明文 SHA-256）

    private struct FileChunkScan {
        let plainSHA: String
        let chunkHashes: [String]
        let totalBytes: Int64
        let chunkSize: Int
        let chunkCount: Int
    }

    private func scanFileChunks(fileURL: URL) throws -> FileChunkScan {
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
        return FileChunkScan(
            plainSHA: SyncCrypto.hex(Data(wholeHasher.finalize())),
            chunkHashes: chunkHashes, totalBytes: totalBytes,
            chunkSize: chunkSize, chunkCount: chunkCount
        )
    }

    private func makeStoredBlob(
        syncKey: String, scan: FileChunkScan, role: String, optional: Bool,
        isZip: Bool, fileName: String, localPath: String, keys: DerivedKeys
    ) throws -> StoredSyncBlob {
        let blobId = try SyncCrypto.blobId(plaintextSHA256Hex: scan.plainSHA, blobIdKey: keys.blobIdKey)
        return StoredSyncBlob(
            syncKey: syncKey, blobId: blobId, role: role, optional: optional,
            plaintextSHA256: scan.plainSHA, chunkHashes: scan.chunkHashes,
            plaintextBytes: scan.totalBytes, ciphertextBytes: scan.totalBytes + Int64(scan.chunkCount * 30),
            chunkSize: scan.chunkSize, chunkCount: scan.chunkCount, isZip: isZip,
            fileName: fileName, localPath: localPath, cloudAvailable: false, localAvailable: true
        )
    }

    func prepareLocalFileBlob(
        syncKey: String,
        fileURL: URL,
        role: String,
        optional: Bool,
        isZip: Bool,
        fileName: String?,
        keys: DerivedKeys
    ) throws -> StoredSyncBlob {
        let scan = try scanFileChunks(fileURL: fileURL)
        return try makeStoredBlob(
            syncKey: syncKey, scan: scan, role: role, optional: optional,
            isZip: isZip, fileName: fileName ?? fileURL.lastPathComponent,
            localPath: fileURL.path, keys: keys
        )
    }

    /// 后台两阶段定型文件/目录：单文件一次扫描同时产出整文件与分块 SHA-256；多文件/目录打包单 ZIP 后定型。
    func finalizeFilesItem(item: ClipboardItem, keys: DerivedKeys) throws -> String {
        let entries = item.verifiedFileEntries
        guard !entries.isEmpty else { throw ProtocolV3Error.invalidRecord("empty_files") }
        let existingURLs = entries.filter(\.exists).map { URL(fileURLWithPath: $0.path) }
        guard !existingURLs.isEmpty else { throw ProtocolV3Error.invalidRecord("files_missing") }

        let singleRegularFile = existingURLs.count == 1 && !entries[0].isDir
        let treeHash: String
        let finalSyncKey: String
        let blob: StoredSyncBlob

        if singleRegularFile {
            let url = existingURLs[0]
            let scan = try scanFileChunks(fileURL: url)
            treeHash = scan.plainSHA
            finalSyncKey = SyncCrypto.filesSyncKey(contentHash: treeHash)
            blob = try makeStoredBlob(
                syncKey: finalSyncKey, scan: scan, role: "file", optional: false,
                isZip: false, fileName: url.lastPathComponent, localPath: url.path, keys: keys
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

    nonisolated func readEncryptedChunk(blob: StoredSyncBlob, index: Int, keys: DerivedKeys) throws -> (ciphertext: Data, sha256Hex: String) {
        guard Database.isLocalBlobReadable(blob), let path = blob.localPath else {
            db.markBlobsLocalUnavailable([(blob.syncKey, blob.blobId)])
            throw ProtocolV3Error.invalidRecord("local_blob_missing")
        }
        guard index >= 0 && index < blob.chunkCount else {
            throw ProtocolV3Error.invalidRecord("chunk_index_oob")
        }
        let fh: FileHandle
        do {
            fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        } catch {
            if !Database.isLocalBlobReadable(blob) {
                db.markBlobsLocalUnavailable([(blob.syncKey, blob.blobId)])
                throw ProtocolV3Error.invalidRecord("local_blob_missing")
            }
            throw error
        }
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

    private final class HighWaterGate: @unchecked Sendable {
        private let lock = NSLock()
        private var highWater: Int64 = 0
        private var attemptBytes: Int64 = 0
        private let emit: (@Sendable (Int64) -> Void)?
        init(_ emit: (@Sendable (Int64) -> Void)?) { self.emit = emit }
        func beginAttempt() { lock.withLock { attemptBytes = 0 } }
        func advance(_ delta: Int64) {
            guard delta > 0, let emit else { return }
            let extra = lock.withLock { () -> Int64 in
                attemptBytes += delta
                guard attemptBytes > highWater else { return 0 }
                let diff = attemptBytes - highWater
                highWater = attemptBytes
                return diff
            }
            if extra > 0 { emit(extra) }
        }
    }

    private nonisolated static func isTransientChunkError(_ error: Error) -> Bool {
        if error is CancellationError || error is ProtocolV3Error { return false }
        if case HubClientError.http(let code, let msg) = error {
            return code == 408 || code == 429 || code >= 500 || (code == 409 && msg == "chunk_conflict")
        }
        return error is URLError || error is NWError || error is HTTPStreamError
    }

    /// 单块瞬时网络/5xx/409 conflict 最多重试 2 次（300ms / 600ms），按块高水位防重试重复记账。
    private nonisolated static func withChunkRetry<T>(
        reportDelta: (@Sendable (Int64) -> Void)?,
        _ op: (@escaping @Sendable (Int64) -> Void) async throws -> T
    ) async throws -> T {
        let gate = HighWaterGate(reportDelta)
        for attempt in 0..<3 {
            try Task.checkCancellation()
            gate.beginAttempt()
            do {
                return try await op { @Sendable delta in gate.advance(delta) }
            } catch {
                if attempt == 2 || !isTransientChunkError(error) { throw error }
                try await Task.sleep(for: .milliseconds(300 * (attempt + 1)))
            }
        }
        preconditionFailure("unreachable")
    }

    // MARK: - Hub 上传（秒传检测 + 4 路并发流式直传 + 单块瞬断重试）

    @discardableResult
    func uploadBlobToHub(work: PendingBlobWork, hub: HubClient, keys: DerivedKeys) async throws -> Int64 {
        let blob = work.blob
        guard Database.isLocalBlobReadable(blob) else {
            db.markBlobsLocalUnavailable([(blob.syncKey, blob.blobId)])
            return 0
        }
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
            // 4 路并发按块流式读取加密并复用连接池上传，受单条目可取消句柄包裹，绝不波及队列其它条目
            let maxConcurrency = 4
            let uploadResult = try await runCancellable(syncKey: blob.syncKey, track: !blob.optional) { [self] in
                var manifest = [(index: Int, length: Int, sha256: String)]()
                manifest.reserveCapacity(blob.chunkCount)
                var totalCipherBytes: Int64 = 0
                let initialPlain: Int64 = min(blob.plaintextBytes, Int64(uploadedInitially.count) * Int64(blob.chunkSize))
                var alreadyFrozen = false
                let meter = TransferProgressMeter(initialBytes: initialPlain, totalBytes: blob.plaintextBytes)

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
                            do {
                                let reportUpload: @Sendable (Int64) -> Void = { [self] delta in
                                    if let snap = meter.add(delta) {
                                        let task = TransferTask(
                                            syncKey: blob.syncKey, channel: "hub", direction: "upload",
                                            title: title, completedBytes: snap.completed, totalBytes: blob.plaintextBytes,
                                            bytesPerSecond: snap.bps, state: "running", lastError: nil
                                        )
                                        Task { await self.publish(task) }
                                    }
                                }
                                try await Self.withChunkRetry(reportDelta: reportUpload) { onDelta in
                                    try await hub.putBlobChunk(
                                        blobId: blob.blobId, index: idx, chunkCount: blob.chunkCount,
                                        ciphertext: cipher, sha256Hex: sha,
                                        onBytesSent: onDelta
                                    )
                                }
                                let chunkPlain = min(Int64(blob.chunkSize), max(0, blob.plaintextBytes - Int64(idx) * Int64(blob.chunkSize)))
                                return (idx, cipher.count, sha, chunkPlain, false)
                            } catch HubClientError.http(409, "blob_frozen") {
                                return (idx, cipher.count, sha, 0, true)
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
                            let snap = meter.snapshot()
                            await self.publish(.init(syncKey: blob.syncKey, channel: "hub", direction: "upload", title: title, completedBytes: snap.completed, totalBytes: blob.plaintextBytes, bytesPerSecond: snap.bps, state: "running", lastError: nil))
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

    func downloadBlob(
        blob: StoredSyncBlob,
        keys: DerivedKeys,
        lanPeer: (deviceId: String, endpoint: NWEndpoint, spkiPin: String, localDeviceId: String, client: LANHTTPClient)?,
        hub: HubClient?,
        onlinePeerIds: Set<String> = [],
        externalDestination: URL? = nil
    ) async throws -> (usedPeerId: String?, newlyReadyItem: ClipboardItem?) {
        let title = blob.fileName ?? (blob.role == "image" ? "图片" : "文件")
        let channel = lanPeer != nil ? "lan" : "hub"
        if !blob.optional {
            await publish(.init(syncKey: blob.syncKey, channel: channel, direction: "download", title: title, completedBytes: 0, totalBytes: blob.plaintextBytes, state: "running", lastError: nil))
        }

        // 外置下载直接在目标同卷暂存，零占用应用内部 files/ 目录与配额，校验通过后原子落盘
        let tempDir: URL
        if let externalDestination {
            tempDir = blob.isZip ? externalDestination : externalDestination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } else {
            tempDir = db.dataDir.appendingPathComponent("files", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        }
        let tempFile = tempDir.appendingPathComponent(".purepaste-dl-\(blob.blobId.prefix(12))-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        do {
            // 真 4 路（LAN / Hub）并发流式分块下载 + 严格按块序顺序落盘并边写边算整文件 SHA-256，支持毫秒级单条目取消
            let dlResult = try await runCancellable(syncKey: blob.syncKey, track: !blob.optional) { [self] in
                try await self.downloadChunksToTempFile(
                    tempFile: tempFile,
                    blob: blob,
                    keys: keys,
                    lanPeer: lanPeer,
                    hub: hub,
                    onlinePeerIds: onlinePeerIds,
                    channel: channel,
                    title: title
                )
            }

            let actualSHA = dlResult.actualSHA
            let usedPeerId = dlResult.usedPeerId
            guard actualSHA == blob.plaintextSHA256 else {
                throw ProtocolV3Error.protocolFailure(code: "plaintext_sha256_mismatch", message: "下载文件完整性校验失败")
            }

            // 按角色原子发布（外置模式直写用户目录且不留内部副本；托管 ZIP 保留 archive.zip 为 local_path，解压至同级 extracted/）
            let publishedPath: String
            var contentOverride: String? = nil
            var fileTypesOverride: String? = nil
            var thumbnailFile: String? = nil
            var width: Int? = nil
            var height: Int? = nil
            var resolvedLocalState = "managed"
            var markLocalAvailable = true

            if let externalDestination, blob.role == "file" {
                let fm = FileManager.default
                resolvedLocalState = "external"
                if blob.isZip {
                    let stageDir = externalDestination.appendingPathComponent(".purepaste-extract-\(UUID().uuidString)", isDirectory: true)
                    defer { try? fm.removeItem(at: stageDir) }
                    _ = try StreamingZIP.extractSnapshot(
                        archive: tempFile,
                        destination: stageDir,
                        quotaBytes: 20 * 1024 * 1024 * 1024
                    )
                    let topLevel = (try? fm.contentsOfDirectory(
                        at: stageDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: []
                    ))?.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
                    var movedPaths: [String] = []
                    var movedTypes: [String] = []
                    for src in topLevel {
                        var isDir: ObjCBool = false
                        fm.fileExists(atPath: src.path, isDirectory: &isDir)
                        let target = Self.uniqueDestinationURL(in: externalDestination, name: src.lastPathComponent, fm: fm)
                        try fm.moveItem(at: src, to: target)
                        movedPaths.append(target.path)
                        movedTypes.append(isDir.boolValue ? "d" : "f")
                    }
                    publishedPath = externalDestination.path
                    contentOverride = (try? String(data: JSONEncoder().encode(movedPaths), encoding: .utf8)) ?? "[]"
                    fileTypesOverride = movedTypes.joined(separator: ",")
                    // 多文件 ZIP 解包后删除归档，local_available 置 0 避免被误当可 seek 的原归档
                    markLocalAvailable = false
                } else {
                    if fm.fileExists(atPath: externalDestination.path) {
                        try fm.removeItem(at: externalDestination)
                    }
                    try fm.moveItem(at: tempFile, to: externalDestination)
                    publishedPath = externalDestination.path
                    contentOverride = (try? String(data: JSONEncoder().encode([externalDestination.path]), encoding: .utf8)) ?? "[]"
                    fileTypesOverride = "f"
                }
            } else if blob.role == "source_icon" {
                let dest = db.dataDir.appendingPathComponent("app-icons/\(actualSHA).png")
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.moveItem(at: tempFile, to: dest)
                }
                publishedPath = dest.path
                SourceIconFiles.refreshAccents(db: db, hashes: [actualSHA])
                SourceIconFiles.notifyPublished(dest)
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
                sourcePeerId: usedPeerId,
                localState: resolvedLocalState,
                markBlobLocalAvailable: markLocalAvailable
            )
            if !blob.optional { await clearActive(syncKey: blob.syncKey, channel: channel) }
            return (usedPeerId, readyItem)
        } catch {
            if !blob.optional { await clearActive(syncKey: blob.syncKey, channel: channel) }
            throw error
        }
    }

    private nonisolated static func uniqueDestinationURL(in dir: URL, name: String, fm: FileManager) -> URL {
        let base = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: base.path) else { return base }
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        for idx in 1...999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return dir.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6))" + (ext.isEmpty ? "" : ".\(ext)"))
    }

    private struct DownloadTransferResult: Sendable {
        let actualSHA: String
        let usedPeerId: String?
    }

    private func downloadChunksToTempFile(
        tempFile: URL,
        blob: StoredSyncBlob,
        keys: DerivedKeys,
        lanPeer: (deviceId: String, endpoint: NWEndpoint, spkiPin: String, localDeviceId: String, client: LANHTTPClient)?,
        hub: HubClient?,
        onlinePeerIds: Set<String>,
        channel: String,
        title: String
    ) async throws -> DownloadTransferResult {
        let fd = Darwin.open(tempFile.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw ProtocolV3Error.invalidRecord("temp_file_open_failed")
        }
        defer { Darwin.close(fd) }

        var writtenTotal: Int64 = 0
        var usedPeerId: String? = nil
        var fullHasher = SHA256()
        var pendingChunks: [Int: Data] = [:]
        var nextWriteIdx = 0
        let meter = TransferProgressMeter(initialBytes: 0, totalBytes: blob.plaintextBytes)
        let maxConcurrency = 4
        let trackStream = !blob.optional
        let reportReceived: @Sendable (Int64) -> Void = { [self] delta in
            guard trackStream, let snap = meter.add(delta) else { return }
            let task = TransferTask(
                syncKey: blob.syncKey, channel: channel, direction: "download",
                title: title, completedBytes: snap.completed, totalBytes: blob.plaintextBytes,
                bytesPerSecond: snap.bps, state: "running", lastError: nil
            )
            Task { await self.publish(task) }
        }
        let reportDownloadDelta: (@Sendable (Int64) -> Void)? = trackStream ? reportReceived : nil
        let database = self.db

        try await withThrowingTaskGroup(of: (index: Int, plain: Data, peerId: String?).self) { group in
            var nextIdx = 0
            var inFlight = 0

            func enqueueOne() {
                let idx = nextIdx
                nextIdx += 1
                inFlight += 1
                group.addTask(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let cipher: Data
                    var chunkPeerId: String? = nil
                    if let peer = lanPeer {
                        let path = "/lan/v3/blobs/\(blob.blobId)/chunks/\(idx)"
                        cipher = try await Self.withChunkRetry(reportDelta: reportDownloadDelta) { onDelta in
                            let headers = SyncCrypto.signedLANHeaders(
                                method: "GET", pathAndQuery: path,
                                deviceId: peer.localDeviceId, spaceId: keys.spaceId,
                                keyEpoch: keys.keyEpoch, lanAuthKey: keys.lanAuthKey
                            )
                            let resp = try await peer.client.send(
                                endpoint: peer.endpoint, peerId: peer.deviceId, pinnedSPKI: peer.spkiPin,
                                method: .GET, pathAndQuery: path,
                                headers: headers,
                                timeoutSeconds: 30,
                                onBytesReceived: { @Sendable (n: Int) in onDelta(Int64(n)) }
                            )
                            if resp.status == .notFound {
                                database.handleBlob404(
                                    syncKey: blob.syncKey, blobId: blob.blobId,
                                    sourceTargetId: "peer:\(peer.deviceId)",
                                    isOptional: blob.optional, onlinePeerIds: onlinePeerIds
                                )
                                throw HubClientError.http(404, "blob_not_found")
                            }
                            guard resp.status == .ok else { throw HubClientError.http(Int(resp.status.code), "lan_chunk_failed") }
                            return resp.body
                        }
                        chunkPeerId = peer.deviceId
                    } else if let hub {
                        cipher = try await Self.withChunkRetry(reportDelta: reportDownloadDelta) { onDelta in
                            do {
                                let (data, _) = try await hub.getBlobChunk(
                                    blobId: blob.blobId,
                                    index: idx,
                                    onBytesReceived: onDelta
                                )
                                return data
                            } catch HubClientError.http(404, _) {
                                database.handleBlob404(
                                    syncKey: blob.syncKey, blobId: blob.blobId,
                                    sourceTargetId: "hub",
                                    isOptional: blob.optional, onlinePeerIds: onlinePeerIds
                                )
                                throw HubClientError.http(404, "blob_not_found")
                            }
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
                pendingChunks[done.index] = done.plain
                while let ordered = pendingChunks.removeValue(forKey: nextWriteIdx) {
                    try Self.writeAll(fd: fd, data: ordered)
                    fullHasher.update(data: ordered)
                    writtenTotal += Int64(ordered.count)
                    nextWriteIdx += 1
                }
                if trackStream, let snap = meter.add(0, force: writtenTotal >= blob.plaintextBytes) {
                    await self.publish(TransferTask(
                        syncKey: blob.syncKey, channel: channel, direction: "download",
                        title: title, completedBytes: max(snap.completed, writtenTotal), totalBytes: blob.plaintextBytes,
                        bytesPerSecond: snap.bps, state: "running", lastError: nil
                    ))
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
        return DownloadTransferResult(actualSHA: actualSHA, usedPeerId: usedPeerId)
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
