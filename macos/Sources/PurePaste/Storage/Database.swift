import Foundation
import SQLite3

public struct StorageBreakdown: Sendable, Equatable {
    public var databaseBytes: Int64
    public var imageBytes: Int64
    public var thumbnailBytes: Int64
    public var fileCacheBytes: Int64
    public var appIconBytes: Int64

    public var totalBytes: Int64 {
        databaseBytes + imageBytes + thumbnailBytes + fileCacheBytes + appIconBytes
    }
}

public struct StoredTextPayload: Sendable {
    public let plainText: String
    public let richContent: String?
    public let subKind: ClipboardSubKind?
}

public struct ActiveSyncState: Sendable, Equatable {
    public let spaceId: String
    public let spaceName: String
    public let keyEpoch: Int
    public let storageGeneration: Int64
}

public enum DatabaseWriteError: Error {
    case invalidLocalIdentity
    case invalidRemoteIdentity
    case invalidRichContent
    case sqlite(String)
}

/// Suite v2 本地存储。写连接串行事务化，读连接只执行短查询，二者通过 WAL 并发。
public final class Database: @unchecked Sendable {
    private let writeQueue = DispatchQueue(label: "com.purepaste.db.write", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "com.purepaste.db.read", qos: .userInitiated)
    private let cleanupGate = DispatchQueue(label: "com.purepaste.db.cleanup-gate")
    private var lastAutomaticCleanupAt = Date.distantPast
    private var writeDB: OpaquePointer?
    private var readDB: OpaquePointer?
    private let databaseURL: URL
    public let dataDir: URL

    public init() throws {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        dataDir = appSupport.appendingPathComponent("PurePaste", isDirectory: true)
        for subdirectory in ["", "images", "thumbnails", "app-icons", "files"] {
            try FileManager.default.createDirectory(
                at: dataDir.appendingPathComponent(subdirectory, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        databaseURL = dataDir.appendingPathComponent("purepaste.db")
        guard sqlite3_open_v2(
            databaseURL.path,
            &writeDB,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw databaseError("无法打开 SQLite 写连接", connection: writeDB)
        }
        try execute("PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;", on: writeDB)
        try migrate()

        guard sqlite3_open_v2(
            databaseURL.path,
            &readDB,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw databaseError("无法打开 SQLite 读连接", connection: readDB)
        }
        try execute("PRAGMA busy_timeout=5000; PRAGMA query_only=ON; PRAGMA foreign_keys=ON;", on: readDB)
    }

    deinit {
        if let readDB { sqlite3_close(readDB) }
        if let writeDB { sqlite3_close(writeDB) }
    }

    private func migrate() throws {
        let legacyItems = tableExists("clipboard_items", on: writeDB)
            && !columnExists("rich_content", in: "clipboard_items", on: writeDB)
        let legacySync = tableExists("sync_outbox", on: writeDB)
            && !columnExists("event_id", in: "sync_outbox", on: writeDB)

        if legacyItems {
            try execute("""
            PRAGMA foreign_keys=OFF;
            DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai;
            DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au;
            DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad;
            DROP TABLE IF EXISTS clipboard_items_fts;
            ALTER TABLE clipboard_items RENAME TO clipboard_items_legacy_v1;
            """, on: writeDB)
        }
        if legacySync {
            try execute("""
            PRAGMA foreign_keys=OFF;
            DROP TABLE IF EXISTS sync_blob_transfers;
            DROP TABLE IF EXISTS sync_item_peer_facts;
            DROP TABLE IF EXISTS sync_item_facts;
            DROP TABLE IF EXISTS sync_inbound_receipts;
            DROP TABLE IF EXISTS sync_outbox_deliveries;
            DROP TABLE IF EXISTS sync_outbox;
            DROP TABLE IF EXISTS sync_peers;
            DROP TABLE IF EXISTS sync_state;
            """, on: writeDB)
        }

        guard let schemaURL = Bundle.module.url(forResource: "schema", withExtension: "sql"),
              let schema = try? String(contentsOf: schemaURL, encoding: .utf8) else {
            throw databaseError("缺少权威 schema.sql 资源", connection: writeDB)
        }
        try execute(schema, on: writeDB)

        if legacyItems {
            let fallbackTimestamp = Self.timestamp(Date())
            try execute("""
            INSERT OR IGNORE INTO clipboard_items (
                id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                content_device_id, content_device_name, updated_by_device_id,
                content, rich_content, content_hash, perceptual_hash, summary, text_char_count,
                search_text, file_types, size_bytes, width, height, thumbnail_file, use_count,
                is_favorite, is_pinned, is_sensitive, note, blob_id, remote_file_state, platform,
                created_at, updated_at, meta_updated_at, deleted_at
            )
            SELECT
                id, sync_key, kind, sub_kind, group_id, source_app_id, sync_key,
                content_device_id, content_device_name, updated_by_device_id,
                content,
                CASE WHEN kind='text' AND sub_kind IN ('html','rtf') THEN content ELSE NULL END,
                content_hash, perceptual_hash, summary, text_char_count,
                CASE WHEN kind='text' THEN content ELSE COALESCE(search_text, summary) END,
                file_types, size_bytes, width, height, thumbnail_file, use_count,
                is_favorite, is_pinned, is_sensitive, note, blob_id, remote_file_state,
                CASE WHEN platform IN ('macos','windows','android') THEN platform ELSE 'macos' END,
                COALESCE(strftime('%Y-%m-%dT%H:%M:%fZ', created_at), '\(fallbackTimestamp)'),
                COALESCE(strftime('%Y-%m-%dT%H:%M:%fZ', updated_at), '\(fallbackTimestamp)'),
                COALESCE(strftime('%Y-%m-%dT%H:%M:%fZ', meta_updated_at), '\(fallbackTimestamp)'),
                CASE WHEN deleted_at IS NULL THEN NULL ELSE COALESCE(strftime('%Y-%m-%dT%H:%M:%fZ', deleted_at), '\(fallbackTimestamp)') END
            FROM clipboard_items_legacy_v1;
            DROP TABLE clipboard_items_legacy_v1;
            PRAGMA foreign_keys=ON;
            """, on: writeDB)
            // 旧表索引名会随 RENAME 暂时占用名称；删旧表后重放幂等 DDL，确保新表索引齐全。
            try execute(schema, on: writeDB)
        } else if legacySync {
            try execute("PRAGMA foreign_keys=ON;", on: writeDB)
        }

        let now = Self.timestamp(Date())
        try execute("""
        INSERT OR IGNORE INTO sync_state (
            singleton_id, space_id, space_name, key_epoch, sender_seq_high_water,
            hub_observed_latest_seq, hub_applied_seq, hub_min_available_seq,
            storage_generation, updated_at
        ) VALUES (1, '', '', 0, 0, 0, 0, 0, 1, '\(now)');
        PRAGMA user_version=2;
        """, on: writeDB)
    }

    // MARK: - 设置

    public func loadSettings() -> AppSettings {
        let url = dataDir.appendingPathComponent("settings.json")
        guard let savedData = try? Data(contentsOf: url),
              let saved = try? JSONSerialization.jsonObject(with: savedData) as? [String: Any],
              let defaultData = try? JSONEncoder().encode(AppSettings()),
              let defaults = try? JSONSerialization.jsonObject(with: defaultData) as? [String: Any],
              let mergedData = try? JSONSerialization.data(withJSONObject: Self.merge(defaults: defaults, saved: saved)),
              var decoded = try? JSONDecoder().decode(AppSettings.self, from: mergedData) else {
            return AppSettings()
        }
        if ![300, 500, 1_000].contains(decoded.hoverDelayMs) { decoded.hoverDelayMs = 500 }
        decoded.captureOrder = decoded.orderedCaptureKinds
        decoded.itemActionOrder = Self.normalizedActionOrder(decoded.itemActionOrder)
        decoded.enabledItemActions = decoded.itemActionOrder.filter(Set(decoded.enabledItemActions).contains)
        return decoded
    }

    public func saveSettings(_ settings: AppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: dataDir.appendingPathComponent("settings.json"), options: .atomic)
    }

    private static func merge(defaults: [String: Any], saved: [String: Any]) -> [String: Any] {
        var result = defaults
        for (key, value) in saved {
            if let savedObject = value as? [String: Any], let defaultObject = defaults[key] as? [String: Any] {
                result[key] = merge(defaults: defaultObject, saved: savedObject)
            } else {
                result[key] = value
            }
        }
        return result
    }

    private static func normalizedActionOrder(_ saved: [ItemActionKind]) -> [ItemActionKind] {
        var result: [ItemActionKind] = []
        for action in saved + ItemActionKind.allCases where !result.contains(action) { result.append(action) }
        return result
    }

    // MARK: - 来源应用与分组

    public func upsertApp(_ app: ClipboardAppRecord) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            withStatement("""
            INSERT INTO clipboard_apps (id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,
              icon_hash=COALESCE(excluded.icon_hash,clipboard_apps.icon_hash),
              accent_start=excluded.accent_start, accent_end=excluded.accent_end,
              platform=excluded.platform, updated_at=excluded.updated_at;
            """, on: writeDB) { statement in
                bindText(statement, 1, app.id); bindText(statement, 2, app.name)
                bindOptionalText(statement, 3, app.iconHash)
                bindText(statement, 4, app.accentStart); bindText(statement, 5, app.accentEnd)
                bindText(statement, 6, app.platform); bindText(statement, 7, now); bindText(statement, 8, now)
                sqlite3_step(statement)
            }
        }
    }

