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
        return StorageBreakdown(
            databaseBytes: dbBytes,
            imageBytes: dirSize("images"),
            thumbnailBytes: dirSize("thumbnails"),
            fileCacheBytes: dirSize("files") + dirSize("cloud-cache"),
            appIconBytes: dirSize("app-icons")
        )
    }

    public func scheduleCleanupIfNeeded(settings: AppSettings) {
        let minInterval = TimeInterval(max(1, settings.storageCheckMinIntervalMinutes) * 60)
        var shouldRun = false
        cleanupGate.sync {
            if Date().timeIntervalSince(lastAutomaticCleanupAt) >= minInterval {
                lastAutomaticCleanupAt = Date()
                shouldRun = true
            }
        }
        guard shouldRun else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            _ = self?.runCleanup(settings: settings)
        }
    }

    @discardableResult
    public func runCleanup(settings: AppSettings) -> Int {
        writeQueue.sync {
            var removed = 0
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
                        removed += 1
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
                            removed += 1
                        }
                    }
                }
            }

            // 磁盘配额滞回淘汰（maxStorageMB > 0）：超过触发水位按最旧优先淘汰托管大项直至低于目标水位
            if settings.maxStorageMB > 0 {
                let limitBytes = Int64(settings.maxStorageMB) * 1_024 * 1_024
                let triggerBytes = limitBytes * Int64(settings.storageCleanupTriggerPercent) / 100
                let targetBytes = limitBytes * Int64(settings.storageCleanupTargetPercent) / 100
                cleanupOrphanedManagedFilesUnlocked()
                var currentBytes = storageBreakdown().totalBytes
                if currentBytes > triggerBytes {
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
                    try? transaction {
                        for cand in candidates {
                            guard currentBytes > targetBytes else { break }
                            try evictLocalItemUnlocked(itemId: cand.id)
                            removed += 1
                            currentBytes = max(0, currentBytes - cand.sizeBytes)
                        }
                    }
                }
            }

            try? transaction { try pruneUnreferencedBlobsUnlocked() }
            cleanupOrphanedManagedFilesUnlocked()
            return removed
        }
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

    /// 清理孤立本地托管文件：仅删 images/、thumbnails/、files/zips/ 与不再被引用的 files/received/<syncKey> 整目录，绝不删 external 外部路径与活跃 app-icons！
    func cleanupOrphanedManagedFilesUnlocked() {
        var liveRefs = Set<String>()
        var liveSyncKeys = Set<String>()
        withStatement("SELECT sync_key,content,thumbnail_file FROM clipboard_items;", on: readDB ?? writeDB) { st in
            while sqlite3_step(st) == SQLITE_ROW {
                liveSyncKeys.insert(colText(st, 0))
                liveRefs.insert(colText(st, 1))
                if let th = colOptionalText(st, 2) { liveRefs.insert(th) }
            }
        }
        withStatement("""
        SELECT b.sync_key, b.local_path FROM sync_item_blobs b
        JOIN sync_items si ON si.sync_key=b.sync_key
        WHERE si.is_present=1 AND b.local_path IS NOT NULL;
        """, on: readDB ?? writeDB) { st in
            while sqlite3_step(st) == SQLITE_ROW {
                liveSyncKeys.insert(colText(st, 0))
                liveRefs.insert(colText(st, 1))
            }
        }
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
