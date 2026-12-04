import Foundation
import SQLite3

/// 基于系统内置 libsqlite3 的 PurePaste 本地存储，严格对齐 spec/schema.sql（含 trigram FTS5）。
public final class Database: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.purepaste.db", qos: .userInitiated)
    private var db: OpaquePointer?
    public let dataDir: URL

    public init() throws {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        self.dataDir = appSupport.appendingPathComponent("PurePaste", isDirectory: true)
        for sub in ["", "images", "thumbnails", "app-icons", "files"] {
            try FileManager.default.createDirectory(at: dataDir.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        let dbPath = dataDir.appendingPathComponent("purepaste.db").path
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw NSError(domain: "PurePaste.DB", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法打开 SQLite 数据库"])
        }
        try migrate()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    private func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQL error"
            sqlite3_free(errMsg)
            throw NSError(domain: "PurePaste.DB", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func migrate() throws {
        try exec("""
        PRAGMA foreign_keys = ON;
        PRAGMA journal_mode = WAL;
        PRAGMA busy_timeout = 5000;

        CREATE TABLE IF NOT EXISTS clipboard_apps (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            icon_hash TEXT,
            accent_start TEXT,
            accent_end TEXT,
            platform TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS clipboard_groups (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            icon TEXT NOT NULL,
            is_hidden INTEGER NOT NULL DEFAULT 0,
            sort_order INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            deleted_at TEXT
        );

        CREATE TABLE IF NOT EXISTS clipboard_items (
            id TEXT PRIMARY KEY,
            sync_key TEXT NOT NULL UNIQUE,
            kind TEXT NOT NULL,
            sub_kind TEXT,
            group_id TEXT REFERENCES clipboard_groups(id) ON DELETE SET NULL,
            source_app_id TEXT REFERENCES clipboard_apps(id) ON DELETE SET NULL,
            source_revision TEXT NOT NULL,
            content_device_id TEXT NOT NULL,
            content_device_name TEXT NOT NULL,
            updated_by_device_id TEXT NOT NULL,
            content TEXT NOT NULL,
            content_hash TEXT NOT NULL,
            perceptual_hash TEXT,
            summary TEXT,
            text_char_count INTEGER,
            search_text TEXT,
            file_types TEXT,
            size_bytes INTEGER,
            width INTEGER,
            height INTEGER,
            thumbnail_file TEXT,
            use_count INTEGER NOT NULL DEFAULT 0,
            is_favorite INTEGER NOT NULL DEFAULT 0,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            is_sensitive INTEGER NOT NULL DEFAULT 0,
            note TEXT,
            blob_id TEXT,
            remote_file_state TEXT,
            platform TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            meta_updated_at TEXT NOT NULL,
            deleted_at TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_items_active_updated ON clipboard_items(deleted_at, is_pinned DESC, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_items_content_hash ON clipboard_items(content_hash);

        CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts USING fts5(
            sync_key UNINDEXED,
            search_text,
            note,
            tokenize = 'trigram'
        );

        CREATE TABLE IF NOT EXISTS sync_peers (
            device_id TEXT PRIMARY KEY,
            device_name TEXT NOT NULL,
            platform TEXT NOT NULL,
            lan_host TEXT,
            lan_port INTEGER,
            last_seen_at TEXT,
            last_lan_cursor INTEGER NOT NULL DEFAULT 0,
            revoked_at TEXT
        );

        CREATE TABLE IF NOT EXISTS sync_outbox (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            sync_key TEXT NOT NULL,
            lane TEXT NOT NULL,
            op_type TEXT NOT NULL,
            target_scope TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            attempts INTEGER NOT NULL DEFAULT 0,
            next_retry_at TEXT,
            last_error TEXT,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS sync_item_facts (
            sync_key TEXT PRIMARY KEY,
            lan_acked_peers TEXT NOT NULL DEFAULT '[]',
            hub_acked_seq INTEGER,
            blob_local_ready INTEGER NOT NULL DEFAULT 0,
            blob_hub_ready INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            updated_at TEXT NOT NULL
        );
        """)
    }

    // MARK: - Settings Persistence

    public func loadSettings() -> AppSettings {
        let url = dataDir.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    public func saveSettings(_ settings: AppSettings) {
        let url = dataDir.appendingPathComponent("settings.json")
        if let data = try? JSONEncoder().encode(settings) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Source Apps & Groups

    public func upsertApp(_ app: ClipboardAppRecord) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = """
            INSERT INTO clipboard_apps (id, name, icon_hash, accent_start, accent_end, platform, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              name = excluded.name,
              icon_hash = COALESCE(excluded.icon_hash, icon_hash),
              accent_start = excluded.accent_start,
              accent_end = excluded.accent_end,
              updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, app.id)
            bindText(stmt, 2, app.name)
            bindOptionalText(stmt, 3, app.iconHash)
            bindText(stmt, 4, app.accentStart)
            bindText(stmt, 5, app.accentEnd)
            bindText(stmt, 6, app.platform)
            bindText(stmt, 7, now)
            bindText(stmt, 8, now)
            sqlite3_step(stmt)
        }
    }

    public func listGroups() -> [ClipboardGroup] {
        queue.sync {
            var groups: [ClipboardGroup] = []
            let sql = "SELECT id, name, icon, is_hidden, sort_order FROM clipboard_groups WHERE deleted_at IS NULL ORDER BY sort_order ASC, created_at ASC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                groups.append(ClipboardGroup(
                    id: colText(stmt, 0),
                    name: colText(stmt, 1),
                    icon: colText(stmt, 2),
                    isHidden: sqlite3_column_int(stmt, 3) != 0,
                    sortOrder: Int(sqlite3_column_int(stmt, 4))
                ))
            }
            return groups
        }
    }

    public func upsertGroup(_ group: ClipboardGroup) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = """
            INSERT INTO clipboard_groups (id, name, icon, is_hidden, sort_order, created_at, updated_at, deleted_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, NULL)
            ON CONFLICT(id) DO UPDATE SET
              name = excluded.name, icon = excluded.icon, is_hidden = excluded.is_hidden,
              sort_order = excluded.sort_order, updated_at = excluded.updated_at, deleted_at = NULL;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, group.id)
            bindText(stmt, 2, group.name)
            bindText(stmt, 3, group.icon)
            sqlite3_bind_int(stmt, 4, group.isHidden ? 1 : 0)
            sqlite3_bind_int(stmt, 5, Int32(group.sortOrder))
            bindText(stmt, 6, now)
            bindText(stmt, 7, now)
            sqlite3_step(stmt)
        }
    }

    // MARK: - Clipboard Items CRUD & trigram FTS5 Search

    public func insertOrBumpItem(_ item: ClipboardItem) {
        queue.sync {
            let iso = ISO8601DateFormatter()
            let nowStr = iso.string(from: item.updatedAt)
            // 先按 content_hash 去重：命中则只刷新 updated_at 与 use_count
            let checkSql = "SELECT id FROM clipboard_items WHERE content_hash = ? AND deleted_at IS NULL LIMIT 1;"
            var checkStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, checkSql, -1, &checkStmt, nil) == SQLITE_OK {
                bindText(checkStmt, 1, item.contentHash)
                if sqlite3_step(checkStmt) == SQLITE_ROW {
                    let existingId = colText(checkStmt, 0)
                    sqlite3_finalize(checkStmt)
                    let updSql = "UPDATE clipboard_items SET updated_at = ?, use_count = use_count + 1 WHERE id = ?;"
                    var updStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, updSql, -1, &updStmt, nil) == SQLITE_OK {
                        bindText(updStmt, 1, nowStr)
                        bindText(updStmt, 2, existingId)
                        sqlite3_step(updStmt)
                        sqlite3_finalize(updStmt)
                    }
                    return
                }
                sqlite3_finalize(checkStmt)
            }

            let sql = """
            INSERT INTO clipboard_items (
                id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                content_device_id, content_device_name, updated_by_device_id,
                content, content_hash, perceptual_hash, summary, text_char_count, search_text,
                file_types, size_bytes, width, height, thumbnail_file,
                use_count, is_favorite, is_pinned, is_sensitive, note,
                blob_id, remote_file_state, platform, created_at, updated_at, meta_updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, item.id)
            bindText(stmt, 2, item.syncKey)
            bindText(stmt, 3, item.kind.rawValue)
            bindOptionalText(stmt, 4, item.subKind?.rawValue)
            bindOptionalText(stmt, 5, item.groupId)
            bindOptionalText(stmt, 6, item.sourceAppId)
            bindText(stmt, 7, nowStr)
            bindText(stmt, 8, item.contentDeviceId)
            bindText(stmt, 9, item.contentDeviceName)
            bindText(stmt, 10, item.updatedByDeviceId)
            bindText(stmt, 11, item.content)
            bindText(stmt, 12, item.contentHash)
            bindOptionalText(stmt, 13, item.perceptualHash)
            bindText(stmt, 14, item.summary)
            sqlite3_bind_int64(stmt, 15, Int64(item.textCharCount))
            bindText(stmt, 16, item.summary)
            bindOptionalText(stmt, 17, item.fileTypes)
            sqlite3_bind_int64(stmt, 18, item.sizeBytes)
            bindOptionalInt(stmt, 19, item.width)
            bindOptionalInt(stmt, 20, item.height)
            bindOptionalText(stmt, 21, item.thumbnailFile)
            sqlite3_bind_int(stmt, 22, Int32(item.useCount))
            sqlite3_bind_int(stmt, 23, item.isFavorite ? 1 : 0)
            sqlite3_bind_int(stmt, 24, item.isPinned ? 1 : 0)
            sqlite3_bind_int(stmt, 25, item.isSensitive ? 1 : 0)
            bindOptionalText(stmt, 26, item.note)
            bindOptionalText(stmt, 27, item.blobId)
            bindOptionalText(stmt, 28, item.remoteFileState)
            bindText(stmt, 29, item.platform)
            bindText(stmt, 30, iso.string(from: item.createdAt))
            bindText(stmt, 31, nowStr)
            bindText(stmt, 32, iso.string(from: item.metaUpdatedAt))
            sqlite3_step(stmt)

            // 同步更新 trigram FTS5 索引
            let ftsSql = "INSERT INTO clipboard_items_fts (sync_key, search_text, note) VALUES (?, ?, ?);"
            var ftsStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, ftsSql, -1, &ftsStmt, nil) == SQLITE_OK {
                bindText(ftsStmt, 1, item.syncKey)
                bindText(ftsStmt, 2, item.kind == .text ? item.content : item.summary)
                bindText(ftsStmt, 3, item.note ?? "")
                sqlite3_step(ftsStmt)
                sqlite3_finalize(ftsStmt)
            }

            // 写入正交同步事实初始行
            let factSql = "INSERT OR IGNORE INTO sync_item_facts (sync_key, blob_local_ready, updated_at) VALUES (?, 1, ?);"
            var factStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, factSql, -1, &factStmt, nil) == SQLITE_OK {
                bindText(factStmt, 1, item.syncKey)
                bindText(factStmt, 2, nowStr)
                sqlite3_step(factStmt)
                sqlite3_finalize(factStmt)
            }
        }
    }

    /// 列表查询（懒加载优化：大文本只拉取 summary，不拉取全量 content；支持 trigram FTS5 与 1-2 字中文 LIKE 兜底）。
    public func queryItems(
        tab: ClipboardFilterTab,
        groupId: String?,
        keyword: String,
        sort: ClipboardSort,
        limit: Int = 80
    ) -> [ClipboardItem] {
        queue.sync {
            var clauses = ["i.deleted_at IS NULL"]
            var bindings: [String] = []

            switch tab {
            case .all: break
            case .text: clauses.append("i.kind = 'text'")
            case .image: clauses.append("i.kind = 'image'")
            case .files: clauses.append("i.kind = 'files'")
            case .favorite: clauses.append("i.is_favorite = 1")
            }
            if let groupId, !groupId.isEmpty {
                clauses.append("i.group_id = ?")
                bindings.append(groupId)
            }

            let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed.count >= 3 {
                    clauses.append("i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)")
                    bindings.append("\"\(trimmed.replacingOccurrences(of: "\"", with: "\"\""))\"")
                } else {
                    clauses.append("(i.summary LIKE ? OR i.note LIKE ?)")
                    bindings.append("%\(trimmed)%")
                    bindings.append("%\(trimmed)%")
                }
            }

            let orderBy: String
            switch sort {
            case .updatedAtDesc: orderBy = "i.is_pinned DESC, i.updated_at DESC"
            case .createdAtDesc: orderBy = "i.is_pinned DESC, i.created_at DESC"
            case .useCountDesc: orderBy = "i.is_pinned DESC, i.use_count DESC, i.updated_at DESC"
            }

            let sql = """
            SELECT
                i.id, i.sync_key, i.kind, i.sub_kind, i.group_id,
                i.source_app_id, a.name, a.icon_hash, COALESCE(a.accent_start, '#2563EB'), COALESCE(a.accent_end, '#3B82F6'),
                i.content_device_id, i.content_device_name, i.updated_by_device_id,
                CASE WHEN i.kind = 'text' AND COALESCE(i.text_char_count, 0) > 2048 THEN COALESCE(i.summary, '') ELSE i.content END,
                i.content_hash, i.perceptual_hash, COALESCE(i.summary, ''), COALESCE(i.text_char_count, 0),
                i.file_types, COALESCE(i.size_bytes, 0), i.width, i.height, i.thumbnail_file,
                i.use_count, i.is_favorite, i.is_pinned, i.is_sensitive, i.note,
                i.blob_id, i.remote_file_state, i.platform, i.created_at, i.updated_at, i.meta_updated_at,
                COALESCE(f.lan_acked_peers, '[]'), f.hub_acked_seq, COALESCE(f.blob_local_ready, 1), COALESCE(f.blob_hub_ready, 0), f.last_error
            FROM clipboard_items i
            LEFT JOIN clipboard_apps a ON i.source_app_id = a.id
            LEFT JOIN sync_item_facts f ON i.sync_key = f.sync_key
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY \(orderBy)
            LIMIT \(limit);
            """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            for (idx, val) in bindings.enumerated() {
                bindText(stmt, Int32(idx + 1), val)
            }

            let iso = ISO8601DateFormatter()
            var items: [ClipboardItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let lanPeersRaw = colText(stmt, 34)
                let lanPeers = (try? JSONDecoder().decode([String].self, from: Data(lanPeersRaw.utf8))) ?? []
                let hubSeq: Int64? = sqlite3_column_type(stmt, 35) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 35)
                let facts = SyncItemFacts(
                    lanAckedPeers: lanPeers,
                    hubAckedSeq: hubSeq,
                    blobLocalReady: sqlite3_column_int(stmt, 36) != 0,
                    blobHubReady: sqlite3_column_int(stmt, 37) != 0,
                    lastError: colOptionalText(stmt, 38)
                )

                items.append(ClipboardItem(
                    id: colText(stmt, 0),
                    syncKey: colText(stmt, 1),
                    kind: ClipboardKind(rawValue: colText(stmt, 2)) ?? .text,
                    subKind: colOptionalText(stmt, 3).flatMap(ClipboardSubKind.init(rawValue:)),
                    groupId: colOptionalText(stmt, 4),
                    sourceAppId: colOptionalText(stmt, 5),
                    sourceAppName: colOptionalText(stmt, 6),
                    sourceAppIconHash: colOptionalText(stmt, 7),
                    sourceAppAccentStart: colText(stmt, 8),
                    sourceAppAccentEnd: colText(stmt, 9),
                    contentDeviceId: colText(stmt, 10),
                    contentDeviceName: colText(stmt, 11),
                    updatedByDeviceId: colText(stmt, 12),
                    content: colText(stmt, 13),
                    contentHash: colText(stmt, 14),
                    perceptualHash: colOptionalText(stmt, 15),
                    summary: colText(stmt, 16),
                    textCharCount: Int(sqlite3_column_int64(stmt, 17)),
                    fileTypes: colOptionalText(stmt, 18),
                    sizeBytes: sqlite3_column_int64(stmt, 19),
                    width: colOptionalInt(stmt, 20),
                    height: colOptionalInt(stmt, 21),
                    thumbnailFile: colOptionalText(stmt, 22),
                    useCount: Int(sqlite3_column_int(stmt, 23)),
                    isFavorite: sqlite3_column_int(stmt, 24) != 0,
                    isPinned: sqlite3_column_int(stmt, 25) != 0,
                    isSensitive: sqlite3_column_int(stmt, 26) != 0,
                    note: colOptionalText(stmt, 27),
                    blobId: colOptionalText(stmt, 28),
                    remoteFileState: colOptionalText(stmt, 29),
                    platform: colText(stmt, 30),
                    createdAt: iso.date(from: colText(stmt, 31)) ?? Date(),
                    updatedAt: iso.date(from: colText(stmt, 32)) ?? Date(),
                    metaUpdatedAt: iso.date(from: colText(stmt, 33)) ?? Date(),
                    syncFacts: facts
                ))
            }
            return items
        }
    }

    /// 懒加载读取完整文本 content（用于大文本预览与写回）。
    public func fetchFullContent(itemId: String) -> String? {
        queue.sync {
            let sql = "SELECT content FROM clipboard_items WHERE id = ? LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, itemId)
            return sqlite3_step(stmt) == SQLITE_ROW ? colText(stmt, 0) : nil
        }
    }

    public func toggleFavorite(itemId: String, deviceId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            // 注意：收藏不刷新 updated_at，仅更新 updated_by_device_id 与 meta_updated_at
            let sql = "UPDATE clipboard_items SET is_favorite = 1 - is_favorite, updated_by_device_id = ?, meta_updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, deviceId)
            bindText(stmt, 2, now)
            bindText(stmt, 3, itemId)
            sqlite3_step(stmt)
        }
    }

    public func togglePinned(itemId: String, deviceId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = "UPDATE clipboard_items SET is_pinned = 1 - is_pinned, updated_by_device_id = ?, meta_updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, deviceId)
            bindText(stmt, 2, now)
            bindText(stmt, 3, itemId)
            sqlite3_step(stmt)
        }
    }

    public func updateNote(itemId: String, note: String?, deviceId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = "UPDATE clipboard_items SET note = ?, updated_by_device_id = ?, meta_updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, 1, note)
            bindText(stmt, 2, deviceId)
            bindText(stmt, 3, now)
            bindText(stmt, 4, itemId)
            sqlite3_step(stmt)
        }
    }

    public func softDelete(itemId: String, deviceId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = "UPDATE clipboard_items SET deleted_at = ?, updated_by_device_id = ?, meta_updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, now)
            bindText(stmt, 2, deviceId)
            bindText(stmt, 3, now)
            bindText(stmt, 4, itemId)
            sqlite3_step(stmt)
        }
    }

    public func markReused(itemId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = "UPDATE clipboard_items SET use_count = use_count + 1, updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, now)
            bindText(stmt, 2, itemId)
            sqlite3_step(stmt)
        }
    }

    /// 本地配额/过期清理（强制保护 24 小时内仍有未完成 Outbox 的记录）。
    public func runRetentionCleanup(retentionDays: Int, maxCount: Int) {
        queue.sync {
            let iso = ISO8601DateFormatter()
            let graceCutoff = iso.string(from: Date().addingTimeInterval(-86400))
            if retentionDays > 0 {
                let cutoff = iso.string(from: Date().addingTimeInterval(TimeInterval(-retentionDays * 86400)))
                let sql = """
                DELETE FROM clipboard_items
                WHERE is_favorite = 0 AND is_pinned = 0 AND updated_at < ?
                  AND NOT (created_at > ? AND sync_key IN (SELECT sync_key FROM sync_outbox));
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    bindText(stmt, 1, cutoff)
                    bindText(stmt, 2, graceCutoff)
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
            }
            if maxCount > 0 {
                let sql = """
                DELETE FROM clipboard_items
                WHERE id IN (
                    SELECT id FROM clipboard_items
                    WHERE deleted_at IS NULL AND is_favorite = 0 AND is_pinned = 0
                      AND NOT (created_at > ? AND sync_key IN (SELECT sync_key FROM sync_outbox))
                    ORDER BY updated_at DESC LIMIT -1 OFFSET ?
                );
                """
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    bindText(stmt, 1, graceCutoff)
                    sqlite3_bind_int(stmt, 2, Int32(maxCount))
                    sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
            }
        }
    }

    public func listApps() -> [ClipboardAppRecord] {
        queue.sync {
            var apps: [ClipboardAppRecord] = []
            let sql = "SELECT id, name, icon_hash, COALESCE(accent_start, '#2B8FF7'), COALESCE(accent_end, '#1B80F4'), platform FROM clipboard_apps;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                apps.append(ClipboardAppRecord(
                    id: colText(stmt, 0),
                    name: colText(stmt, 1),
                    iconHash: colOptionalText(stmt, 2),
                    accentStart: colText(stmt, 3),
                    accentEnd: colText(stmt, 4),
                    platform: colText(stmt, 5)
                ))
            }
            return apps
        }
    }

    public func assignItemToGroup(itemId: String, groupId: String?, deviceId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = "UPDATE clipboard_items SET group_id = ?, updated_by_device_id = ?, meta_updated_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, 1, groupId)
            bindText(stmt, 2, deviceId)
            bindText(stmt, 3, now)
            bindText(stmt, 4, itemId)
            sqlite3_step(stmt)
        }
    }

    public func deleteGroup(groupId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let clearSql = "UPDATE clipboard_items SET group_id = NULL WHERE group_id = ?;"
            var cStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, clearSql, -1, &cStmt, nil) == SQLITE_OK {
                bindText(cStmt, 1, groupId)
                sqlite3_step(cStmt)
                sqlite3_finalize(cStmt)
            }
            let delSql = "UPDATE clipboard_groups SET deleted_at = ?, updated_at = ? WHERE id = ?;"
            var dStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, delSql, -1, &dStmt, nil) == SQLITE_OK {
                bindText(dStmt, 1, now)
                bindText(dStmt, 2, now)
                bindText(dStmt, 3, groupId)
                sqlite3_step(dStmt)
                sqlite3_finalize(dStmt)
            }
        }
    }

    public func markLanPeerAcked(syncKey: String, peerId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            var peers: [String] = []
            let sel = "SELECT lan_acked_peers FROM sync_item_facts WHERE sync_key = ? LIMIT 1;"
            var sStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sel, -1, &sStmt, nil) == SQLITE_OK {
                bindText(sStmt, 1, syncKey)
                if sqlite3_step(sStmt) == SQLITE_ROW {
                    let raw = colText(sStmt, 0)
                    peers = (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? []
                }
                sqlite3_finalize(sStmt)
            }
            if !peers.contains(peerId) { peers.append(peerId) }
            let encoded = (try? String(data: JSONEncoder().encode(peers), encoding: .utf8)) ?? "[]"
            let upd = """
            INSERT INTO sync_item_facts (sync_key, lan_acked_peers, blob_local_ready, updated_at)
            VALUES (?, ?, 1, ?)
            ON CONFLICT(sync_key) DO UPDATE SET lan_acked_peers = excluded.lan_acked_peers, updated_at = excluded.updated_at;
            """
            var uStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, upd, -1, &uStmt, nil) == SQLITE_OK {
                bindText(uStmt, 1, syncKey)
                bindText(uStmt, 2, encoded)
                bindText(uStmt, 3, now)
                sqlite3_step(uStmt)
                sqlite3_finalize(uStmt)
            }
        }
    }

    public func clearItems(favoriteOnly: Bool, deviceId: String) {
        queue.sync {
            let now = ISO8601DateFormatter().string(from: Date())
            let sql = favoriteOnly
                ? "UPDATE clipboard_items SET deleted_at = ?, updated_by_device_id = ?, meta_updated_at = ? WHERE deleted_at IS NULL AND is_favorite = 1 AND is_pinned = 0;"
                : "UPDATE clipboard_items SET deleted_at = ?, updated_by_device_id = ?, meta_updated_at = ? WHERE deleted_at IS NULL AND is_favorite = 0 AND is_pinned = 0;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, now)
            bindText(stmt, 2, deviceId)
            bindText(stmt, 3, now)
            sqlite3_step(stmt)
        }
    }

    public func storageBytesBreakdown() -> (dbBytes: Int64, mediaBytes: Int64) {
        let dbSize = (try? FileManager.default.attributesOfItem(atPath: dataDir.appendingPathComponent("purepaste.db").path)[.size] as? Int64) ?? 0
        var media: Int64 = 0
        for sub in ["images", "thumbnails", "app-icons", "files"] {
            let dir = dataDir.appendingPathComponent(sub)
            if let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let url as URL in enumerator {
                    media += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
        }
        return (dbSize, media)
    }

    // MARK: - SQLite Helpers

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value { bindText(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Int?) {
        if let value { sqlite3_bind_int64(stmt, idx, Int64(value)) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: c)
    }

    private func colOptionalText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : colText(stmt, idx)
    }

    private func colOptionalInt(_ stmt: OpaquePointer?, _ idx: Int32) -> Int? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, idx))
    }
}
