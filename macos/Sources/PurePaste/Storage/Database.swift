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
    public let lamportHighWater: Int64
    public let localSeqHighWater: Int64
    public let spaceResetGeneration: Int64
    public let storageGeneration: Int64
}

public struct StoredSyncPeer: Sendable, Hashable, Identifiable {
    public var id: String { deviceId }
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let tlsSPKISHA256: String
    public let authenticatedEpoch: Int
    public let lanHost: String?
    public let lanPort: Int?
    public let lastSeenAt: Date?
    public let revokedAtMs: Int64?
    public let restoredAtMs: Int64?

    public var isActivelyRevoked: Bool {
        guard let rem = revokedAtMs, rem > 0 else { return false }
        if let rest = restoredAtMs { return rem > rest }
        return true
    }
}

public struct StoredSyncBlob: Sendable, Hashable {
    public let syncKey: String
    public let blobId: String
    public let role: String // image | file | source_icon
    public let optional: Bool
    public let plaintextSHA256: String
    public let chunkHashes: [String]
    public let plaintextBytes: Int64
    public let ciphertextBytes: Int64
    public let chunkSize: Int
    public let chunkCount: Int
    public let isZip: Bool
    public let fileName: String?
    public let localPath: String?
    public let cloudAvailable: Bool
    public let localAvailable: Bool
}

public struct PendingPushCandidate: Sendable {
    public let syncKey: String
    public let itemKey: String
    public let entityKind: String
    public let keyEpoch: Int
    public let hubRev: Int64
    public let localSeq: Int64
    public let deleted: Bool
    public let protected: Bool
    public let envelope: Data
    public let envelopeSHA256: String
    public let blobIds: [String]
    public let requiredBlobIds: [String]
    public let availableBlobIds: [String]
    public let inlineCandidates: [StoredSyncBlob]
}

public struct PendingBlobWork: Sendable {
    public let syncKey: String
    public let itemKey: String?
    public let origin: String
    public let cloudBlobPolicy: String
    public let localState: String
    public let blob: StoredSyncBlob
}

public struct StoredPairingCommit: Sendable {
    public let requestId: String
    public let peerDeviceId: String
    public let peerDeviceName: String
    public let peerPlatform: String
    public let peerTLSSPKISHA256: String
    public let transcriptHash: String
    public let encryptedBootstrap: Data
    public let confirmTrueSHA256: String
    public let confirmFalseSHA256: String
    public let applicantProofSHA256: String
    public let state: String // pending | committed | aborted
    public let commitExpiresAt: String
}

public struct InboundSyncApplyOutcome: Sendable {
    public let committedItems: [ClipboardItem]
    public let acks: [LANAckEntry]
    public let changedAny: Bool
    public let needRepushAny: Bool
    public let decryptionFailedAny: Bool
    public let updatedSpaceName: String?

    public init(
        committedItems: [ClipboardItem],
        acks: [LANAckEntry],
        changedAny: Bool,
        needRepushAny: Bool = false,
        decryptionFailedAny: Bool = false,
        updatedSpaceName: String? = nil
    ) {
        self.committedItems = committedItems
        self.acks = acks
        self.changedAny = changedAny
        self.needRepushAny = needRepushAny
        self.decryptionFailedAny = decryptionFailedAny
        self.updatedSpaceName = updatedSpaceName
    }
}

public enum DatabaseWriteError: Error {
    case invalidRichContent
    case sqlite(String)
}

/// Protocol Suite v3 本地存储核心（Per-Item State · 7 张同步事实表，业务查询/同步/清理分别拆至 Database+*.swift）。
public final class Database: @unchecked Sendable {
    let writeQueue = DispatchQueue(label: "com.purepaste.db.write", qos: .userInitiated)
    let readQueue = DispatchQueue(label: "com.purepaste.db.read", qos: .userInitiated)
    let cleanupGate = DispatchQueue(label: "com.purepaste.db.cleanup-gate")
    var cleanupDebounceWorkItem: DispatchWorkItem?
    var cachedStorageBytes: Int64?
    var pendingAddedBytes: Int64 = 0
    var pendingForceMeasure: Bool = false
    var pendingCleanupSettings: AppSettings?
    var pendingCleanupOnEvicted: (@Sendable () -> Void)?
    var writeDB: OpaquePointer?
    var readDB: OpaquePointer?
    let databaseURL: URL
    public let dataDir: URL

    var localDeviceId: String = ""
    var autoUploadThresholdBytes: Int64 = 10 * 1_024 * 1_024
    var syncSensitiveEnabled: Bool = false