    public func listApps() -> [ClipboardAppRecord] {
        readQueue.sync {
            var result: [ClipboardAppRecord] = []
            withStatement("SELECT id,name,icon_hash,COALESCE(accent_start,'#2B8FF7'),COALESCE(accent_end,'#1B80F4'),platform FROM clipboard_apps;", on: readDB) { statement in
                while sqlite3_step(statement) == SQLITE_ROW {
                    result.append(.init(
                        id: colText(statement, 0), name: colText(statement, 1),
                        iconHash: colOptionalText(statement, 2), accentStart: colText(statement, 3),
                        accentEnd: colText(statement, 4), platform: colText(statement, 5)
                    ))
                }
            }
            return result
        }
    }

    public func listGroups() -> [ClipboardGroup] {
        readQueue.sync {
            var result: [ClipboardGroup] = []
            withStatement("SELECT id,name,icon,is_hidden,sort_order FROM clipboard_groups WHERE deleted_at IS NULL ORDER BY sort_order,created_at,id;", on: readDB) { statement in
                while sqlite3_step(statement) == SQLITE_ROW {
                    result.append(.init(
                        id: colText(statement, 0), name: colText(statement, 1), icon: colText(statement, 2),
                        isHidden: sqlite3_column_int(statement, 3) != 0,
                        sortOrder: Int(sqlite3_column_int64(statement, 4))
                    ))
                }
            }
            return result
        }
    }

