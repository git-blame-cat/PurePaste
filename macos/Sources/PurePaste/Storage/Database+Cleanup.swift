import Foundation
import SQLite3

// MARK: - 存储统计、24h 未同步宽限期清理与 maxStorageMB 滞回淘汰

extension Database {
    public func storageBreakdown() -> StorageBreakdown {
        let fm = FileManager.default
        func fileSize(_ url: URL) -> Int64 {
            Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        func dirSize(_ sub: String) -> Int64 {
            let root = dataDir.appendingPathComponent(sub, isDirectory: true)
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
            var total: Int64 = 0
            for case let u as URL in en {
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    total += fileSize(u)
                }
            }
            return total
        }
        let dbBytes = fileSize(databaseURL)
            + fileSize(URL(fileURLWithPath: databaseURL.path + "-wal"))
            + fileSize(URL(fileURLWithPath: databaseURL.path + "-shm"))
        let breakdown = StorageBreakdown(
            databaseBytes: dbBytes,
            imageBytes: dirSize("images"),
            thumbnailBytes: dirSize("thumbnails"),
            fileCacheBytes: dirSize("files") + dirSize("cloud-cache"),
            appIconBytes: dirSize("app-icons")
        )
        cleanupGate.sync {
            cachedStorageBytes = breakdown.totalBytes
            pendingAddedBytes = 0
        }
        return breakdown
    }