    private static let isoLock = NSLock()
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    public init(customDataDir: URL? = nil) throws {
        if let customDataDir {
            dataDir = customDataDir
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dataDir = appSupport.appendingPathComponent("PurePaste", isDirectory: true)
        }
        for sub in ["", "images", "thumbnails", "app-icons", "files", "files/received", "files/zips", "cloud-cache"] {
            try FileManager.default.createDirectory(
                at: dataDir.appendingPathComponent(sub, isDirectory: true),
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

    public func configureSyncPolicy(deviceId: String, autoUploadMaxMB: Int, syncSensitive: Bool) {
        writeQueue.sync {
            self.localDeviceId = deviceId.lowercased()
            self.autoUploadThresholdBytes = autoUploadMaxMB <= 0 ? 0 : Int64(autoUploadMaxMB) * 1_024 * 1_024
            self.syncSensitiveEnabled = syncSensitive
        }
    }

    // MARK: - v2 → v3 无损迁移与 Schema 初始化

    private func migrate() throws {
        guard let schemaURL = Bundle.module.url(forResource: "schema", withExtension: "sql"),
              let schema = try? String(contentsOf: schemaURL, encoding: .utf8) else {
            throw databaseError("缺少权威 schema.sql 资源", connection: writeDB)
        }
        let bodySchema = schema
            .replacingOccurrences(of: "PRAGMA foreign_keys = ON;", with: "")
            .replacingOccurrences(of: "PRAGMA journal_mode = WAL;", with: "")

        let needsV3Migration = (tableExists("clipboard_items", on: writeDB) && columnExists("deleted_at", in: "clipboard_items", on: writeDB))
            || tableExists("sync_outbox", on: writeDB)
            || !tableExists("sync_items", on: writeDB)

        try execute("PRAGMA journal_mode=WAL;", on: writeDB)

        if needsV3Migration && tableExists("clipboard_items", on: writeDB) {
            try migrateFromV2ToV3(schemaBody: bodySchema)
        } else {
            // 已有 v3 库平滑升级至 7 表范式化 + 4 态强约束 + 清理 6 个冗余/死列
            try migrateV3ToNormalized7TablesIfNeeded(schemaBody: bodySchema)
            try migrateSyncItemsEntityKindSpaceIfNeeded(schemaBody: bodySchema)
            try execute(bodySchema, on: writeDB)
        }

        let now = Self.timestamp(Date())
        try execute("""
        INSERT OR IGNORE INTO sync_state (
            singleton_id, space_id, space_name, key_epoch,
            lamport_high_water, local_seq_high_water, space_reset_generation,
            storage_generation, updated_at
        ) VALUES (1, '', '', 0, 0, 0, 0, 1, '\(now)');
        CREATE TABLE IF NOT EXISTS macos_pairing_commits_v3 (
            request_id             TEXT PRIMARY KEY,
            peer_device_id         TEXT NOT NULL,
            peer_device_name       TEXT NOT NULL,
            peer_platform          TEXT NOT NULL,
            peer_tls_spki_sha256   TEXT NOT NULL,
            transcript_hash        TEXT NOT NULL,
            encrypted_bootstrap    BLOB NOT NULL,
            confirm_true_sha256    TEXT NOT NULL,
            confirm_false_sha256   TEXT NOT NULL,
            applicant_proof_sha256 TEXT NOT NULL DEFAULT '',
            state                  TEXT NOT NULL CHECK (state IN ('pending', 'committed', 'aborted')),
            commit_expires_at      TEXT NOT NULL,
            updated_at             TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_key_rotations_v3 (
            rotation_id          TEXT PRIMARY KEY,
            space_id             TEXT NOT NULL,
            from_epoch           INTEGER NOT NULL,
            to_epoch             INTEGER NOT NULL,
            body_sha256          TEXT NOT NULL,
            updated_at           TEXT NOT NULL
        );
        PRAGMA user_version = 5;
        """, on: writeDB)
        if !columnExists("applicant_proof_sha256", in: "macos_pairing_commits_v3", on: writeDB) {
            try execute("ALTER TABLE macos_pairing_commits_v3 ADD COLUMN applicant_proof_sha256 TEXT NOT NULL DEFAULT '';", on: writeDB)
        }
    }

    private func migrateSyncItemsEntityKindSpaceIfNeeded(schemaBody: String) throws {
        guard tableExists("sync_items", on: writeDB) else { return }
        var tableSQL: String?
        withStatement("SELECT sql FROM sqlite_master WHERE type='table' AND name='sync_items';", on: writeDB) { st in
            if sqlite3_step(st) == SQLITE_ROW {
                tableSQL = colOptionalText(st, 0)
            }
        }
        guard let tableSQL, !tableSQL.contains("'space'") else { return }

        // 关闭外键约束再重建 sync_items，避免 ON DELETE CASCADE 误清 sync_item_payloads / sync_item_blobs / sync_item_targets
        try execute("PRAGMA foreign_keys=OFF; PRAGMA legacy_alter_table=ON; BEGIN IMMEDIATE;", on: writeDB)
        do {
            try execute("""
            DROP INDEX IF EXISTS idx_sync_items_local_seq;
            DROP INDEX IF EXISTS idx_sync_items_item_id;
            DROP INDEX IF EXISTS idx_sync_items_needs_blob_pull;
            ALTER TABLE sync_items RENAME TO sync_items_old_space_v3;
            """, on: writeDB)
            try execute(schemaBody, on: writeDB)
            try execute("""
            INSERT INTO sync_items(
                sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                sensitive_ver_seq,sensitive_ver_device,
                local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,
                history_backfill,sync_eligible,cloud_blob_policy,local_state,needs_blob_pull,updated_at
            )
            SELECT
                sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                sensitive_ver_seq,sensitive_ver_device,
                local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,
                history_backfill,sync_eligible,cloud_blob_policy,local_state,needs_blob_pull,updated_at
            FROM sync_items_old_space_v3;
            DROP TABLE sync_items_old_space_v3;
            """, on: writeDB)
            try execute("COMMIT; PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;", on: writeDB)
        } catch {
            try? execute("ROLLBACK; PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;", on: writeDB)
            throw error
        }
    }

    private func migrateV3ToNormalized7TablesIfNeeded(schemaBody: String) throws {
        guard tableExists("sync_items", on: writeDB) else { return }
        let needsNormalization = !tableExists("sync_blobs", on: writeDB)
            || columnExists("manual_share", in: "sync_items", on: writeDB)
            || columnExists("needs_apply", in: "sync_items", on: writeDB)
            || columnExists("blob_id", in: "clipboard_items", on: writeDB)
            || columnExists("realtime_push_cursor", in: "sync_target_cursors", on: writeDB)
        guard needsNormalization else { return }

        let hasSyncEligible = columnExists("sync_eligible", in: "sync_items", on: writeDB)
        let hasManualShare = columnExists("manual_share", in: "sync_items", on: writeDB)
        let eligibleExpr: String
        if hasSyncEligible && hasManualShare {
            eligibleExpr = "CASE WHEN sync_eligible=1 OR manual_share=1 THEN 1 ELSE 0 END"
        } else if hasSyncEligible {
            eligibleExpr = "sync_eligible"
        } else {
            eligibleExpr = "CASE WHEN is_sensitive=1 THEN 0 ELSE 1 END"
        }

        try execute("PRAGMA foreign_keys=OFF; PRAGMA legacy_alter_table=ON; BEGIN IMMEDIATE;", on: writeDB)
        do {
            // 1. 重建 clipboard_items：删 blob_id，将残留 'downloading' 归 'available'
            if columnExists("blob_id", in: "clipboard_items", on: writeDB) {
                try execute("""
                DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai;
                DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au;
                DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad;
                DROP TABLE IF EXISTS clipboard_items_fts;
                DROP INDEX IF EXISTS idx_items_blob_id;
                ALTER TABLE clipboard_items RENAME TO clipboard_items_old_v3;
                """, on: writeDB)
            }

            // 2. 重建 sync_items：升级 4 态强约束，合并 manual_share 至 sync_eligible，删 needs_apply
            try execute("""
            DROP INDEX IF EXISTS idx_sync_items_local_seq;
            DROP INDEX IF EXISTS idx_sync_items_item_id;
            DROP INDEX IF EXISTS idx_sync_items_needs_work;
            ALTER TABLE sync_items RENAME TO sync_items_old_v3;
            """, on: writeDB)

            // 3. 拆分旧 sync_item_blobs 为 sync_blobs + 瘦身 sync_item_blobs
            let hasOldItemBlobs = tableExists("sync_item_blobs", on: writeDB) && !tableExists("sync_blobs", on: writeDB)
            if hasOldItemBlobs {
                try execute("""
                DROP INDEX IF EXISTS idx_sync_item_blobs_blob_id;
                ALTER TABLE sync_item_blobs RENAME TO sync_item_blobs_old_v3;
                """, on: writeDB)
            }

            // 4. 瘦身 sync_target_cursors：删死列 realtime_push_cursor / backfill_push_cursor
            let hasOldCursors = columnExists("realtime_push_cursor", in: "sync_target_cursors", on: writeDB)
            if hasOldCursors {
                try execute("ALTER TABLE sync_target_cursors RENAME TO sync_target_cursors_old_v3;", on: writeDB)
            }

            // 按最新权威 schema 创建所有新表、索引与触发器
            try execute(schemaBody, on: writeDB)

            if tableExists("clipboard_items_old_v3", on: writeDB) {
                try execute("""
                INSERT INTO clipboard_items(
                    id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
                    content_device_id,content_device_name,updated_by_device_id,
                    content,rich_content,content_hash,perceptual_hash,summary,text_char_count,
                    search_text,file_types,size_bytes,width,height,thumbnail_file,use_count,
                    is_favorite,is_pinned,is_sensitive,note,remote_file_state,platform,
                    created_at,updated_at,meta_updated_at
                )
                SELECT
                    id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
                    content_device_id,content_device_name,updated_by_device_id,
                    content,rich_content,content_hash,perceptual_hash,summary,text_char_count,
                    search_text,file_types,size_bytes,width,height,thumbnail_file,use_count,
                    is_favorite,is_pinned,is_sensitive,note,
                    CASE WHEN remote_file_state='downloading' THEN 'available' ELSE remote_file_state END,
                    platform,created_at,updated_at,meta_updated_at
                FROM clipboard_items_old_v3;
                DROP TABLE clipboard_items_old_v3;
                """, on: writeDB)
            }

            try execute("""
            INSERT INTO sync_items(
                sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                sensitive_ver_seq,sensitive_ver_device,
                local_seq,hub_rev,payload_updated_at_ms,prep_state,prep_error,
                history_backfill,sync_eligible,cloud_blob_policy,local_state,needs_blob_pull,updated_at
            )
            SELECT
                sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,is_protected,
                content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                sensitive_ver_seq,sensitive_ver_device,
                local_seq,hub_rev,payload_updated_at_ms,
                CASE WHEN prep_error IS NOT NULL AND length(prep_error) > 0 THEN 'failed' ELSE prep_state END,
                CASE WHEN prep_error IS NOT NULL AND length(prep_error) > 0 THEN prep_error ELSE NULL END,
                CASE WHEN entity_kind='group' THEN 0 ELSE history_backfill END,
                \(eligibleExpr),
                cloud_blob_policy,local_state,needs_blob_pull,updated_at
            FROM sync_items_old_v3;
            DROP TABLE sync_items_old_v3;
            """, on: writeDB)

            if hasOldItemBlobs {
                try execute("""
                INSERT OR IGNORE INTO sync_blobs(
                    blob_id,plaintext_sha256,chunk_hashes_json,plaintext_bytes,ciphertext_bytes,
                    chunk_size,chunk_count,cloud_available,updated_at
                )
                SELECT
                    blob_id,
                    MIN(plaintext_sha256),
                    COALESCE(NULLIF(MAX(CASE WHEN chunk_hashes_json <> '[]' THEN chunk_hashes_json ELSE '' END), ''), '[]'),
                    MAX(plaintext_bytes),
                    MAX(ciphertext_bytes),
                    MAX(chunk_size),
                    MAX(chunk_count),
                    MAX(cloud_available),
                    MAX(updated_at)
                FROM sync_item_blobs_old_v3
                GROUP BY blob_id;

                INSERT OR IGNORE INTO sync_item_blobs(
                    sync_key,blob_id,role,optional,is_zip,file_name,local_path,local_available,updated_at
                )
                SELECT
                    sync_key,blob_id,role,optional,is_zip,file_name,local_path,local_available,updated_at
                FROM sync_item_blobs_old_v3;
                DROP TABLE sync_item_blobs_old_v3;
                """, on: writeDB)
            }

            if hasOldCursors {
                try execute("""
                INSERT OR IGNORE INTO sync_target_cursors(target_id,synced_seq,window_high,catchup_before,updated_at)
                SELECT target_id,synced_seq,window_high,catchup_before,updated_at
                FROM sync_target_cursors_old_v3;
                DROP TABLE sync_target_cursors_old_v3;
                """, on: writeDB)
            }

            try execute("COMMIT; PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;", on: writeDB)
        } catch {
            try? execute("ROLLBACK; PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;", on: writeDB)
            throw error
        }
    }

    private func migrateFromV2ToV3(schemaBody: String) throws {
        var oldSpaceId = ""
        var oldSpaceName = ""
        var oldEpoch = 0
        var oldHighWater: Int64 = 0
        var oldStorageGen: Int64 = 1
        if tableExists("sync_state", on: writeDB) {
            if columnExists("space_id", in: "sync_state", on: writeDB) {
                withStatement("SELECT space_id, space_name, key_epoch, storage_generation FROM sync_state LIMIT 1;", on: writeDB) { st in
                    if sqlite3_step(st) == SQLITE_ROW {
                        oldSpaceId = colText(st, 0)
                        oldSpaceName = colText(st, 1)
                        oldEpoch = Int(sqlite3_column_int64(st, 2))
                        oldStorageGen = max(1, sqlite3_column_int64(st, 3))
                    }
                }
            }
            if columnExists("sender_seq_high_water", in: "sync_state", on: writeDB) {
                withStatement("SELECT COALESCE(sender_seq_high_water, 0) FROM sync_state LIMIT 1;", on: writeDB) { st in
                    if sqlite3_step(st) == SQLITE_ROW { oldHighWater = max(oldHighWater, sqlite3_column_int64(st, 0)) }
                }
            }
        }

        var oldPeers: [(String, String, String, String, Int, String?, Int?, String?, String?)] = []
        if tableExists("sync_peers", on: writeDB) {
            let hasRevoked = columnExists("revoked_at", in: "sync_peers", on: writeDB)
            let sql = hasRevoked
                ? "SELECT device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at,revoked_at FROM sync_peers;"
                : "SELECT device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at,NULL FROM sync_peers;"
            withStatement(sql, on: writeDB) { st in
                while sqlite3_step(st) == SQLITE_ROW {
                    oldPeers.append((
                        colText(st, 0), colText(st, 1), colText(st, 2), colText(st, 3),
                        max(1, Int(sqlite3_column_int64(st, 4))),
                        colOptionalText(st, 5), colOptionalInt(st, 6), colOptionalText(st, 7), colOptionalText(st, 8)
                    ))
                }
            }
        }

        struct LegacyRow {
            var id: String
            var syncKey: String
            var kind: String
            var subKind: String?
            var groupId: String?
            var sourceAppId: String?
            var sourceRevision: String
            var contentDeviceId: String
            var contentDeviceName: String
            var updatedByDeviceId: String
            var content: String
            var richContent: String?
            var contentHash: String
            var perceptualHash: String?
            var summary: String
            var textCharCount: Int
            var searchText: String?
            var fileTypes: String?
            var sizeBytes: Int64
            var width: Int?
            var height: Int?
            var thumbnailFile: String?
            var useCount: Int
            var isFavorite: Bool
            var isPinned: Bool
            var isSensitive: Bool
            var note: String?
            var platform: String
            var createdAt: String
            var updatedAt: String
            var metaUpdatedAt: String
        }

        let now = Self.timestamp(Date())
        let hasDeletedAt = columnExists("deleted_at", in: "clipboard_items", on: writeDB)
        let whereLive = hasDeletedAt ? "WHERE deleted_at IS NULL" : ""
        let hasRich = columnExists("rich_content", in: "clipboard_items", on: writeDB)
        var dedupBySyncKey: [String: LegacyRow] = [:]

        let itemSQL = """
        SELECT id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
               content_device_id,content_device_name,updated_by_device_id,
               content,\(hasRich ? "rich_content" : "NULL"),content_hash,perceptual_hash,
               COALESCE(summary,''),COALESCE(text_char_count,0),search_text,file_types,
               COALESCE(size_bytes,0),width,height,thumbnail_file,COALESCE(use_count,0),
               is_favorite,is_pinned,is_sensitive,note,platform,created_at,updated_at,meta_updated_at
        FROM clipboard_items \(whereLive)
        ORDER BY updated_at DESC, id DESC;
        """
        withStatement(itemSQL, on: writeDB) { st in
            while sqlite3_step(st) == SQLITE_ROW {
                let kind = colText(st, 2)
                var subKind = colOptionalText(st, 3)
                let content = colText(st, 10)
                var rich = colOptionalText(st, 11)
                if kind == "text" && (subKind == "html" || subKind == "rtf") {
                    if rich?.isEmpty ?? true { subKind = nil; rich = nil }
                } else {
                    rich = nil
                }
                let rawHash = colText(st, 12)
                let unifiedHash: String
                let detSyncKey: String
                switch kind {
                case "text":
                    unifiedHash = SyncCrypto.textContentHash(content)
                    detSyncKey = SyncCrypto.textSyncKey(contentHash: unifiedHash)
                case "image":
                    unifiedHash = rawHash.count == 64 ? rawHash.lowercased() : SyncCrypto.sha256Hex(Data(content.utf8))
                    detSyncKey = SyncCrypto.imageSyncKey(contentHash: unifiedHash)
                default:
                    unifiedHash = rawHash
                    detSyncKey = colText(st, 1)
                }
                let createdAt = Self.parseTimestamp(colText(st, 28)) != nil ? colText(st, 28) : now
                let updatedAt = Self.parseTimestamp(colText(st, 29)) != nil ? colText(st, 29) : createdAt
                let metaAt = Self.parseTimestamp(colText(st, 30)) != nil ? colText(st, 30) : updatedAt
                let platRaw = colText(st, 27)
                let plat = ["macos", "windows", "android"].contains(platRaw) ? platRaw : "macos"
                let candidate = LegacyRow(
                    id: colText(st, 0), syncKey: detSyncKey, kind: kind, subKind: subKind,
                    groupId: colOptionalText(st, 4), sourceAppId: colOptionalText(st, 5),
                    sourceRevision: colText(st, 6), contentDeviceId: colText(st, 7),
                    contentDeviceName: colText(st, 8), updatedByDeviceId: colText(st, 9),
                    content: content, richContent: rich, contentHash: unifiedHash,
                    perceptualHash: colOptionalText(st, 13), summary: colText(st, 14),
                    textCharCount: max(0, Int(sqlite3_column_int64(st, 15))),
                    searchText: colOptionalText(st, 16), fileTypes: colOptionalText(st, 17),
                    sizeBytes: max(0, sqlite3_column_int64(st, 18)),
                    width: colOptionalInt(st, 19), height: colOptionalInt(st, 20),
                    thumbnailFile: colOptionalText(st, 21),
                    useCount: max(0, Int(sqlite3_column_int64(st, 22))),
                    isFavorite: sqlite3_column_int(st, 23) != 0,
                    isPinned: sqlite3_column_int(st, 24) != 0,
                    isSensitive: sqlite3_column_int(st, 25) != 0,
                    note: colOptionalText(st, 26), platform: plat,
                    createdAt: createdAt, updatedAt: updatedAt, metaUpdatedAt: metaAt
                )
                if var existing = dedupBySyncKey[detSyncKey] {
                    existing.createdAt = min(existing.createdAt, candidate.createdAt)
                    existing.updatedAt = max(existing.updatedAt, candidate.updatedAt)
                    existing.useCount = max(existing.useCount, candidate.useCount)
                    existing.isFavorite = existing.isFavorite || candidate.isFavorite
                    existing.isPinned = existing.isPinned || candidate.isPinned
                    existing.isSensitive = existing.isSensitive || candidate.isSensitive
                    if existing.note == nil { existing.note = candidate.note }
                    if existing.groupId == nil { existing.groupId = candidate.groupId }
                    if existing.richContent == nil, let r = candidate.richContent, let sk = candidate.subKind {
                        existing.subKind = sk
                        existing.richContent = r
                    }
                    dedupBySyncKey[detSyncKey] = existing
                } else {
                    dedupBySyncKey[detSyncKey] = candidate
                }
            }
        }

        var liveGroups: [(String, String, String, Bool, Int, String, String)] = []
        if tableExists("clipboard_groups", on: writeDB) {
            let gHasDel = columnExists("deleted_at", in: "clipboard_groups", on: writeDB)
            let gSQL = "SELECT id,name,icon,is_hidden,sort_order,created_at,updated_at FROM clipboard_groups \(gHasDel ? "WHERE deleted_at IS NULL" : "");"
            withStatement(gSQL, on: writeDB) { st in
                while sqlite3_step(st) == SQLITE_ROW {
                    let c = Self.parseTimestamp(colText(st, 5)) != nil ? colText(st, 5) : now
                    let u = Self.parseTimestamp(colText(st, 6)) != nil ? colText(st, 6) : c
                    liveGroups.append((
                        colText(st, 0), colText(st, 1), colText(st, 2),
                        sqlite3_column_int(st, 3) != 0, Int(sqlite3_column_int64(st, 4)), c, u
                    ))
                }
            }
        }

        try execute("PRAGMA foreign_keys=OFF; PRAGMA legacy_alter_table=ON; BEGIN IMMEDIATE;", on: writeDB)
        do {
            let dropNames = [
                "clipboard_items_fts", "clipboard_items", "clipboard_groups",
                "sync_blob_transfers", "sync_item_peer_facts", "sync_item_facts",
                "sync_inbound_receipts", "sync_outbox_deliveries", "sync_outbox",
                "sync_peers", "sync_state",
                "sync_items", "sync_item_payloads", "sync_item_blobs", "sync_blobs",
                "sync_item_targets", "sync_target_cursors", "sync_removed_peers",
                "macos_source_icon_queue", "macos_source_icon_routes_v2",
                "macos_pending_apply_acks_v2", "macos_inbound_blob_bindings",
                "macos_blob_transfer_kinds", "macos_post_ack_publish_intents_v3",
                "macos_post_ack_publish_events_v4", "macos_blob_route_jobs_v3",
                "macos_pairing_commits", "macos_pairing_request_state_v2",
                "macos_pairing_rate_limits_v2", "macos_pairing_applicant_confirms_v2"
            ]
            for tbl in dropNames {
                try execute("DROP TABLE IF EXISTS \(tbl);", on: writeDB)
            }
            try execute("""
            DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai;
            DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au;
            DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad;
            """, on: writeDB)

            try execute(schemaBody, on: writeDB)

            let validOldSpace = !oldSpaceId.isEmpty && UUID(uuidString: oldSpaceId) != nil && oldEpoch >= 1
            var lamportSeq = max(oldHighWater, 1)
            var localSeq: Int64 = 0

            for g in liveGroups {
                try withThrowingStatement("""
                INSERT OR IGNORE INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?);
                """, on: writeDB) { st in
                    bindText(st, 1, g.0); bindText(st, 2, g.1); bindText(st, 3, g.2)
                    sqlite3_bind_int(st, 4, g.3 ? 1 : 0); sqlite3_bind_int64(st, 5, Int64(g.4))
                    bindText(st, 6, g.5); bindText(st, 7, g.6); try requireDone(st)
                }
                lamportSeq += 1
                localSeq += 1
                try withThrowingStatement("""
                INSERT OR IGNORE INTO sync_items(
                    sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,sync_eligible,is_protected,
                    content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                    local_seq,hub_rev,payload_updated_at_ms,prep_state,history_backfill,updated_at
                ) VALUES(?,'group',?,NULL,'local',1,0,1,1,?,'migrated',?,'migrated',?,0,?,'pending_state',0,?);
                """, on: writeDB) { st in
                    bindText(st, 1, g.0); bindText(st, 2, g.0)
                    sqlite3_bind_int64(st, 3, lamportSeq); sqlite3_bind_int64(st, 4, lamportSeq)
                    sqlite3_bind_int64(st, 5, localSeq); sqlite3_bind_int64(st, 6, Self.nowMs())
                    bindText(st, 7, now); try requireDone(st)
                }
            }

            for row in dedupBySyncKey.values {
                try withThrowingStatement("""
                INSERT OR IGNORE INTO clipboard_items(
                    id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
                    content_device_id,content_device_name,updated_by_device_id,
                    content,rich_content,content_hash,perceptual_hash,summary,text_char_count,
                    search_text,file_types,size_bytes,width,height,thumbnail_file,use_count,
                    is_favorite,is_pinned,is_sensitive,note,remote_file_state,platform,
                    created_at,updated_at,meta_updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,NULL,?,?,?,?);
                """, on: writeDB) { st in
                    bindText(st, 1, row.id); bindText(st, 2, row.syncKey); bindText(st, 3, row.kind)
                    bindOptionalText(st, 4, row.subKind); bindOptionalText(st, 5, row.groupId)
                    bindOptionalText(st, 6, row.sourceAppId); bindText(st, 7, row.sourceRevision)
                    bindText(st, 8, row.contentDeviceId); bindText(st, 9, row.contentDeviceName)
                    bindText(st, 10, row.updatedByDeviceId); bindText(st, 11, row.content)
                    bindOptionalText(st, 12, row.richContent); bindText(st, 13, row.contentHash)
                    bindOptionalText(st, 14, row.perceptualHash); bindText(st, 15, row.summary)
                    sqlite3_bind_int64(st, 16, Int64(row.textCharCount))
                    bindOptionalText(st, 17, row.searchText); bindOptionalText(st, 18, row.fileTypes)
                    sqlite3_bind_int64(st, 19, row.sizeBytes)
                    bindOptionalInt(st, 20, row.width); bindOptionalInt(st, 21, row.height)
                    bindOptionalText(st, 22, row.thumbnailFile); sqlite3_bind_int64(st, 23, Int64(row.useCount))
                    sqlite3_bind_int(st, 24, row.isFavorite ? 1 : 0)
                    sqlite3_bind_int(st, 25, row.isPinned ? 1 : 0)
                    sqlite3_bind_int(st, 26, row.isSensitive ? 1 : 0)
                    bindOptionalText(st, 27, row.note); bindText(st, 28, row.platform)
                    bindText(st, 29, row.createdAt); bindText(st, 30, row.updatedAt); bindText(st, 31, row.metaUpdatedAt)
                    try requireDone(st)
                }
                lamportSeq += 1
                localSeq += 1
                let prepState = row.kind == "files" ? "pending_content" : "pending_state"
                let localState = row.kind == "files" ? "external" : "managed"
                let isProt = (row.isPinned || row.isFavorite) ? 1 : 0
                let eligible = row.isSensitive ? 0 : 1
                try withThrowingStatement("""
                INSERT OR IGNORE INTO sync_items(
                    sync_key,entity_kind,item_id,item_key,origin,is_present,is_sensitive,sync_eligible,is_protected,
                    content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
                    favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
                    note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
                    sensitive_ver_seq,sensitive_ver_device,
                    local_seq,hub_rev,payload_updated_at_ms,prep_state,history_backfill,
                    cloud_blob_policy,local_state,updated_at
                ) VALUES(?,'item',?,NULL,'local',1,?,?,?,
                    ?,?,?,?,?,?,?,?,?,?,?,?,?,?,
                    ?,0,?,?,1,'auto',?,?);
                """, on: writeDB) { st in
                    bindText(st, 1, row.syncKey); bindText(st, 2, row.id)
                    sqlite3_bind_int(st, 3, row.isSensitive ? 1 : 0)
                    sqlite3_bind_int(st, 4, Int32(eligible))
                    sqlite3_bind_int(st, 5, Int32(isProt))
                    let dev = row.contentDeviceId
                    for i in stride(from: 6, through: 18, by: 2) {
                        sqlite3_bind_int64(st, Int32(i), lamportSeq)
                        bindText(st, Int32(i + 1), dev)
                    }
                    sqlite3_bind_int64(st, 20, localSeq)
                    sqlite3_bind_int64(st, 21, Self.nowMs())
                    bindText(st, 22, prepState)
                    bindText(st, 23, localState)
                    bindText(st, 24, now)
                    try requireDone(st)
                }
            }

            for p in oldPeers {
                try withThrowingStatement("""
                INSERT OR IGNORE INTO sync_peers(device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at)
                VALUES(?,?,?,?,?,?,?,?);
                """, on: writeDB) { st in
                    bindText(st, 1, p.0); bindText(st, 2, p.1); bindText(st, 3, p.2)
                    bindText(st, 4, p.3); sqlite3_bind_int64(st, 5, Int64(p.4))
                    bindOptionalText(st, 6, p.5); bindOptionalInt(st, 7, p.6)
                    bindOptionalText(st, 8, p.7.flatMap { Self.parseTimestamp($0) != nil ? $0 : nil })
                    try requireDone(st)
                }
                if let rev = p.8, let revDate = Self.parseTimestamp(rev) {
                    try withThrowingStatement("""
                    INSERT OR IGNORE INTO sync_removed_peers(device_id,tls_spki_sha256,removed_at_ms,restored_at_ms,updated_at)
                    VALUES(?,?,?,NULL,?);
                    """, on: writeDB) { st in
                        bindText(st, 1, p.0); bindText(st, 2, p.3)
                        sqlite3_bind_int64(st, 3, Int64(revDate.timeIntervalSince1970 * 1000))
                        bindText(st, 4, now); try requireDone(st)
                    }
                }
            }

            try withThrowingStatement("""
            INSERT OR REPLACE INTO sync_state(
                singleton_id,space_id,space_name,key_epoch,lamport_high_water,local_seq_high_water,
                space_reset_generation,storage_generation,updated_at
            ) VALUES(1,?,?,?,?,?,0,?,?);
            """, on: writeDB) { st in
                bindText(st, 1, validOldSpace ? oldSpaceId.lowercased() : "")
                bindText(st, 2, validOldSpace ? oldSpaceName : "")
                sqlite3_bind_int64(st, 3, Int64(validOldSpace ? oldEpoch : 0))
                sqlite3_bind_int64(st, 4, lamportSeq)
                sqlite3_bind_int64(st, 5, localSeq)
                sqlite3_bind_int64(st, 6, oldStorageGen)
                bindText(st, 7, now)
                try requireDone(st)
            }

            try execute("COMMIT; PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;", on: writeDB)
        } catch {
            try? execute("ROLLBACK; PRAGMA legacy_alter_table=OFF; PRAGMA foreign_keys=ON;", on: writeDB)
            throw error
        }
    }

    // MARK: - 设置持久化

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
        decoded.storageCleanupTriggerPercent = max(50, min(100, decoded.storageCleanupTriggerPercent))
        decoded.storageCleanupTargetPercent = max(10, min(decoded.storageCleanupTriggerPercent - 1, decoded.storageCleanupTargetPercent))
        if decoded.retention.unit == .forever && decoded.retentionDays > 0 {
            decoded.retention = RetentionPolicy(value: decoded.retentionDays, unit: .days)
            decoded.retentionDays = 0
        }
        if decoded.retention.unit != .forever && decoded.retention.value <= 0 {
            decoded.retention.value = 30
        }
        return decoded
    }

    public func saveSettings(_ settings: AppSettings) {
        try? saveSettingsChecked(settings)
    }

    public func saveSettingsChecked(_ settings: AppSettings) throws {
        let data = try JSONEncoder().encode(settings)
        try data.write(to: dataDir.appendingPathComponent("settings.json"), options: .atomic)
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

    // MARK: - 共享底层辅助（供 Database+*.swift 扩展使用）

    func insertClipboardItemRowUnlocked(_ item: ClipboardItem) throws {
        try withThrowingStatement("""
        INSERT INTO clipboard_items(
            id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
            content_device_id,content_device_name,updated_by_device_id,
            content,rich_content,content_hash,perceptual_hash,summary,text_char_count,
            search_text,file_types,size_bytes,width,height,thumbnail_file,use_count,
            is_favorite,is_pinned,is_sensitive,note,remote_file_state,platform,
            created_at,updated_at,meta_updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """, on: writeDB) { st in
            bindText(st, 1, item.id); bindText(st, 2, item.syncKey); bindText(st, 3, item.kind.rawValue)
            bindOptionalText(st, 4, item.subKind?.rawValue); bindOptionalText(st, 5, item.groupId)
            bindOptionalText(st, 6, item.sourceAppId); bindText(st, 7, item.sourceRevision)
            bindText(st, 8, item.contentDeviceId); bindText(st, 9, item.contentDeviceName)
            bindText(st, 10, item.updatedByDeviceId); bindText(st, 11, item.content)
            bindOptionalText(st, 12, item.richContent); bindText(st, 13, item.contentHash)
            bindOptionalText(st, 14, item.perceptualHash); bindText(st, 15, item.summary)
            sqlite3_bind_int64(st, 16, Int64(max(0, item.textCharCount)))
            bindOptionalText(st, 17, item.searchText); bindOptionalText(st, 18, item.fileTypes)
            sqlite3_bind_int64(st, 19, max(0, item.sizeBytes))
            bindOptionalInt(st, 20, item.width); bindOptionalInt(st, 21, item.height)
            bindOptionalText(st, 22, item.thumbnailFile); sqlite3_bind_int64(st, 23, Int64(max(0, item.useCount)))
            sqlite3_bind_int(st, 24, item.isFavorite ? 1 : 0); sqlite3_bind_int(st, 25, item.isPinned ? 1 : 0)
            sqlite3_bind_int(st, 26, item.isSensitive ? 1 : 0); bindOptionalText(st, 27, item.note)
            bindOptionalText(st, 28, item.remoteFileState)
            bindText(st, 29, item.platform); bindText(st, 30, Self.timestamp(item.createdAt))
            bindText(st, 31, Self.timestamp(item.updatedAt)); bindText(st, 32, Self.timestamp(item.metaUpdatedAt))
            try requireDone(st)
        }
    }

    func loadItemBySyncKeyUnlocked(syncKey: String) -> ClipboardItem? {
        var out: ClipboardItem?
        withStatement("""
        SELECT i.id,i.sync_key,i.kind,i.sub_kind,i.group_id,
          i.source_app_id,a.name,a.icon_hash,COALESCE(a.accent_start,'#2563EB'),COALESCE(a.accent_end,'#3B82F6'),
          i.source_revision,i.content_device_id,i.content_device_name,i.updated_by_device_id,
          i.content,i.rich_content,i.content_hash,i.perceptual_hash,COALESCE(i.summary,''),i.text_char_count,
          i.search_text,i.file_types,i.size_bytes,i.width,i.height,i.thumbnail_file,
          i.use_count,i.is_favorite,i.is_pinned,i.is_sensitive,i.note,i.remote_file_state,
          i.platform,i.created_at,i.updated_at,i.meta_updated_at
        FROM clipboard_items i
        LEFT JOIN clipboard_apps a ON a.id=i.source_app_id
        WHERE i.sync_key=? LIMIT 1;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey)
            if sqlite3_step(st) == SQLITE_ROW {
                out = ClipboardItem(
                    id: colText(st, 0), syncKey: colText(st, 1),
                    kind: ClipboardKind(rawValue: colText(st, 2)) ?? .text,
                    subKind: colOptionalText(st, 3).flatMap(ClipboardSubKind.init(rawValue:)),
                    groupId: colOptionalText(st, 4), sourceAppId: colOptionalText(st, 5),
                    sourceAppName: colOptionalText(st, 6), sourceAppIconHash: colOptionalText(st, 7),
                    sourceAppAccentStart: colText(st, 8), sourceAppAccentEnd: colText(st, 9),
                    sourceRevision: colText(st, 10), contentDeviceId: colText(st, 11),
                    contentDeviceName: colText(st, 12), updatedByDeviceId: colText(st, 13),
                    content: colText(st, 14), richContent: colOptionalText(st, 15),
                    contentHash: colText(st, 16), perceptualHash: colOptionalText(st, 17),
                    summary: colText(st, 18), textCharCount: Int(sqlite3_column_int64(st, 19)),
                    searchText: colOptionalText(st, 20), fileTypes: colOptionalText(st, 21),
                    sizeBytes: sqlite3_column_int64(st, 22), width: colOptionalInt(st, 23),
                    height: colOptionalInt(st, 24), thumbnailFile: colOptionalText(st, 25),
                    useCount: Int(sqlite3_column_int64(st, 26)),
                    isFavorite: sqlite3_column_int(st, 27) != 0,
                    isPinned: sqlite3_column_int(st, 28) != 0,
                    isSensitive: sqlite3_column_int(st, 29) != 0,
                    note: colOptionalText(st, 30),
                    remoteFileState: colOptionalText(st, 31), platform: colText(st, 32),
                    createdAt: Self.date(colText(st, 33)), updatedAt: Self.date(colText(st, 34)),
                    metaUpdatedAt: Self.date(colText(st, 35)), deletedAt: nil, syncFacts: .empty
                )
            }
        }
        return out
    }

    func loadSnapshotItemBodyUnlocked(syncKey: String) -> SnapshotItemBody? {
        guard let item = loadItemBySyncKeyUnlocked(syncKey: syncKey) else { return nil }
        var sourceApp: SnapshotSourceApp? = nil
        if let appId = item.sourceAppId, let appName = item.sourceAppName {
            sourceApp = SnapshotSourceApp(
                id: appId, name: appName, platform: item.platform,
                iconHash: item.sourceAppIconHash, accentStart: item.sourceAppAccentStart, accentEnd: item.sourceAppAccentEnd
            )
        }
        let safeContent = item.kind == .text ? item.content : ""
        return SnapshotItemBody(
            kind: item.kind.rawValue, subKind: item.subKind?.rawValue, groupId: item.groupId,
            sourceApp: sourceApp, contentDeviceId: item.contentDeviceId,
            contentDeviceName: item.contentDeviceName, updatedByDeviceId: item.updatedByDeviceId,
            content: safeContent, searchText: item.searchText, richContent: item.richContent,
            contentHash: item.contentHash, summary: item.summary, textCharCount: item.textCharCount,
            fileTypes: item.fileTypes, sizeBytes: item.sizeBytes, width: item.width, height: item.height,
            useCount: item.useCount, isFavorite: item.isFavorite, isPinned: item.isPinned,
            isSensitive: item.isSensitive, note: item.note, platform: item.platform,
            createdAt: Self.timestamp(item.createdAt), updatedAt: Self.timestamp(item.updatedAt),
            metaUpdatedAt: Self.timestamp(item.metaUpdatedAt)
        )
    }

    func loadGroupBodyUnlocked(groupId: String) -> SnapshotGroupBody? {
        var out: SnapshotGroupBody?
        withStatement("SELECT id,name,icon,is_hidden,sort_order,created_at,updated_at FROM clipboard_groups WHERE id=? LIMIT 1;", on: writeDB) { st in
            bindText(st, 1, groupId)
            if sqlite3_step(st) == SQLITE_ROW {
                out = SnapshotGroupBody(
                    id: colText(st, 0), name: colText(st, 1), icon: colText(st, 2),
                    isHidden: sqlite3_column_int(st, 3) != 0, sortOrder: Int(sqlite3_column_int64(st, 4)),
                    createdAt: colText(st, 5), updatedAt: colText(st, 6)
                )
            }
        }
        return out
    }

    func loadLocalItemSnapshotUnlocked(syncKey: String) -> ItemSnapshotPayload? {
        var present = false
        var versions: CRDTItemVersions?
        withStatement("""
        SELECT is_present,
               content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
               favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
               note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
               sensitive_ver_seq,sensitive_ver_device
        FROM sync_items WHERE sync_key=? AND entity_kind='item' LIMIT 1;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey)
            if sqlite3_step(st) == SQLITE_ROW {
                present = sqlite3_column_int(st, 0) != 0
                versions = CRDTItemVersions(
                    content: .init(seq: sqlite3_column_int64(st, 1), deviceId: colText(st, 2)),
                    presence: .init(seq: sqlite3_column_int64(st, 3), deviceId: colText(st, 4)),
                    favorite: .init(seq: sqlite3_column_int64(st, 5), deviceId: colText(st, 6)),
                    pinned: .init(seq: sqlite3_column_int64(st, 7), deviceId: colText(st, 8)),
                    note: .init(seq: sqlite3_column_int64(st, 9), deviceId: colText(st, 10)),
                    groupRef: .init(seq: sqlite3_column_int64(st, 11), deviceId: colText(st, 12)),
                    sensitive: .init(seq: sqlite3_column_int64(st, 13), deviceId: colText(st, 14))
                )
            }
        }
        guard let versions else { return nil }
        if !present {
            return ItemSnapshotPayload(syncKey: syncKey, isPresent: false, versions: versions, item: nil, blobs: [])
        }
        let body = loadSnapshotItemBodyUnlocked(syncKey: syncKey)
        let blobs = loadBlobsForSyncKeyUnlocked(syncKey: syncKey).map {
            SnapshotBlobDescriptor(
                blobId: $0.blobId, role: $0.role, optional: $0.optional,
                plaintextSHA256: $0.plaintextSHA256, plaintextBytes: $0.plaintextBytes,
                ciphertextBytes: $0.ciphertextBytes, chunkSize: $0.chunkSize,
                chunkCount: $0.chunkCount, isZip: $0.isZip, fileName: $0.fileName
            )
        }.sorted { $0.blobId < $1.blobId }
        return ItemSnapshotPayload(syncKey: syncKey, isPresent: body != nil, versions: versions, item: body, blobs: blobs)
    }

    func loadGroupVersionsUnlocked(syncKey: String) -> (isPresent: Bool, versions: CRDTGroupVersions, localSeq: Int64)? {
        var out: (Bool, CRDTGroupVersions, Int64)?
        withStatement("""
        SELECT is_present, content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device, local_seq
        FROM sync_items WHERE sync_key=? AND entity_kind='group' LIMIT 1;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey)
            if sqlite3_step(st) == SQLITE_ROW {
                out = (
                    sqlite3_column_int(st, 0) != 0,
                    CRDTGroupVersions(
                        content: .init(seq: sqlite3_column_int64(st, 1), deviceId: colText(st, 2)),
                        presence: .init(seq: sqlite3_column_int64(st, 3), deviceId: colText(st, 4))
                    ),
                    sqlite3_column_int64(st, 5)
                )
            }
        }
        return out
    }

    func loadSpaceVersionsUnlocked(syncKey: String) -> (versions: CRDTGroupVersions, localSeq: Int64)? {
        var out: (CRDTGroupVersions, Int64)?
        withStatement("""
        SELECT content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device, local_seq
        FROM sync_items WHERE sync_key=? AND entity_kind='space' LIMIT 1;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey)
            if sqlite3_step(st) == SQLITE_ROW {
                out = (
                    CRDTGroupVersions(
                        content: .init(seq: sqlite3_column_int64(st, 0), deviceId: colText(st, 1)),
                        presence: .init(seq: sqlite3_column_int64(st, 2), deviceId: colText(st, 3))
                    ),
                    sqlite3_column_int64(st, 4)
                )
            }
        }
        return out
    }

    func loadSyncItemLocalSeqUnlocked(syncKey: String) -> Int64 {
        var seq: Int64 = 0
        withStatement("SELECT local_seq FROM sync_items WHERE sync_key=?;", on: writeDB) { st in
            bindText(st, 1, syncKey)
            if sqlite3_step(st) == SQLITE_ROW { seq = sqlite3_column_int64(st, 0) }
        }
        return seq
    }

    /// 检查本机是否已持有可直接复用的就绪密文快照（prep_state='ready'、local_seq>0 且 epoch 匹配）。
    func hasReadyLocalPayloadUnlocked(syncKey: String, keyEpoch: Int) -> Bool {
        var ready = false
        withStatement("""
        SELECT 1 FROM sync_items si
        JOIN sync_item_payloads p ON p.sync_key=si.sync_key
        WHERE si.sync_key=? AND si.prep_state='ready' AND si.local_seq>0 AND p.key_epoch=?
        LIMIT 1;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey)
            sqlite3_bind_int64(st, 2, Int64(keyEpoch))
            if sqlite3_step(st) == SQLITE_ROW { ready = true }
        }
        return ready
    }

    func loadSyncItemSensitiveFlagsUnlocked(syncKey: String) -> (isPresent: Bool, isSensitive: Bool, syncEligible: Bool)? {
        var out: (Bool, Bool, Bool)?
        withStatement("SELECT is_present, is_sensitive, sync_eligible FROM sync_items WHERE sync_key=?;", on: writeDB) { st in
            bindText(st, 1, syncKey)
            if sqlite3_step(st) == SQLITE_ROW {
                out = (
                    sqlite3_column_int(st, 0) != 0,
                    sqlite3_column_int(st, 1) != 0,
                    sqlite3_column_int(st, 2) != 0
                )
            }
        }
        return out
    }

    func findSyncKeyByItemKeyUnlocked(_ itemKey: String) -> String? {
        var out: String?
        withStatement("SELECT sync_key FROM sync_items WHERE item_key=? LIMIT 1;", on: writeDB) { st in
            bindText(st, 1, itemKey)
            if sqlite3_step(st) == SQLITE_ROW { out = colText(st, 0) }
        }
        return out
    }

    func loadBlobsForSyncKeyUnlocked(syncKey: String) -> [StoredSyncBlob] {
        var out: [StoredSyncBlob] = []
        withStatement("""
        SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
               sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
               b.local_path,sb.cloud_available,b.local_available
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id=b.blob_id
        WHERE b.sync_key=?;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey)
            while sqlite3_step(st) == SQLITE_ROW { out.append(readSyncBlobRow(st)) }
        }
        return out
    }