    public func upsertGroup(_ group: ClipboardGroup) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            withStatement("""
            INSERT INTO clipboard_groups (id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at)
            VALUES (?,?,?,?,?,?,?,NULL)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,
              is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,
              updated_at=excluded.updated_at,deleted_at=NULL;
            """, on: writeDB) { statement in
                bindText(statement, 1, group.id); bindText(statement, 2, group.name); bindText(statement, 3, group.icon)
                sqlite3_bind_int(statement, 4, group.isHidden ? 1 : 0)
                sqlite3_bind_int64(statement, 5, Int64(group.sortOrder))
                bindText(statement, 6, now); bindText(statement, 7, now); sqlite3_step(statement)
            }
        }
    }

    public func assignItemToGroup(itemId: String, groupId: String?, deviceId: String) {
        metadataUpdate("UPDATE clipboard_items SET group_id=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;") { statement, now in
            bindOptionalText(statement, 1, groupId); bindText(statement, 2, deviceId)
            bindText(statement, 3, now); bindText(statement, 4, itemId)
        }
    }

    public func deleteGroup(groupId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                withStatement("UPDATE clipboard_items SET group_id=NULL WHERE group_id=?;", on: writeDB) { statement in
                    bindText(statement, 1, groupId); sqlite3_step(statement)
                }
                withStatement("UPDATE clipboard_groups SET deleted_at=?,updated_at=? WHERE id=?;", on: writeDB) { statement in
                    bindText(statement, 1, now); bindText(statement, 2, now); bindText(statement, 3, groupId); sqlite3_step(statement)
                }
            }
        }
    }

    // MARK: - Clipboard CRUD / FTS

    /// 本机采集专用：只在此路径按 content_hash 复用；新记录必须 id == sync_key。
    @discardableResult
    public func insertLocalCapture(_ item: ClipboardItem) throws -> Bool {
        guard item.id == item.syncKey else { throw DatabaseWriteError.invalidLocalIdentity }
        try validateRichContent(item)
        return try writeQueue.sync {
            var inserted = false
            try transaction {
                try upsertRemoteSourceAppIfNeeded(item)
                var existingId: String?
                try withThrowingStatement(
                    "SELECT id FROM clipboard_items WHERE content_hash=? AND deleted_at IS NULL LIMIT 1;",
                    on: writeDB
                ) { statement in
                    bindText(statement, 1, item.contentHash)
                    if sqlite3_step(statement) == SQLITE_ROW { existingId = colText(statement, 0) }
                }
                if let existingId {
                    try withThrowingStatement(
                        "UPDATE clipboard_items SET updated_at=?,use_count=use_count+1 WHERE id=?;",
                        on: writeDB
                    ) { statement in
                        bindText(statement, 1, Self.timestamp(item.updatedAt)); bindText(statement, 2, existingId)
                        try requireDone(statement)
                    }
                    return
                }
                try insertItem(item)
                inserted = true
            }
            return inserted
        }
    }

    /// 远端同步专用：只按 sync_key 定位，并分别合并内容版本与元数据 LWW。
    @discardableResult
    public func applyRemoteItem(_ item: ClipboardItem) throws -> Bool {
        guard item.id == item.syncKey else { throw DatabaseWriteError.invalidRemoteIdentity }
        try validateRichContent(item)
        return try writeQueue.sync {
            var changed = false
            try transaction {
                try upsertRemoteSourceAppIfNeeded(item)
                var existing: (sourceRevision: String, metaUpdatedAt: String, deviceId: String, deleted: Bool)?
                try withThrowingStatement(
                    "SELECT source_revision,meta_updated_at,updated_by_device_id,deleted_at IS NOT NULL FROM clipboard_items WHERE sync_key=? LIMIT 1;",
                    on: writeDB
                ) { statement in
                    bindText(statement, 1, item.syncKey)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existing = (
                            colText(statement, 0), colText(statement, 1), colText(statement, 2),
                            sqlite3_column_int(statement, 3) != 0
                        )
                    }
                }
                guard let existing else {
                    try insertItem(item)
                    changed = true
                    return
                }

                if item.sourceRevision > existing.sourceRevision {
                    try withThrowingStatement("""
                    UPDATE clipboard_items SET kind=?,sub_kind=?,source_app_id=?,source_revision=?,
                      content_device_id=?,content_device_name=?,content=?,rich_content=?,content_hash=?,
                      perceptual_hash=?,summary=?,text_char_count=?,search_text=?,file_types=?,size_bytes=?,
                      width=?,height=?,thumbnail_file=?,blob_id=?,remote_file_state=?,platform=?,created_at=?,updated_at=?
                    WHERE sync_key=?;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, item.kind.rawValue); bindOptionalText(statement, 2, item.subKind?.rawValue)
                        bindOptionalText(statement, 3, item.sourceAppId); bindText(statement, 4, item.sourceRevision)
                        bindText(statement, 5, item.contentDeviceId); bindText(statement, 6, item.contentDeviceName)
                        bindText(statement, 7, item.content); bindOptionalText(statement, 8, item.richContent)
                        bindText(statement, 9, item.contentHash); bindOptionalText(statement, 10, item.perceptualHash)
                        bindText(statement, 11, item.summary); sqlite3_bind_int64(statement, 12, Int64(item.textCharCount))
                        bindOptionalText(statement, 13, item.searchText); bindOptionalText(statement, 14, item.fileTypes)
                        sqlite3_bind_int64(statement, 15, item.sizeBytes); bindOptionalInt(statement, 16, item.width)
                        bindOptionalInt(statement, 17, item.height); bindOptionalText(statement, 18, item.thumbnailFile)
                        bindOptionalText(statement, 19, item.blobId); bindOptionalText(statement, 20, item.remoteFileState)
                        bindText(statement, 21, item.platform); bindText(statement, 22, Self.timestamp(item.createdAt))
                        bindText(statement, 23, Self.timestamp(item.updatedAt)); bindText(statement, 24, item.syncKey)
                        try requireDone(statement)
                    }
                    changed = true
                }

                let incomingMeta = Self.timestamp(item.metaUpdatedAt)
                let metadataWins = incomingMeta > existing.metaUpdatedAt
                    || (incomingMeta == existing.metaUpdatedAt && item.updatedByDeviceId > existing.deviceId)
                    || (incomingMeta == existing.metaUpdatedAt && item.updatedByDeviceId == existing.deviceId
                        && item.deletedAt != nil && !existing.deleted)
                if metadataWins {
                    try withThrowingStatement("""
                    UPDATE clipboard_items SET group_id=?,updated_by_device_id=?,use_count=?,is_favorite=?,
                      is_pinned=?,is_sensitive=?,note=?,meta_updated_at=?,deleted_at=? WHERE sync_key=?;
                    """, on: writeDB) { statement in
                        bindOptionalText(statement, 1, item.groupId); bindText(statement, 2, item.updatedByDeviceId)
                        sqlite3_bind_int64(statement, 3, Int64(item.useCount))
                        sqlite3_bind_int(statement, 4, item.isFavorite ? 1 : 0)
                        sqlite3_bind_int(statement, 5, item.isPinned ? 1 : 0)
                        sqlite3_bind_int(statement, 6, item.isSensitive ? 1 : 0)
                        bindOptionalText(statement, 7, item.note); bindText(statement, 8, incomingMeta)
                        bindOptionalText(statement, 9, item.deletedAt.map(Self.timestamp)); bindText(statement, 10, item.syncKey)
                        try requireDone(statement)
                    }
                    changed = true
                }
            }
            return changed
        }
    }

    public func queryItems(
        tab: ClipboardFilterTab,
        groupId: String?,
        keyword: String,
        sort: ClipboardSort,
        limit: Int = 80
    ) -> [ClipboardItem] {
        readQueue.sync {
            var clauses = ["i.deleted_at IS NULL"]
            var bindings: [String] = []
            switch tab {
            case .all: break
            case .text: clauses.append("i.kind='text'")
            case .image: clauses.append("i.kind='image'")
            case .files: clauses.append("i.kind='files'")
            case .favorite: clauses.append("i.is_favorite=1")
            }
            if let groupId, !groupId.isEmpty { clauses.append("i.group_id=?"); bindings.append(groupId) }

            let tokens = keyword.split(whereSeparator: \Character.isWhitespace).map(String.init)
            if !tokens.isEmpty {
                if tokens.contains(where: { $0.count < 3 }) {
                    clauses.append("(COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\')")
                    let pattern = "%\(Self.escapeLike(keyword.trimmingCharacters(in: .whitespacesAndNewlines)))%"
                    bindings.append(pattern); bindings.append(pattern)
                } else {
                    clauses.append("i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)")
                    bindings.append(tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }.joined(separator: " "))
                }
            }

            let order: String
            switch sort {
            case .updatedAtDesc: order = "i.is_pinned DESC,i.updated_at DESC,i.id DESC"
            case .createdAtDesc: order = "i.is_pinned DESC,i.created_at DESC,i.id DESC"
            case .useCountDesc: order = "i.is_pinned DESC,i.use_count DESC,i.id DESC"
            }
            let sql = """
            SELECT i.id,i.sync_key,i.kind,i.sub_kind,i.group_id,
              i.source_app_id,a.name,a.icon_hash,COALESCE(a.accent_start,'#2563EB'),COALESCE(a.accent_end,'#3B82F6'),
              i.source_revision,i.content_device_id,i.content_device_name,i.updated_by_device_id,
              CASE WHEN i.kind='text' THEN COALESCE(i.summary,'') ELSE i.content END,
              i.content_hash,i.perceptual_hash,COALESCE(i.summary,''),COALESCE(i.text_char_count,0),
              i.file_types,COALESCE(i.size_bytes,0),i.width,i.height,i.thumbnail_file,
              i.use_count,i.is_favorite,i.is_pinned,i.is_sensitive,i.note,i.blob_id,i.remote_file_state,
              i.platform,i.created_at,i.updated_at,i.meta_updated_at,
              COALESCE((SELECT group_concat(p.peer_device_id,char(31)) FROM sync_item_peer_facts p
                JOIN sync_state s ON s.singleton_id=1 AND p.space_id=s.space_id AND p.key_epoch=s.key_epoch
                WHERE p.sync_key=i.sync_key AND p.lan_acked_sender_seq IS NOT NULL),''),
              (SELECT f.hub_acked_seq FROM sync_item_facts f JOIN sync_state s ON s.singleton_id=1
                AND f.space_id=s.space_id AND f.key_epoch=s.key_epoch WHERE f.sync_key=i.sync_key),
              COALESCE((SELECT f.blob_local_ready FROM sync_item_facts f JOIN sync_state s ON s.singleton_id=1
                AND f.space_id=s.space_id AND f.key_epoch=s.key_epoch WHERE f.sync_key=i.sync_key),1),
              COALESCE((SELECT f.blob_hub_ready FROM sync_item_facts f JOIN sync_state s ON s.singleton_id=1
                AND f.space_id=s.space_id AND f.key_epoch=s.key_epoch WHERE f.sync_key=i.sync_key),0),
              (SELECT f.last_error FROM sync_item_facts f JOIN sync_state s ON s.singleton_id=1
                AND f.space_id=s.space_id AND f.key_epoch=s.key_epoch WHERE f.sync_key=i.sync_key)
            FROM clipboard_items i LEFT JOIN clipboard_apps a ON a.id=i.source_app_id
            WHERE \(clauses.joined(separator: " AND ")) ORDER BY \(order) LIMIT \(max(1, limit));
            """
            var items: [ClipboardItem] = []
            withStatement(sql, on: readDB) { statement in
                for (index, value) in bindings.enumerated() { bindText(statement, Int32(index + 1), value) }
                while sqlite3_step(statement) == SQLITE_ROW {
                    let peerString = colText(statement, 35)
                    let peers = peerString.isEmpty ? [] : peerString.split(separator: Character(UnicodeScalar(31)!)).map(String.init)
                    items.append(ClipboardItem(
                        id: colText(statement, 0), syncKey: colText(statement, 1),
                        kind: ClipboardKind(rawValue: colText(statement, 2)) ?? .text,
                        subKind: colOptionalText(statement, 3).flatMap(ClipboardSubKind.init(rawValue:)),
                        groupId: colOptionalText(statement, 4), sourceAppId: colOptionalText(statement, 5),
                        sourceAppName: colOptionalText(statement, 6), sourceAppIconHash: colOptionalText(statement, 7),
                        sourceAppAccentStart: colText(statement, 8), sourceAppAccentEnd: colText(statement, 9),
                        sourceRevision: colText(statement, 10), contentDeviceId: colText(statement, 11),
                        contentDeviceName: colText(statement, 12), updatedByDeviceId: colText(statement, 13),
                        content: colText(statement, 14), richContent: nil, contentHash: colText(statement, 15),
                        perceptualHash: colOptionalText(statement, 16), summary: colText(statement, 17),
                        textCharCount: Int(sqlite3_column_int64(statement, 18)), searchText: nil,
                        fileTypes: colOptionalText(statement, 19), sizeBytes: sqlite3_column_int64(statement, 20),
                        width: colOptionalInt(statement, 21), height: colOptionalInt(statement, 22),
                        thumbnailFile: colOptionalText(statement, 23), useCount: Int(sqlite3_column_int64(statement, 24)),
                        isFavorite: sqlite3_column_int(statement, 25) != 0,
                        isPinned: sqlite3_column_int(statement, 26) != 0,
                        isSensitive: sqlite3_column_int(statement, 27) != 0,
                        note: colOptionalText(statement, 28), blobId: colOptionalText(statement, 29),
                        remoteFileState: colOptionalText(statement, 30), platform: colText(statement, 31),
                        createdAt: Self.date(colText(statement, 32)), updatedAt: Self.date(colText(statement, 33)),
                        metaUpdatedAt: Self.date(colText(statement, 34)), deletedAt: nil,
                        syncFacts: .init(
                            lanAckedPeers: peers,
                            hubAckedSeq: colOptionalInt64(statement, 36),
                            blobLocalReady: sqlite3_column_int(statement, 37) != 0,
                            blobHubReady: sqlite3_column_int(statement, 38) != 0,
                            lastError: colOptionalText(statement, 39)
                        )
                    ))
                }
            }
            return items
        }
    }

    public func fetchFullContent(itemId: String) -> String? {
        fetchTextPayload(itemId: itemId)?.plainText
    }

    public func fetchTextPayload(itemId: String) -> StoredTextPayload? {
        readQueue.sync {
            var result: StoredTextPayload?
            withStatement("SELECT content,rich_content,sub_kind FROM clipboard_items WHERE id=? LIMIT 1;", on: readDB) { statement in
                bindText(statement, 1, itemId)
                if sqlite3_step(statement) == SQLITE_ROW {
                    result = .init(
                        plainText: colText(statement, 0), richContent: colOptionalText(statement, 1),
                        subKind: colOptionalText(statement, 2).flatMap(ClipboardSubKind.init(rawValue:))
                    )
                }
            }
            return result
        }
    }

    public func updateThumbnail(
        syncKey: String,
        sourceRevision: String,
        width: Int,
        height: Int,
        thumbnailFile: String?,
        perceptualHash: String?
    ) -> Bool {
        writeQueue.sync {
            var changed = false
            withStatement("""
            UPDATE clipboard_items SET width=?,height=?,thumbnail_file=?,perceptual_hash=?
            WHERE sync_key=? AND source_revision=? AND deleted_at IS NULL;
            """, on: writeDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(width)); sqlite3_bind_int64(statement, 2, Int64(height))
                bindOptionalText(statement, 3, thumbnailFile); bindOptionalText(statement, 4, perceptualHash)
                bindText(statement, 5, syncKey); bindText(statement, 6, sourceRevision)
                changed = sqlite3_step(statement) == SQLITE_DONE && sqlite3_changes(writeDB) == 1
            }
            return changed
        }
    }

    public func toggleFavorite(itemId: String, deviceId: String) {
        metadataUpdate("UPDATE clipboard_items SET is_favorite=1-is_favorite,updated_by_device_id=?,meta_updated_at=? WHERE id=?;") { statement, now in
            bindText(statement, 1, deviceId); bindText(statement, 2, now); bindText(statement, 3, itemId)
        }
    }

    public func togglePinned(itemId: String, deviceId: String) {
        metadataUpdate("UPDATE clipboard_items SET is_pinned=1-is_pinned,updated_by_device_id=?,meta_updated_at=? WHERE id=?;") { statement, now in
            bindText(statement, 1, deviceId); bindText(statement, 2, now); bindText(statement, 3, itemId)
        }
    }

    public func updateNote(itemId: String, note: String?, deviceId: String) {
        metadataUpdate("UPDATE clipboard_items SET note=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;") { statement, now in
            bindOptionalText(statement, 1, note); bindText(statement, 2, deviceId)
            bindText(statement, 3, now); bindText(statement, 4, itemId)
        }
    }

    public func softDelete(itemId: String, deviceId: String) {
        metadataUpdate("UPDATE clipboard_items SET deleted_at=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;") { statement, now in
            bindText(statement, 1, now); bindText(statement, 2, deviceId); bindText(statement, 3, now); bindText(statement, 4, itemId)
        }
    }

    public func markReused(itemId: String) {
        writeQueue.sync {
            withStatement("UPDATE clipboard_items SET use_count=use_count+1,updated_at=? WHERE id=?;", on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, itemId); sqlite3_step(statement)
            }
        }
    }

    public func clearItems(favoriteOnly: Bool, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            let filter = favoriteOnly ? "is_favorite=1 AND is_pinned=0" : "is_favorite=0 AND is_pinned=0"
            withStatement("UPDATE clipboard_items SET deleted_at=?,updated_by_device_id=?,meta_updated_at=? WHERE deleted_at IS NULL AND \(filter);", on: writeDB) { statement in
                bindText(statement, 1, now); bindText(statement, 2, deviceId); bindText(statement, 3, now); sqlite3_step(statement)
            }
        }
    }

    public func activeSyncState() throws -> ActiveSyncState {
        try readQueue.sync {
            var state: ActiveSyncState?
            try withThrowingStatement(
                "SELECT space_id,space_name,key_epoch,storage_generation FROM sync_state WHERE singleton_id=1;",
                on: readDB
            ) { statement in
                if sqlite3_step(statement) == SQLITE_ROW {
                    state = .init(
                        spaceId: colText(statement, 0), spaceName: colText(statement, 1),
                        keyEpoch: Int(sqlite3_column_int64(statement, 2)),
                        storageGeneration: sqlite3_column_int64(statement, 3)
                    )
                }
            }
            guard let state else { throw DatabaseWriteError.sqlite("sync_state 单例行缺失") }
            return state
        }
    }

    public func loadOrCreateLocalSyncState(spaceName: String) throws -> ActiveSyncState {
        try writeQueue.sync {
            var result: ActiveSyncState?
            try transaction {
                try withThrowingStatement(
                    "SELECT space_id,space_name,key_epoch,storage_generation FROM sync_state WHERE singleton_id=1;",
                    on: writeDB
                ) { statement in
                    if sqlite3_step(statement) == SQLITE_ROW {
                        result = .init(
                            spaceId: colText(statement, 0), spaceName: colText(statement, 1),
                            keyEpoch: Int(sqlite3_column_int64(statement, 2)),
                            storageGeneration: sqlite3_column_int64(statement, 3)
                        )
                    }
                }
                guard let current = result else { throw DatabaseWriteError.sqlite("sync_state 单例行缺失") }
                guard current.spaceId.isEmpty else { return }
                let spaceId = SyncCrypto.uuidV7()
                try updateActiveSyncState(spaceId: spaceId, spaceName: spaceName, keyEpoch: 1)
                result = .init(
                    spaceId: spaceId, spaceName: spaceName, keyEpoch: 1,
                    storageGeneration: current.storageGeneration + 1
                )
            }
            guard let result else { throw DatabaseWriteError.sqlite("sync_state 初始化失败") }
            return result
        }
    }

    public func switchActiveSyncState(spaceId: String, spaceName: String, keyEpoch: Int) throws -> ActiveSyncState {
        guard UUID(uuidString: spaceId) != nil, keyEpoch >= 1 else { throw DatabaseWriteError.invalidRemoteIdentity }
        return try writeQueue.sync {
            try transaction { try updateActiveSyncState(spaceId: spaceId.lowercased(), spaceName: spaceName, keyEpoch: keyEpoch) }
            var generation: Int64 = 1
            try withThrowingStatement("SELECT storage_generation FROM sync_state WHERE singleton_id=1;", on: writeDB) { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else { throw DatabaseWriteError.sqlite("sync_state 单例行缺失") }
                generation = sqlite3_column_int64(statement, 0)
            }
            return .init(spaceId: spaceId.lowercased(), spaceName: spaceName, keyEpoch: keyEpoch, storageGeneration: generation)
        }
    }

    private func updateActiveSyncState(spaceId: String, spaceName: String, keyEpoch: Int) throws {
        // 空间切换与旧路线清理处于同一写事务；本地历史和 sender 高水位均保留。
        try withThrowingStatement("DELETE FROM sync_outbox;", on: writeDB) { try requireDone($0) }
        try withThrowingStatement("DELETE FROM sync_peers;", on: writeDB) { try requireDone($0) }
        try withThrowingStatement("""
        UPDATE sync_state SET space_id=?,space_name=?,key_epoch=?,hub_observed_latest_seq=0,
          hub_applied_seq=0,hub_min_available_seq=0,storage_generation=storage_generation+1,updated_at=?
        WHERE singleton_id=1;
        """, on: writeDB) { statement in
            bindText(statement, 1, spaceId); bindText(statement, 2, spaceName)
            sqlite3_bind_int64(statement, 3, Int64(keyEpoch)); bindText(statement, 4, Self.timestamp(Date()))
            try requireDone(statement)
        }
    }

    public func markLanPeerAcked(syncKey: String, peerId: String, senderSeq: Int64 = 1) throws {
        try writeQueue.sync {
            let now = Self.timestamp(Date())
            try transaction {
                try requireActiveSpace { spaceId, epoch in
                    try withThrowingStatement("""
                    INSERT INTO sync_item_facts (space_id,key_epoch,sync_key,blob_local_ready,updated_at)
                    VALUES (?,?,?,1,?) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, now); try requireDone(statement)
                    }
                    try withThrowingStatement("""
                    INSERT INTO sync_item_peer_facts (space_id,key_epoch,sync_key,peer_device_id,lan_acked_sender_seq,updated_at)
                    VALUES (?,?,?,?,?,?) ON CONFLICT(space_id,key_epoch,sync_key,peer_device_id)
                    DO UPDATE SET lan_acked_sender_seq=MAX(COALESCE(lan_acked_sender_seq,0),excluded.lan_acked_sender_seq),updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, peerId)
                        sqlite3_bind_int64(statement, 5, max(1, senderSeq)); bindText(statement, 6, now)
                        try requireDone(statement)
                    }
                }
            }
        }
    }

    // MARK: - 保留与容量

    public func runRetentionCleanup(retentionDays: Int, maxCount: Int) {
        var settings = AppSettings()
        settings.retention = retentionDays > 0 ? .init(value: retentionDays, unit: .days) : .init()
        settings.maxCount = maxCount
        _ = runCleanup(settings: settings)
    }

    @discardableResult
    public func runCleanup(settings: AppSettings) -> StorageBreakdown {
        writeQueue.sync {
            let policy = settings.retention.unit == .forever && settings.retentionDays > 0
                ? RetentionPolicy(value: settings.retentionDays, unit: .days) : settings.retention
            let grace = Self.timestamp(Date().addingTimeInterval(-86_400))
            let protection = """
            NOT (i.created_at>=? AND (
              EXISTS (SELECT 1 FROM sync_outbox o JOIN sync_outbox_deliveries d ON d.outbox_id=o.id
                WHERE o.sync_key=i.sync_key AND d.state IN ('pending','in_flight'))
              OR EXISTS (SELECT 1 FROM sync_blob_transfers b WHERE b.sync_key=i.sync_key
                AND b.state IN ('pending','running','paused'))
            ))
            """
            try? transaction {
                if let interval = policy.interval {
                    let cutoff = Self.timestamp(Date().addingTimeInterval(-interval))
                    withStatement("DELETE FROM clipboard_items AS i WHERE i.is_favorite=0 AND i.is_pinned=0 AND i.updated_at<? AND \(protection);", on: writeDB) { statement in
                        bindText(statement, 1, cutoff); bindText(statement, 2, grace); sqlite3_step(statement)
                    }
                }
                if settings.maxCount > 0 {
                    withStatement("""
                    DELETE FROM clipboard_items WHERE id IN (
                      SELECT i.id FROM clipboard_items i WHERE i.deleted_at IS NULL AND i.is_favorite=0 AND i.is_pinned=0
                      AND \(protection) ORDER BY i.updated_at DESC,i.created_at DESC,i.id DESC LIMIT -1 OFFSET ?
                    );
                    """, on: writeDB) { statement in
                        bindText(statement, 1, grace); sqlite3_bind_int64(statement, 2, Int64(settings.maxCount)); sqlite3_step(statement)
                    }
                }
            }

            cleanupOrphanedFilesUnlocked()

            let limit = Int64(max(0, settings.maxStorageMB)) * 1_048_576
            var capacityTriggered = false
            var capacityMeasurementReliable = false
            var lastMeasuredCapacityBytes: Int64?
            var noCandidates = false
            var target: Int64 = 0
            if limit > 0 {
                let trigger = limit * Int64(max(1, min(100, settings.storageCleanupTriggerPercent))) / 100
                target = limit * Int64(max(1, min(99, settings.storageCleanupTargetPercent))) / 100
                // 容量判断只能基于已可靠 checkpoint 的 WAL。TRUNCATE 优先；若只能完整
                // RESTART，则 WAL 物理预分配不再重复计费。活跃读事务导致状态不可靠时，本轮不淘汰。
                if let checkpointState = prepareCapacityMeasurementCheckpoint() {
                    capacityMeasurementReliable = true
                    var measuredBytes = effectiveStorageBytesUnlocked(checkpointState: checkpointState)
                    lastMeasuredCapacityBytes = measuredBytes
                    if measuredBytes > trigger {
                        capacityTriggered = true
                        while measuredBytes > target {
                            var changes: Int32 = 0
                            do {
                                try transaction {
                                    try withThrowingStatement("""
                                    DELETE FROM clipboard_items WHERE id IN (
                                      SELECT i.id FROM clipboard_items i WHERE i.deleted_at IS NULL
                                        AND i.is_favorite=0 AND i.is_pinned=0 AND \(protection)
                                      ORDER BY i.updated_at ASC,i.created_at ASC,i.id ASC LIMIT 100
                                    );
                                    """, on: writeDB) { statement in
                                        bindText(statement, 1, grace)
                                        try requireDone(statement)
                                        changes = sqlite3_changes(writeDB)
                                    }
                                }
                            } catch {
                                capacityMeasurementReliable = false
                                break
                            }
                            if changes == 0 { noCandidates = true; break }
                            // 每批事务提交后立即回收新孤儿，再在事务外重新取得可靠 WAL 状态。
                            // 若此时出现活跃读事务，立即停止，绝不凭 WAL 物理文件大小继续删除。
                            cleanupOrphanedFilesUnlocked()
                            guard let nextState = prepareCapacityMeasurementCheckpoint() else {
                                capacityMeasurementReliable = false
                                break
                            }
                            measuredBytes = effectiveStorageBytesUnlocked(checkpointState: nextState)
                            lastMeasuredCapacityBytes = measuredBytes
                        }
                    }
                }
            }

            cleanupOrphanedFilesUnlocked()
            if capacityTriggered, capacityMeasurementReliable {
                if let finalState = prepareCapacityMeasurementCheckpoint() {
                    lastMeasuredCapacityBytes = effectiveStorageBytesUnlocked(checkpointState: finalState)
                } else {
                    capacityMeasurementReliable = false
                }
            } else if !capacityTriggered {
                checkpoint(mode: SQLITE_CHECKPOINT_TRUNCATE)
            }
            let reclaimable = reclaimableDatabaseBytesUnlocked()
            if reclaimable > 0,
               capacityTriggered,
               capacityMeasurementReliable,
               let measuredBytes = lastMeasuredCapacityBytes,
               (measuredBytes <= target || noCandidates) {
                // VACUUM 明确位于所有删除事务之外，只在可释放页足以达到目标或已无候选时执行。
                try? execute("VACUUM;", on: writeDB)
                checkpoint(mode: SQLITE_CHECKPOINT_TRUNCATE)
            }
            return storageBreakdownUnlocked()
        }
    }

    public func scheduleCleanupIfNeeded(settings: AppSettings) {
        let shouldRun = cleanupGate.sync {
            let minimumInterval = TimeInterval(max(1, settings.storageCheckMinIntervalMinutes) * 60)
            guard Date().timeIntervalSince(lastAutomaticCleanupAt) >= minimumInterval else { return false }
            lastAutomaticCleanupAt = Date()
            return true
        }
        guard shouldRun else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            _ = runCleanup(settings: settings)
        }
    }

    public func storageBreakdown() -> StorageBreakdown { writeQueue.sync { storageBreakdownUnlocked() } }

    public func storageBytesBreakdown() -> (dbBytes: Int64, mediaBytes: Int64) {
        let detail = storageBreakdown()
        return (detail.databaseBytes, detail.totalBytes - detail.databaseBytes)
    }

    private func storageBreakdownUnlocked() -> StorageBreakdown {
        let db = Self.fileSize(databaseURL) + Self.fileSize(URL(fileURLWithPath: databaseURL.path + "-wal"))
            + Self.fileSize(URL(fileURLWithPath: databaseURL.path + "-shm"))
        return .init(
            databaseBytes: db,
            imageBytes: Self.directorySize(dataDir.appendingPathComponent("images")),
            thumbnailBytes: Self.directorySize(dataDir.appendingPathComponent("thumbnails")),
            fileCacheBytes: Self.directorySize(dataDir.appendingPathComponent("files")),
            appIconBytes: Self.directorySize(dataDir.appendingPathComponent("app-icons"))
        )
    }

    private func reclaimableDatabaseBytesUnlocked() -> Int64 {
        sqliteScalar("PRAGMA freelist_count;") * sqliteScalar("PRAGMA page_size;")
    }

    private enum CapacityCheckpointState {
        case truncated
        case restarted
    }

    /// 返回 nil 表示存在活跃读事务或 WAL 状态不可可靠判断；调用方必须停止容量淘汰。
    private func prepareCapacityMeasurementCheckpoint() -> CapacityCheckpointState? {
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        for mode in [SQLITE_CHECKPOINT_TRUNCATE, SQLITE_CHECKPOINT_RESTART] {
            var logFrames: Int32 = -1
            var checkpointedFrames: Int32 = -1
            let result = sqlite3_wal_checkpoint_v2(writeDB, nil, mode, &logFrames, &checkpointedFrames)
            guard result == SQLITE_OK, logFrames == checkpointedFrames else { continue }
            if mode == SQLITE_CHECKPOINT_TRUNCATE {
                guard Self.fileSize(walURL) == 0 else { continue }
                return .truncated
            }
            // RESTART 成功代表所有帧已折回主库；未截断的 WAL 只是可复用预分配，不是额外活跃内容。
            return .restarted
        }
        return nil
    }

    private func effectiveStorageBytesUnlocked(checkpointState: CapacityCheckpointState) -> Int64 {
        var total = storageBreakdownUnlocked().totalBytes
        if case .restarted = checkpointState {
            total -= Self.fileSize(URL(fileURLWithPath: databaseURL.path + "-wal"))
        }
        return max(0, total - reclaimableDatabaseBytesUnlocked())
    }

    private func checkpoint(mode: Int32) {
        var logFrames: Int32 = 0
        var checkpointed: Int32 = 0
        sqlite3_wal_checkpoint_v2(writeDB, nil, mode, &logFrames, &checkpointed)
    }

    private func cleanupOrphanedFilesUnlocked() {
        let images = stringSet("SELECT content FROM clipboard_items WHERE kind='image' AND deleted_at IS NULL;")
        let thumbnails = stringSet("SELECT thumbnail_file FROM clipboard_items WHERE thumbnail_file IS NOT NULL AND deleted_at IS NULL;")
        let iconHashes = stringSet("SELECT icon_hash FROM clipboard_apps WHERE icon_hash IS NOT NULL;")
            .map { "app-icons/\($0).png" }
        let files = stringSet("SELECT snapshot_file FROM sync_blob_transfers WHERE snapshot_file IS NOT NULL;")
        removeOrphans(in: "images", referenced: images)
        removeOrphans(in: "thumbnails", referenced: thumbnails)
        removeOrphans(in: "app-icons", referenced: Set(iconHashes))
        removeOrphans(in: "files", referenced: files)
    }

    private func removeOrphans(in subdirectory: String, referenced: Set<String>) {
        let directory = dataDir.appendingPathComponent(subdirectory)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls {
            let relative = "\(subdirectory)/\(url.lastPathComponent)"
            if !referenced.contains(relative) && !referenced.contains(url.path) { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: - SQL helpers

    private func validateRichContent(_ item: ClipboardItem) throws {
        if item.kind == .text, (item.subKind == .html || item.subKind == .rtf) {
            guard let rich = item.richContent, !rich.isEmpty else { throw DatabaseWriteError.invalidRichContent }
        } else if item.richContent != nil {
            throw DatabaseWriteError.invalidRichContent
        }
    }

    private func insertItem(_ item: ClipboardItem) throws {
        try withThrowingStatement("""
        INSERT INTO clipboard_items (
          id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
          content_device_id,content_device_name,updated_by_device_id,content,rich_content,
          content_hash,perceptual_hash,summary,text_char_count,search_text,file_types,size_bytes,
          width,height,thumbnail_file,use_count,is_favorite,is_pinned,is_sensitive,note,blob_id,
          remote_file_state,platform,created_at,updated_at,meta_updated_at,deleted_at
        ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """, on: writeDB) { statement in
            bindText(statement, 1, item.id); bindText(statement, 2, item.syncKey)
            bindText(statement, 3, item.kind.rawValue); bindOptionalText(statement, 4, item.subKind?.rawValue)
            bindOptionalText(statement, 5, item.groupId); bindOptionalText(statement, 6, item.sourceAppId)
            bindText(statement, 7, item.sourceRevision); bindText(statement, 8, item.contentDeviceId)
            bindText(statement, 9, item.contentDeviceName); bindText(statement, 10, item.updatedByDeviceId)
            bindText(statement, 11, item.content); bindOptionalText(statement, 12, item.richContent)
            bindText(statement, 13, item.contentHash); bindOptionalText(statement, 14, item.perceptualHash)
            bindText(statement, 15, item.summary); sqlite3_bind_int64(statement, 16, Int64(item.textCharCount))
            bindOptionalText(statement, 17, item.searchText); bindOptionalText(statement, 18, item.fileTypes)
            sqlite3_bind_int64(statement, 19, item.sizeBytes); bindOptionalInt(statement, 20, item.width)
            bindOptionalInt(statement, 21, item.height); bindOptionalText(statement, 22, item.thumbnailFile)
            sqlite3_bind_int64(statement, 23, Int64(item.useCount)); sqlite3_bind_int(statement, 24, item.isFavorite ? 1 : 0)
            sqlite3_bind_int(statement, 25, item.isPinned ? 1 : 0); sqlite3_bind_int(statement, 26, item.isSensitive ? 1 : 0)
            bindOptionalText(statement, 27, item.note); bindOptionalText(statement, 28, item.blobId)
            bindOptionalText(statement, 29, item.remoteFileState); bindText(statement, 30, item.platform)
            bindText(statement, 31, Self.timestamp(item.createdAt)); bindText(statement, 32, Self.timestamp(item.updatedAt))
            bindText(statement, 33, Self.timestamp(item.metaUpdatedAt)); bindOptionalText(statement, 34, item.deletedAt.map(Self.timestamp))
            try requireDone(statement)
        }
    }

    private func upsertRemoteSourceAppIfNeeded(_ item: ClipboardItem) throws {
        guard let appId = item.sourceAppId, !appId.isEmpty else { return }
        try withThrowingStatement("""
        INSERT INTO clipboard_apps (id,name,icon_hash,accent_start,accent_end,platform,created_at,updated_at)
        VALUES (?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name,
          icon_hash=COALESCE(excluded.icon_hash,clipboard_apps.icon_hash),
          accent_start=excluded.accent_start,accent_end=excluded.accent_end,
          platform=excluded.platform,updated_at=excluded.updated_at;
        """, on: writeDB) { statement in
            let now = Self.timestamp(Date())
            bindText(statement, 1, appId); bindText(statement, 2, item.sourceAppName ?? appId)
            bindOptionalText(statement, 3, item.sourceAppIconHash)
            bindText(statement, 4, item.sourceAppAccentStart); bindText(statement, 5, item.sourceAppAccentEnd)
            bindText(statement, 6, item.platform); bindText(statement, 7, now); bindText(statement, 8, now)
            try requireDone(statement)
        }
    }

    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    public static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }

    private static func date(_ value: String) -> Date {
        parseTimestamp(value) ?? Date(timeIntervalSince1970: 0)
    }

    private static func escapeLike(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private func metadataUpdate(_ sql: String, bindings: (OpaquePointer?, String) -> Void) {
        writeQueue.sync {
            withStatement(sql, on: writeDB) { statement in bindings(statement, Self.timestamp(Date())); sqlite3_step(statement) }
        }
    }

    private func requireActiveSpace(_ body: (String, Int) throws -> Void) throws {
        var spaceId = ""; var epoch = 0
        try withThrowingStatement("SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1;", on: writeDB) { statement in
            if sqlite3_step(statement) == SQLITE_ROW {
                spaceId = colText(statement, 0); epoch = Int(sqlite3_column_int64(statement, 1))
            }
        }
        guard !spaceId.isEmpty, epoch >= 1 else {
            throw DatabaseWriteError.sqlite("活动同步空间尚未初始化")
        }
        try body(spaceId, epoch)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE;", on: writeDB)
        do { try body(); try execute("COMMIT;", on: writeDB) }
        catch { try? execute("ROLLBACK;", on: writeDB); throw error }
    }

    private func execute(_ sql: String, on connection: OpaquePointer?) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(connection, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "SQLite error"
            sqlite3_free(errorMessage)
            throw NSError(domain: "PurePaste.DB", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func withStatement(_ sql: String, on connection: OpaquePointer?, body: (OpaquePointer?) -> Void) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        body(statement)
    }

    private func withThrowingStatement<T>(
        _ sql: String,
        on connection: OpaquePointer?,
        body: (OpaquePointer?) throws -> T
    ) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseWriteError.sqlite(connection.flatMap(sqlite3_errmsg).map { String(cString: $0) } ?? "SQL prepare failed")
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func requireDone(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseWriteError.sqlite(writeDB.flatMap(sqlite3_errmsg).map { String(cString: $0) } ?? "SQL step failed")
        }
    }

    private func tableExists(_ table: String, on connection: OpaquePointer?) -> Bool {
        var exists = false
        withStatement("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?;", on: connection) { statement in
            bindText(statement, 1, table); exists = sqlite3_step(statement) == SQLITE_ROW
        }
        return exists
    }

    private func columnExists(_ column: String, in table: String, on connection: OpaquePointer?) -> Bool {
        var exists = false
        withStatement("PRAGMA table_info(\(table));", on: connection) { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                if colText(statement, 1) == column { exists = true; break }
            }
        }
        return exists
    }

    private func sqliteScalar(_ sql: String) -> Int64 {
        var value: Int64 = 0
        withStatement(sql, on: writeDB) { statement in if sqlite3_step(statement) == SQLITE_ROW { value = sqlite3_column_int64(statement, 0) } }
        return value
    }

    private func stringSet(_ sql: String) -> Set<String> {
        var values = Set<String>()
        withStatement(sql, on: writeDB) { statement in while sqlite3_step(statement) == SQLITE_ROW { values.insert(colText(statement, 0)) } }
        return values
    }

    private func databaseError(_ message: String, connection: OpaquePointer?) -> NSError {
        let detail = connection.flatMap(sqlite3_errmsg).map { String(cString: $0) } ?? message
        return NSError(domain: "PurePaste.DB", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(message)：\(detail)"])
    }

    private func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func bindOptionalText(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { bindText(statement, index, value) } else { sqlite3_bind_null(statement, index) }
    }

    private func bindOptionalInt(_ statement: OpaquePointer?, _ index: Int32, _ value: Int?) {
        if let value { sqlite3_bind_int64(statement, index, Int64(value)) } else { sqlite3_bind_null(statement, index) }
    }

    private func colText(_ statement: OpaquePointer?, _ index: Int32) -> String {
        sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
    }

    private func colOptionalText(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : colText(statement, index)
    }

    private func colOptionalInt(_ statement: OpaquePointer?, _ index: Int32) -> Int? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, index))
    }

    private func colOptionalInt64(_ statement: OpaquePointer?, _ index: Int32) -> Int64? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, index)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
    }

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            if let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }
}