    /// 3 秒合并防抖：连续复制或远端同步落盘时合并为一次后台检查，避免 10 分钟空窗期，也避免每次写小文本都扫盘。
    public func scheduleCleanupIfNeeded(
        settings: AppSettings,
        addedBytes: Int64 = 0,
        forceMeasure: Bool = false,
        onEvicted: (@Sendable () -> Void)? = nil
    ) {
        cleanupGate.sync {
            pendingAddedBytes += max(0, addedBytes)
            pendingForceMeasure = pendingForceMeasure || forceMeasure
            pendingCleanupSettings = settings
            if let onEvicted { pendingCleanupOnEvicted = onEvicted }
            cleanupDebounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                var snapshot: AppSettings?
                var shouldForce = false
                var callback: (@Sendable () -> Void)?
                self.cleanupGate.sync {
                    snapshot = self.pendingCleanupSettings
                    shouldForce = self.pendingForceMeasure
                    callback = self.pendingCleanupOnEvicted
                    self.pendingForceMeasure = false
                    self.cleanupDebounceWorkItem = nil
                }
                guard let snapshot else { return }
                let removed = self.runCleanup(settings: snapshot, includeOrphanScan: false, forceMeasure: shouldForce)
                if removed > 0 { callback?() }
            }
            cleanupDebounceWorkItem = work
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.0, execute: work)
        }
    }

    @discardableResult
    public func runCleanup(
        settings: AppSettings,
        includeOrphanScan: Bool = true,
        forceMeasure: Bool = true
    ) -> Int {
        let now = Date()
        let graceCutoff = Self.timestamp(now.addingTimeInterval(-24 * 3600))

        // 保护谓词：跳过准备中项（不含永久 failed 项）、跳过收藏/置顶、跳过 24h 内仍有未推送或待自动上传 Blob 的项
        let unsyncedGraceGuard = """
        i.is_favorite=0 AND i.is_pinned=0
        AND NOT EXISTS (
            SELECT 1 FROM sync_items si
            WHERE si.sync_key=i.sync_key
              AND (
                  si.prep_state IN ('pending_content', 'pending_state')
                  OR (
                      i.created_at >= '\(graceCutoff)'
                      AND (
                          (\(settings.cloudEnabled ? 1 : 0)=1 AND si.sync_eligible=1 AND si.local_seq > COALESCE((SELECT pushed_local_seq FROM sync_item_targets t WHERE t.sync_key=si.sync_key AND t.target_id='hub'), 0))
                          OR EXISTS (SELECT 1 FROM sync_item_blobs b JOIN sync_blobs sb ON sb.blob_id=b.blob_id WHERE b.sync_key=si.sync_key AND b.optional=0 AND b.local_available=1 AND sb.cloud_available=0 AND si.cloud_blob_policy IN ('auto','requested'))
                      )
                  )
              )
        )
        """

        // 1. 过期时长与最大条数走毫秒级索引 SQL（不扫盘）
        var removed = writeQueue.sync { () -> Int in
            var count = 0
            try? transaction {
                if let interval = settings.retention.interval {
                    let cutoff = Self.timestamp(now.addingTimeInterval(-interval))
                    var ids: [String] = []
                    try withThrowingStatement("SELECT i.id FROM clipboard_items i WHERE i.updated_at < ? AND \(unsyncedGraceGuard);", on: writeDB) { st in
                        bindText(st, 1, cutoff)
                        while sqlite3_step(st) == SQLITE_ROW { ids.append(colText(st, 0)) }
                    }
                    for id in ids {
                        try evictLocalItemUnlocked(itemId: id)
                        count += 1
                    }
                }
                if settings.maxCount > 0 {
                    var total = 0
                    withStatement("SELECT COUNT(*) FROM clipboard_items;", on: writeDB) { st in
                        if sqlite3_step(st) == SQLITE_ROW { total = Int(sqlite3_column_int64(st, 0)) }
                    }
                    let excess = total - settings.maxCount
                    if excess > 0 {
                        var ids: [String] = []
                        try withThrowingStatement("""
                        SELECT i.id FROM clipboard_items i
                        WHERE \(unsyncedGraceGuard)
                        ORDER BY i.updated_at ASC, i.id ASC LIMIT ?;
                        """, on: writeDB) { st in
                            sqlite3_bind_int64(st, 1, Int64(excess))
                            while sqlite3_step(st) == SQLITE_ROW { ids.append(colText(st, 0)) }
                        }
                        for id in ids {
                            try evictLocalItemUnlocked(itemId: id)
                            count += 1
                        }
                    }
                }
            }
            return count
        }

        // 2. 磁盘配额滞回淘汰：先用内存缓存 + 新增字节增量做 O(1) 判断，逼近触发水位(85%)才在写锁外扫盘校准
        var updatedQuotaCache = false
        if settings.maxStorageMB > 0 {
            let limitBytes = Int64(settings.maxStorageMB) * 1_024 * 1_024
            let triggerBytes = limitBytes * Int64(settings.storageCleanupTriggerPercent) / 100
            let targetBytes = limitBytes * Int64(settings.storageCleanupTargetPercent) / 100
            let shouldMeasure = cleanupGate.sync { () -> Bool in
                if forceMeasure || includeOrphanScan { return true }
                guard let cached = cachedStorageBytes else { return true }
                return cached + pendingAddedBytes >= Int64(Double(triggerBytes) * 0.85)
            }
            if shouldMeasure {
                if includeOrphanScan {
                    cleanupOrphanedManagedFiles()
                }
                var currentBytes = storageBreakdown().totalBytes
                updatedQuotaCache = true
                if currentBytes > triggerBytes {
                    let quotaRemoved = writeQueue.sync { () -> Int in
                        var candidates: [(id: String, sizeBytes: Int64)] = []
                        withStatement("""
                        SELECT i.id, MAX(i.size_bytes, COALESCE((SELECT SUM(sb.plaintext_bytes) FROM sync_item_blobs b JOIN sync_blobs sb ON sb.blob_id=b.blob_id WHERE b.sync_key=i.sync_key AND b.optional=0 AND b.local_available=1), 0))
                        FROM clipboard_items i
                        LEFT JOIN sync_items si ON si.sync_key=i.sync_key
                        WHERE \(unsyncedGraceGuard)
                          AND COALESCE(si.local_state, 'managed') = 'managed'
                        ORDER BY i.updated_at ASC, i.id ASC
                        LIMIT 500;
                        """, on: writeDB) { st in
                            while sqlite3_step(st) == SQLITE_ROW {
                                candidates.append((colText(st, 0), max(0, sqlite3_column_int64(st, 1))))
                            }
                        }
                        var evicted = 0
                        try? transaction {
                            for cand in candidates {
                                guard currentBytes > targetBytes else { break }
                                try evictLocalItemUnlocked(itemId: cand.id)
                                evicted += 1
                                currentBytes = max(0, currentBytes - cand.sizeBytes)
                            }
                        }
                        return evicted
                    }
                    removed += quotaRemoved
                    cleanupGate.sync {
                        cachedStorageBytes = currentBytes
                        pendingAddedBytes = 0
                    }
                }
            }
        }

        // 3. 仅在有淘汰发生或启动/唤醒对账时回收孤立文件（写锁内仅快照引用，删文件在写锁外执行）
        if includeOrphanScan || removed > 0 {
            writeQueue.sync {
                try? transaction { try pruneUnreferencedBlobsUnlocked() }
            }
            cleanupOrphanedManagedFiles()
            if removed > 0 && !updatedQuotaCache {
                cleanupGate.sync { cachedStorageBytes = nil }
            }
        }
        return removed
    }

    func evictLocalItemUnlocked(itemId: String) throws {
        var syncKey: String?
        try withThrowingStatement("SELECT sync_key FROM clipboard_items WHERE id=?;", on: writeDB) { st in
            bindText(st, 1, itemId)
            if sqlite3_step(st) == SQLITE_ROW { syncKey = colText(st, 0) }
        }
        try withThrowingStatement("DELETE FROM clipboard_items WHERE id=?;", on: writeDB) { st in
            bindText(st, 1, itemId); try requireDone(st)
        }
        if let syncKey {
            try withThrowingStatement("DELETE FROM sync_items WHERE sync_key=?;", on: writeDB) { st in
                bindText(st, 1, syncKey); try requireDone(st)
            }
            try pruneUnreferencedBlobsUnlocked()
        }
    }

    /// 清理孤立本地托管文件（写锁外入口）：仅在写锁内快照活跃引用，删盘动作放锁外执行。
    private func cleanupOrphanedManagedFiles() {
        let (liveRefs, liveSyncKeys) = writeQueue.sync { snapshotLiveManagedRefsUnlocked() }
        removeOrphanedManagedFiles(liveRefs: liveRefs, liveSyncKeys: liveSyncKeys)
    }

    /// 供已有写锁内删除路径复用，并顺手失效容量缓存避免删除后估值偏高。
    func cleanupOrphanedManagedFilesUnlocked() {
        let (liveRefs, liveSyncKeys) = snapshotLiveManagedRefsUnlocked()
        removeOrphanedManagedFiles(liveRefs: liveRefs, liveSyncKeys: liveSyncKeys)
        cleanupGate.sync { cachedStorageBytes = nil }
    }

    private func snapshotLiveManagedRefsUnlocked() -> (Set<String>, Set<String>) {
        var refs = Set<String>()
        var keys = Set<String>()
        withStatement("SELECT sync_key,content,thumbnail_file FROM clipboard_items;", on: writeDB) { st in
            while sqlite3_step(st) == SQLITE_ROW {
                keys.insert(colText(st, 0))
                refs.insert(colText(st, 1))
                if let th = colOptionalText(st, 2) { refs.insert(th) }
            }
        }
        withStatement("""
        SELECT b.sync_key, b.local_path FROM sync_item_blobs b
        JOIN sync_items si ON si.sync_key=b.sync_key
        WHERE si.is_present=1 AND b.local_path IS NOT NULL;
        """, on: writeDB) { st in
            while sqlite3_step(st) == SQLITE_ROW {
                keys.insert(colText(st, 0))
                refs.insert(colText(st, 1))
            }
        }
        return (refs, keys)
    }

    /// 仅删 images/、thumbnails/、files/zips/ 与不再被引用的 files/received/<syncKey> 整目录，绝不删 external 外部路径与活跃 app-icons！
    private func removeOrphanedManagedFiles(liveRefs: Set<String>, liveSyncKeys: Set<String>) {
        let fm = FileManager.default
        for folder in ["images", "thumbnails", "files/zips"] {
            let dir = dataDir.appendingPathComponent(folder, isDirectory: true)
            guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in files {
                let rel = "\(folder)/\(name)"
                let abs = dir.appendingPathComponent(name).path
                if !liveRefs.contains(rel) && !liveRefs.contains(abs) {
                    try? fm.removeItem(atPath: abs)
                }
            }
        }
        // 清理已删除或淘汰的 files/received/<syncKey> 整个接收目录（含 archive.zip 与 extracted/）
        let receivedRoot = dataDir.appendingPathComponent("files/received", isDirectory: true)
        if let dirs = try? fm.contentsOfDirectory(atPath: receivedRoot.path) {
            for name in dirs where !liveSyncKeys.contains(name) {
                try? fm.removeItem(atPath: receivedRoot.appendingPathComponent(name).path)
            }
        }
    }
}