    func loadBlobsReadUnlocked(syncKey: String) -> [StoredSyncBlob] {
        var out: [StoredSyncBlob] = []
        withStatement("""
        SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
               sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
               b.local_path,sb.cloud_available,b.local_available
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id=b.blob_id
        WHERE b.sync_key=?;
        """, on: readDB) { st in
            bindText(st, 1, syncKey)
            while sqlite3_step(st) == SQLITE_ROW { out.append(readSyncBlobRow(st)) }
        }
        return out
    }

    func readSyncBlobRow(_ st: OpaquePointer) -> StoredSyncBlob {
        let hashesJSON = colText(st, 5)
        let hashes = (try? JSONDecoder().decode([String].self, from: Data(hashesJSON.utf8))) ?? []
        return StoredSyncBlob(
            syncKey: colText(st, 0), blobId: colText(st, 1), role: colText(st, 2),
            optional: sqlite3_column_int(st, 3) != 0,
            plaintextSHA256: colText(st, 4), chunkHashes: hashes,
            plaintextBytes: sqlite3_column_int64(st, 6), ciphertextBytes: sqlite3_column_int64(st, 7),
            chunkSize: Int(sqlite3_column_int64(st, 8)), chunkCount: Int(sqlite3_column_int64(st, 9)),
            isZip: sqlite3_column_int(st, 10) != 0, fileName: colOptionalText(st, 11),
            localPath: colOptionalText(st, 12),
            cloudAvailable: sqlite3_column_int(st, 13) != 0,
            localAvailable: sqlite3_column_int(st, 14) != 0
        )
    }

    func readPendingBlobWorkRow(_ st: OpaquePointer) -> PendingBlobWork {
        let hashesJSON = colText(st, 9)
        let hashes = (try? JSONDecoder().decode([String].self, from: Data(hashesJSON.utf8))) ?? []
        let blob = StoredSyncBlob(
            syncKey: colText(st, 0), blobId: colText(st, 5), role: colText(st, 6),
            optional: sqlite3_column_int(st, 7) != 0, plaintextSHA256: colText(st, 8),
            chunkHashes: hashes, plaintextBytes: sqlite3_column_int64(st, 10),
            ciphertextBytes: sqlite3_column_int64(st, 11), chunkSize: Int(sqlite3_column_int64(st, 12)),
            chunkCount: Int(sqlite3_column_int64(st, 13)), isZip: sqlite3_column_int(st, 14) != 0,
            fileName: colOptionalText(st, 15), localPath: colOptionalText(st, 16),
            cloudAvailable: sqlite3_column_int(st, 17) != 0,
            localAvailable: sqlite3_column_int(st, 18) != 0
        )
        return PendingBlobWork(
            syncKey: colText(st, 0), itemKey: colOptionalText(st, 1),
            origin: colText(st, 2), cloudBlobPolicy: colText(st, 3),
            localState: colText(st, 4), blob: blob
        )
    }

    /// 范式化写入：先 upsert 全局实体 sync_blobs（仅 Hub 权威来源覆写 cloud_available），再写卡片关联 sync_item_blobs。
    /// 若 Hub 权威来源将某 Blob 从云端可用(1)降级为不可用(0)（淘汰/过期），原子将引用条目的 cloud_blob_policy 降级为 defer 防止重传复活风暴。
    func upsertSyncBlobUnlocked(_ blob: StoredSyncBlob, syncKey: String, authoritativeCloud: Bool = false, now: String) throws {
        var wasCloudAvailable = false
        if authoritativeCloud && !blob.cloudAvailable {
            withStatement("SELECT cloud_available FROM sync_blobs WHERE blob_id=?;", on: writeDB) { st in
                bindText(st, 1, blob.blobId)
                if sqlite3_step(st) == SQLITE_ROW { wasCloudAvailable = sqlite3_column_int(st, 0) != 0 }
            }
        }
        let hashesJSON = (try? String(data: JSONEncoder().encode(blob.chunkHashes), encoding: .utf8)) ?? "[]"
        try withThrowingStatement("""
        INSERT INTO sync_blobs(
            blob_id,plaintext_sha256,chunk_hashes_json,plaintext_bytes,ciphertext_bytes,
            chunk_size,chunk_count,cloud_available,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(blob_id) DO UPDATE SET
            chunk_hashes_json=CASE WHEN excluded.chunk_hashes_json<>'[]' THEN excluded.chunk_hashes_json ELSE sync_blobs.chunk_hashes_json END,
            ciphertext_bytes=MAX(sync_blobs.ciphertext_bytes,excluded.ciphertext_bytes),
            cloud_available=CASE WHEN ?=1 THEN excluded.cloud_available ELSE sync_blobs.cloud_available END,
            updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, blob.blobId); bindText(st, 2, blob.plaintextSHA256); bindText(st, 3, hashesJSON)
            sqlite3_bind_int64(st, 4, blob.plaintextBytes); sqlite3_bind_int64(st, 5, blob.ciphertextBytes)
            sqlite3_bind_int64(st, 6, Int64(blob.chunkSize)); sqlite3_bind_int64(st, 7, Int64(max(1, blob.chunkCount)))
            sqlite3_bind_int(st, 8, (authoritativeCloud && blob.cloudAvailable) ? 1 : 0)
            bindText(st, 9, now); sqlite3_bind_int(st, 10, authoritativeCloud ? 1 : 0)
            try requireDone(st)
        }
        if wasCloudAvailable {
            try downgradeCloudEvictedBlobUnlocked(blobId: blob.blobId, now: now)
        }

        // 来源应用图标若本地已有缓存，直接复用路径并置 local_available=1，避免跨卡重复下载
        var effectiveLocalPath = blob.localPath
        var effectiveLocalAvailable = blob.localAvailable
        if !effectiveLocalAvailable, blob.role == "source_icon" {
            let iconPath = dataDir.appendingPathComponent("app-icons/\(blob.plaintextSHA256).png").path
            if FileManager.default.fileExists(atPath: iconPath) {
                effectiveLocalPath = iconPath
                effectiveLocalAvailable = true
            }
        }

        try withThrowingStatement("""
        INSERT INTO sync_item_blobs(
            sync_key,blob_id,role,optional,is_zip,file_name,local_path,local_available,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(sync_key,blob_id) DO UPDATE SET
            is_zip=excluded.is_zip,
            file_name=COALESCE(excluded.file_name,sync_item_blobs.file_name),
            local_path=COALESCE(excluded.local_path,sync_item_blobs.local_path),
            local_available=MAX(sync_item_blobs.local_available,excluded.local_available),
            updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey); bindText(st, 2, blob.blobId); bindText(st, 3, blob.role)
            sqlite3_bind_int(st, 4, blob.optional ? 1 : 0); sqlite3_bind_int(st, 5, blob.isZip ? 1 : 0)
            bindOptionalText(st, 6, blob.fileName); bindOptionalText(st, 7, effectiveLocalPath)
            sqlite3_bind_int(st, 8, effectiveLocalAvailable ? 1 : 0); bindText(st, 9, now)
            try requireDone(st)
        }
    }

    func setBlobCloudAvailableUnlocked(blobId: String, available: Bool, now: String) throws {
        var wasCloudAvailable = false
        if !available {
            withStatement("SELECT cloud_available FROM sync_blobs WHERE blob_id=?;", on: writeDB) { st in
                bindText(st, 1, blobId)
                if sqlite3_step(st) == SQLITE_ROW { wasCloudAvailable = sqlite3_column_int(st, 0) != 0 }
            }
        }
        try withThrowingStatement("UPDATE sync_blobs SET cloud_available=?, updated_at=? WHERE blob_id=?;", on: writeDB) { st in
            sqlite3_bind_int(st, 1, available ? 1 : 0); bindText(st, 2, now); bindText(st, 3, blobId)
            try requireDone(st)
        }
        if wasCloudAvailable && !available {
            try downgradeCloudEvictedBlobUnlocked(blobId: blobId, now: now)
        }
    }

    func downgradeCloudEvictedBlobUnlocked(blobId: String, now: String) throws {
        try withThrowingStatement("""
        UPDATE sync_items SET cloud_blob_policy='defer', updated_at=?
        WHERE cloud_blob_policy IN ('auto','requested')
          AND sync_key IN (SELECT sync_key FROM sync_item_blobs WHERE blob_id=? AND optional=0);
        """, on: writeDB) { st in
            bindText(st, 1, now); bindText(st, 2, blobId)
            try requireDone(st)
        }
    }

    func pruneUnreferencedBlobsUnlocked() throws {
        try execute("DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id);", on: writeDB)
    }

    func upsertTargetFactUnlocked(
        syncKey: String, targetId: String, confirmedContent: String,
        pushedLocalSeq: Int64, remoteSeq: Int64, pendingCompleteAck: Bool,
        lastError: String?, now: String
    ) throws {
        try withThrowingStatement("""
        INSERT INTO sync_item_targets(
            sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,
            pending_complete_ack,last_error,attempts,next_retry_at,updated_at
        ) VALUES(?,?,?,?,?,?,?,0,NULL,?)
        ON CONFLICT(sync_key,target_id) DO UPDATE SET
            confirmed_content=excluded.confirmed_content,
            pushed_local_seq=MAX(sync_item_targets.pushed_local_seq, excluded.pushed_local_seq),
            remote_seq=MAX(sync_item_targets.remote_seq, excluded.remote_seq),
            pending_complete_ack=MAX(sync_item_targets.pending_complete_ack, excluded.pending_complete_ack),
            last_error=excluded.last_error,
            attempts=0, next_retry_at=NULL, updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey); bindText(st, 2, targetId); bindText(st, 3, confirmedContent)
            sqlite3_bind_int64(st, 4, pushedLocalSeq); sqlite3_bind_int64(st, 5, remoteSeq)
            sqlite3_bind_int(st, 6, pendingCompleteAck ? 1 : 0); bindOptionalText(st, 7, lastError)
            bindText(st, 8, now); try requireDone(st)
        }
    }

    func upsertTargetErrorUnlocked(syncKey: String, targetId: String, error: String, now: String) throws {
        let retry = Self.timestamp(Date().addingTimeInterval(15))
        try withThrowingStatement("""
        INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,last_error,attempts,next_retry_at,updated_at)
        VALUES(?,?,'none',0,0,?,1,?,?)
        ON CONFLICT(sync_key,target_id) DO UPDATE SET
            last_error=excluded.last_error, attempts=sync_item_targets.attempts+1,
            next_retry_at=excluded.next_retry_at, updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, syncKey); bindText(st, 2, targetId); bindText(st, 3, error)
            bindText(st, 4, retry); bindText(st, 5, now); try requireDone(st)
        }
    }

    func markPrepErrorUnlocked(syncKey: String, error: String, now: String) throws {
        let nonEmpty = error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "prep_failed" : String(error.prefix(200))
        try withThrowingStatement("UPDATE sync_items SET prep_state='failed', prep_error=?, updated_at=? WHERE sync_key=?;", on: writeDB) { st in
            bindText(st, 1, nonEmpty); bindText(st, 2, now); bindText(st, 3, syncKey); try requireDone(st)
        }
    }

    func upsertSyncPeerUnlocked(_ peer: StoredSyncPeer) throws {
        try withThrowingStatement("""
        INSERT INTO sync_peers(device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at)
        VALUES(?,?,?,?,?,?,?,?)
        ON CONFLICT(device_id) DO UPDATE SET
            device_name=excluded.device_name, platform=excluded.platform,
            tls_spki_sha256=excluded.tls_spki_sha256, authenticated_epoch=excluded.authenticated_epoch,
            lan_host=COALESCE(excluded.lan_host,sync_peers.lan_host),
            lan_port=COALESCE(excluded.lan_port,sync_peers.lan_port),
            last_seen_at=COALESCE(excluded.last_seen_at,sync_peers.last_seen_at);
        """, on: writeDB) { st in
            bindText(st, 1, peer.deviceId.lowercased()); bindText(st, 2, peer.deviceName)
            bindText(st, 3, peer.platform); bindText(st, 4, peer.tlsSPKISHA256)
            sqlite3_bind_int64(st, 5, Int64(peer.authenticatedEpoch))
            bindOptionalText(st, 6, peer.lanHost); bindOptionalInt(st, 7, peer.lanPort)
            bindOptionalText(st, 8, peer.lastSeenAt.map(Self.timestamp))
            try requireDone(st)
        }
    }

    func mergeRemovedDevicesUnlocked(_ incoming: [RemovedDeviceRecord], localDeviceId: String) throws -> Bool {
        let now = Self.timestamp(Date())
        let localLower = localDeviceId.lowercased()
        var localRevoked = false
        for rec in incoming where rec.removedAtMs > 0 {
            let dev = rec.deviceId.lowercased()
            try withThrowingStatement("""
            INSERT INTO sync_removed_peers(device_id,tls_spki_sha256,removed_at_ms,restored_at_ms,updated_at)
            VALUES(?,?,?,?,?)
            ON CONFLICT(device_id) DO UPDATE SET
                tls_spki_sha256=COALESCE(excluded.tls_spki_sha256,sync_removed_peers.tls_spki_sha256),
                removed_at_ms=MAX(sync_removed_peers.removed_at_ms,excluded.removed_at_ms),
                restored_at_ms=CASE
                    WHEN sync_removed_peers.restored_at_ms IS NULL THEN excluded.restored_at_ms
                    WHEN excluded.restored_at_ms IS NULL THEN sync_removed_peers.restored_at_ms
                    ELSE MAX(sync_removed_peers.restored_at_ms,excluded.restored_at_ms)
                END,
                updated_at=excluded.updated_at;
            """, on: writeDB) { st in
                bindText(st, 1, dev); bindOptionalText(st, 2, rec.tlsSpkiSha256)
                sqlite3_bind_int64(st, 3, rec.removedAtMs)
                if let r = rec.restoredAtMs { sqlite3_bind_int64(st, 4, r) } else { sqlite3_bind_null(st, 4) }
                bindText(st, 5, now); try requireDone(st)
            }
            if dev == localLower {
                withStatement("SELECT removed_at_ms,restored_at_ms FROM sync_removed_peers WHERE device_id=?;", on: writeDB) { st in
                    bindText(st, 1, dev)
                    if sqlite3_step(st) == SQLITE_ROW {
                        let rem = sqlite3_column_int64(st, 0)
                        let rest = colOptionalInt64(st, 1)
                        if rem > 0 && (rest == nil || rem > rest!) { localRevoked = true }
                    }
                }
            }
        }
        return localRevoked
    }

    func readSyncStateUnlocked() throws -> ActiveSyncState {
        var out: ActiveSyncState?
        try withThrowingStatement("""
        SELECT space_id,space_name,key_epoch,lamport_high_water,local_seq_high_water,
               space_reset_generation,storage_generation
        FROM sync_state WHERE singleton_id=1;
        """, on: writeDB) { st in
            if sqlite3_step(st) == SQLITE_ROW {
                out = ActiveSyncState(
                    spaceId: colText(st, 0), spaceName: colText(st, 1),
                    keyEpoch: Int(sqlite3_column_int64(st, 2)),
                    lamportHighWater: sqlite3_column_int64(st, 3),
                    localSeqHighWater: sqlite3_column_int64(st, 4),
                    spaceResetGeneration: sqlite3_column_int64(st, 5),
                    storageGeneration: sqlite3_column_int64(st, 6)
                )
            }
        }
        guard let out else { throw databaseError("sync_state 缺失", connection: writeDB) }
        return out
    }

    func nextLamportUnlocked() throws -> Int64 {
        let now = Self.timestamp(Date())
        try withThrowingStatement("UPDATE sync_state SET lamport_high_water=lamport_high_water+1,updated_at=? WHERE singleton_id=1;", on: writeDB) { st in
            bindText(st, 1, now); try requireDone(st)
        }
        return try readSyncStateUnlocked().lamportHighWater
    }

    func observeLamportUnlocked(_ remoteSeq: Int64) throws {
        guard remoteSeq > 0 else { return }
        let now = Self.timestamp(Date())
        try withThrowingStatement("UPDATE sync_state SET lamport_high_water=MAX(lamport_high_water,?),updated_at=? WHERE singleton_id=1;", on: writeDB) { st in
            sqlite3_bind_int64(st, 1, remoteSeq); bindText(st, 2, now); try requireDone(st)
        }
    }

    func nextLocalSeqUnlocked() throws -> Int64 {
        let now = Self.timestamp(Date())
        try withThrowingStatement("UPDATE sync_state SET local_seq_high_water=local_seq_high_water+1,updated_at=? WHERE singleton_id=1;", on: writeDB) { st in
            bindText(st, 1, now); try requireDone(st)
        }
        return try readSyncStateUnlocked().localSeqHighWater
    }

    func readTargetCursorReadUnlocked(targetId: String) -> SyncWindowCursor {
        var out = SyncWindowCursor()
        withStatement("SELECT synced_seq,window_high,catchup_before FROM sync_target_cursors WHERE target_id=?;", on: readDB) { st in
            bindText(st, 1, targetId)
            if sqlite3_step(st) == SQLITE_ROW {
                out = SyncWindowCursor(
                    syncedSeq: sqlite3_column_int64(st, 0),
                    windowHigh: sqlite3_column_int64(st, 1),
                    catchupBefore: colOptionalInt64(st, 2)
                )
            }
        }
        return out
    }

    func upsertTargetCursorUnlocked(targetId: String, cursor: SyncWindowCursor) throws {
        let now = Self.timestamp(Date())
        try withThrowingStatement("""
        INSERT INTO sync_target_cursors(target_id,synced_seq,window_high,catchup_before,updated_at)
        VALUES(?,?,?,?,?)
        ON CONFLICT(target_id) DO UPDATE SET
            synced_seq=excluded.synced_seq, window_high=excluded.window_high,
            catchup_before=excluded.catchup_before, updated_at=excluded.updated_at;
        """, on: writeDB) { st in
            bindText(st, 1, targetId)
            sqlite3_bind_int64(st, 2, cursor.syncedSeq)
            sqlite3_bind_int64(st, 3, cursor.windowHigh)
            if let b = cursor.catchupBefore { sqlite3_bind_int64(st, 4, b) } else { sqlite3_bind_null(st, 4) }
            bindText(st, 5, now); try requireDone(st)
        }
    }

    func validateRichContent(_ item: ClipboardItem) throws {
        let expectsRich = item.kind == .text && (item.subKind == .html || item.subKind == .rtf)
        if expectsRich {
            guard let rich = item.richContent, !rich.isEmpty else { throw DatabaseWriteError.invalidRichContent }
        } else if item.richContent != nil {
            throw DatabaseWriteError.invalidRichContent
        }
    }

    // MARK: - SQLite C 封装与时间格式

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE;", on: writeDB)
        do {
            try body()
            try execute("COMMIT;", on: writeDB)
        } catch {
            try? execute("ROLLBACK;", on: writeDB)
            throw error
        }
    }

    func execute(_ sql: String, on db: OpaquePointer?) throws {
        guard let db else { throw DatabaseWriteError.sqlite("数据库未打开") }
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite 错误"
            sqlite3_free(errMsg)
            throw DatabaseWriteError.sqlite(msg)
        }
    }

    func withStatement(_ sql: String, on db: OpaquePointer?, _ body: (OpaquePointer) -> Void) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            body(stmt)
        }
    }

    func withThrowingStatement(_ sql: String, on db: OpaquePointer?, _ body: (OpaquePointer) throws -> Void) throws {
        guard let db else { throw DatabaseWriteError.sqlite("数据库未打开") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw databaseError("SQL 预编译失败: \(sql)", connection: db)
        }
        defer { sqlite3_finalize(stmt) }
        try body(stmt)
    }

    func requireDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            throw databaseError("SQL 执行失败 (\(rc))", connection: writeDB)
        }
    }

    func tableExists(_ name: String, on db: OpaquePointer?) -> Bool {
        var found = false
        withStatement("SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1;", on: db) { st in
            bindText(st, 1, name)
            found = sqlite3_step(st) == SQLITE_ROW
        }
        return found
    }

    func columnExists(_ col: String, in table: String, on db: OpaquePointer?) -> Bool {
        var found = false
        withStatement("PRAGMA table_info(\(table));", on: db) { st in
            while sqlite3_step(st) == SQLITE_ROW {
                if colText(st, 1) == col { found = true; break }
            }
        }
        return found
    }

    func databaseError(_ prefix: String, connection: OpaquePointer?) -> DatabaseWriteError {
        let detail = connection.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? ""
        return .sqlite(detail.isEmpty ? prefix : "\(prefix): \(detail)")
    }

    func bindText(_ st: OpaquePointer, _ idx: Int32, _ value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(st, idx, value, -1, transient)
    }

    func bindOptionalText(_ st: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value { bindText(st, idx, value) } else { sqlite3_bind_null(st, idx) }
    }

    func bindOptionalInt(_ st: OpaquePointer, _ idx: Int32, _ value: Int?) {
        if let value { sqlite3_bind_int64(st, idx, Int64(value)) } else { sqlite3_bind_null(st, idx) }
    }

    func bindBlob(_ st: OpaquePointer, _ idx: Int32, _ data: Data) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(st, idx, raw.baseAddress, Int32(data.count), transient)
        }
    }

    func colText(_ st: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(st, idx) else { return "" }
        return String(cString: ptr)
    }

    func colOptionalText(_ st: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(st, idx) != SQLITE_NULL, let ptr = sqlite3_column_text(st, idx) else { return nil }
        return String(cString: ptr)
    }

    func colOptionalInt(_ st: OpaquePointer, _ idx: Int32) -> Int? {
        sqlite3_column_type(st, idx) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(st, idx))
    }

    func colOptionalInt64(_ st: OpaquePointer, _ idx: Int32) -> Int64? {
        sqlite3_column_type(st, idx) == SQLITE_NULL ? nil : sqlite3_column_int64(st, idx)
    }

    func colBlob(_ st: OpaquePointer, _ idx: Int32) -> Data {
        guard let ptr = sqlite3_column_blob(st, idx) else { return Data() }
        return Data(bytes: ptr, count: Int(sqlite3_column_bytes(st, idx)))
    }

    static func escapeLike(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    public static func timestamp(_ date: Date) -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFormatter.string(from: date)
    }

    public static func parseTimestamp(_ raw: String) -> Date? {
        guard raw.count == 24 else { return nil }
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFormatter.date(from: raw)
    }

    public static func date(_ raw: String) -> Date {
        parseTimestamp(raw) ?? Date()
    }

    public static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
