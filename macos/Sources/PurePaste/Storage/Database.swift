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

public struct PairingRateLimitError: LocalizedError, Sendable {
    public let retryAfter: Int
    public var errorDescription: String? { "配对请求过于频繁，请在 \(retryAfter) 秒后重试" }
}

public struct PairingRequestConflictError: LocalizedError, Sendable {
    public var errorDescription: String? { "request_id 已被不同配对请求占用" }
}

public struct PendingPairingConfirmation: Sendable {
    public let requestId: String
    public let targetDeviceId: String
    public let targetTLSSPKISHA256: String
    public let body: PairConfirmBody
    public let attempts: Int
    public let targetHost: String?
    public let targetPort: Int?
}

public struct PendingOutboxDelivery: Sendable {
    public let outboxId: Int64
    public let targetScope: String
    public let attempts: Int
    public let record: EventRecord
}

public struct PendingApplyAck: Sendable {
    public let spaceId: String
    public let keyEpoch: Int
    public let ack: EventAck
    public let attempts: Int
}

public struct PostAckPublishIntent: Sendable {
    public let spaceId: String
    public let keyEpoch: Int
    public let eventId: String
    public let routeScope: String
    public let syncKey: String
    public let sourceRevision: String
    public let item: ClipboardItem
}

public struct BlobRouteJob: Sendable {
    public let spaceId: String
    public let keyEpoch: Int
    public let syncKey: String
    public let sourceRevision: String
    public let blobId: String
    public let targetScope: String
    public let transferId: String
    public let snapshotFile: String
    public let isGeneratedZIP: Bool
    public let attempts: Int
}
public struct PendingRemoteBlob: Sendable {
    public let transferId: String; public let spaceId: String; public let keyEpoch: Int
    public let syncKey: String; public let sourceRevision: String; public let blobId: String
    public let plaintextSHA256: String; public let plaintextBytes: Int64; public let chunkCount: Int
    public let destination: URL; public let isGeneratedZip: Bool; public let attemptGeneration: Int
}

public enum InboundCommitResult: Sendable {
    case committed(changed: Bool)
    case replay
}

public struct StoredSyncPeer: Sendable, Hashable {
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let tlsSPKISHA256: String
    public let authenticatedEpoch: Int
    public let lanHost: String?
    public let lanPort: Int?
    public let lastSeenAt: Date?
    public let revokedAt: Date?
}

public struct PendingSourceIconRoute: Sendable, Hashable {
    public let iconHash: String
    public let keyEpoch: Int
    public let targetScope: String
    public let direction: String
    public let localFile: String?
    public let state: String
    public let attempts: Int
}

public struct OutgoingKeyRotationTarget: Sendable, Hashable {
    public let deviceId: String
    public let deviceName: String
    public let state: String
    public let attempts: Int
}

public struct StoredOutgoingKeyRotation: Sendable {
    public let rotationId: String
    public let requestBody: Data
    public let requestSHA256: String
    public let spaceId: String
    public let fromEpoch: Int
    public let toEpoch: Int
    public let hubTokenRotated: Bool
    public let targets: [OutgoingKeyRotationTarget]
}

private struct BlobVersionMaterial {
    let blobId: String
    let plaintextSHA256: String
    let plaintextBytes: Int64
    let chunkSize: Int
    let chunkCount: Int
    let transferId: String
    let snapshotFile: String
    let isGeneratedZIP: Bool

    var wireReference: ClipboardItemWire.BlobReference {
        .init(
            blobId: blobId, plaintextSHA256Hex: plaintextSHA256,
            plaintextBytes: plaintextBytes, chunkSize: chunkSize,
            chunkCount: chunkCount, isZip: isGeneratedZIP
        )
    }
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
    private var syncDeviceId: String?
    private var syncOutboxEnabled = false
    private var syncSensitiveEnabled = false

    public init() throws {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        dataDir = appSupport.appendingPathComponent("PurePaste", isDirectory: true)
        for subdirectory in ["", "images", "thumbnails", "app-icons", "files", "files/received"] {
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
        struct LegacySyncState {
            var spaceId = ""
            var spaceName = ""
            var keyEpoch = 0
            var senderHighWater: Int64 = 0
            var hubObserved: Int64 = 0
            var hubApplied: Int64 = 0
            var hubMinimum: Int64 = 0
            var storageGeneration: Int64 = 1
            var updatedAt = Database.timestamp(Date())
        }
        let legacyItems = tableExists("clipboard_items", on: writeDB)
            && !columnExists("rich_content", in: "clipboard_items", on: writeDB)
        let legacySync = tableExists("sync_outbox", on: writeDB)
            && !columnExists("event_id", in: "sync_outbox", on: writeDB)
        guard let schemaURL = Bundle.module.url(forResource: "schema", withExtension: "sql"),
              let schema = try? String(contentsOf: schemaURL, encoding: .utf8) else {
            throw databaseError("缺少权威 schema.sql 资源", connection: writeDB)
        }
        let migrationSchema = legacySync
            ? schema.replacingOccurrences(of: "PRAGMA foreign_keys = ON;", with: "")
                .replacingOccurrences(of: "PRAGMA journal_mode = WAL;", with: "")
            : schema
        var legacyState: LegacySyncState?
        var legacyTables: [String: String] = [:]
        var legacyMigrationCommitted = false
        if legacySync {
            try execute("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=OFF; BEGIN IMMEDIATE;", on: writeDB)
        }
        defer {
            if legacySync && !legacyMigrationCommitted { try? execute("ROLLBACK; PRAGMA foreign_keys=ON;", on: writeDB) }
        }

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
            var captured = LegacySyncState()
            if tableExists("sync_state", on: writeDB) {
                let legacyStateSelector = columnExists("singleton_id", in: "sync_state", on: writeDB)
                    ? " WHERE singleton_id=1" : " LIMIT 1"
                let columns: [(String, (String) -> Void)] = [
                    ("space_id", { captured.spaceId = $0 }), ("space_name", { captured.spaceName = $0 }),
                    ("updated_at", { if Self.parseTimestamp($0) != nil { captured.updatedAt = $0 } })
                ]
                for (column, assign) in columns where columnExists(column, in: "sync_state", on: writeDB) {
                    try withThrowingStatement("SELECT \(column) FROM sync_state\(legacyStateSelector);", on: writeDB) {
                        if sqlite3_step($0) == SQLITE_ROW { assign(colText($0, 0)) }
                    }
                }
                let integerColumns: [(String, (Int64) -> Void)] = [
                    ("key_epoch", { captured.keyEpoch = Int($0) }),
                    ("sender_seq_high_water", { captured.senderHighWater = max(captured.senderHighWater, $0) }),
                    ("hub_observed_latest_seq", { captured.hubObserved = $0 }),
                    ("hub_applied_seq", { captured.hubApplied = $0 }),
                    ("hub_min_available_seq", { captured.hubMinimum = $0 }),
                    ("storage_generation", { captured.storageGeneration = max(1, $0) })
                ]
                for (column, assign) in integerColumns where columnExists(column, in: "sync_state", on: writeDB) {
                    try withThrowingStatement("SELECT \(column) FROM sync_state\(legacyStateSelector);", on: writeDB) {
                        if sqlite3_step($0) == SQLITE_ROW { assign(sqlite3_column_int64($0, 0)) }
                    }
                }
            }
            if columnExists("sender_seq", in: "sync_outbox", on: writeDB) {
                try withThrowingStatement("SELECT COALESCE(MAX(sender_seq),0) FROM sync_outbox;", on: writeDB) {
                    if sqlite3_step($0) == SQLITE_ROW { captured.senderHighWater = max(captured.senderHighWater, sqlite3_column_int64($0, 0)) }
                }
            }
            captured.hubObserved = max(captured.hubObserved, captured.hubApplied)
            legacyState = captured
            try execute("PRAGMA foreign_keys=OFF;", on: writeDB)
            let names = [
                "sync_blob_transfers", "sync_item_peer_facts", "sync_item_facts", "sync_inbound_receipts",
                "sync_outbox_deliveries", "sync_outbox", "sync_peers", "sync_state"
            ]
            for name in names where tableExists(name, on: writeDB) {
                var archived = "\(name)_legacy_v1"
                var suffix = 2
                while tableExists(archived, on: writeDB) { archived = "\(name)_legacy_v1_\(suffix)"; suffix += 1 }
                try execute("ALTER TABLE \(name) RENAME TO \(archived);", on: writeDB)
                legacyTables[name] = archived
            }
            var staleObjects: [String] = []
            try withThrowingStatement("""
            SELECT name FROM sqlite_master WHERE type IN ('index','trigger') AND tbl_name LIKE '%_legacy_v1%';
            """, on: writeDB) { statement in
                while sqlite3_step(statement) == SQLITE_ROW { staleObjects.append(colText(statement, 0)) }
            }
            for name in staleObjects where !name.hasPrefix("sqlite_autoindex") {
                try execute("DROP INDEX IF EXISTS \(name); DROP TRIGGER IF EXISTS \(name);", on: writeDB)
            }
        }

        try execute(migrationSchema, on: writeDB)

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
            try execute(migrationSchema, on: writeDB)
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
        if var legacyState {
            if legacyState.spaceId.isEmpty || UUID(uuidString: legacyState.spaceId) == nil || legacyState.keyEpoch < 1 {
                legacyState.spaceId = ""; legacyState.spaceName = ""; legacyState.keyEpoch = 0
            } else { legacyState.spaceId = legacyState.spaceId.lowercased() }
            legacyState.hubApplied = max(0, legacyState.hubApplied)
            legacyState.hubObserved = max(legacyState.hubApplied, legacyState.hubObserved)
            legacyState.hubMinimum = max(0, min(legacyState.hubMinimum, legacyState.hubObserved))
            try withThrowingStatement("""
            UPDATE sync_state SET space_id=?,space_name=?,key_epoch=?,sender_seq_high_water=?,
              hub_observed_latest_seq=?,hub_applied_seq=?,hub_min_available_seq=?,storage_generation=?,updated_at=?
            WHERE singleton_id=1;
            """, on: writeDB) { statement in
                bindText(statement, 1, legacyState.spaceId); bindText(statement, 2, legacyState.spaceName)
                sqlite3_bind_int64(statement, 3, Int64(legacyState.keyEpoch)); sqlite3_bind_int64(statement, 4, max(0, legacyState.senderHighWater))
                sqlite3_bind_int64(statement, 5, legacyState.hubObserved); sqlite3_bind_int64(statement, 6, legacyState.hubApplied)
                sqlite3_bind_int64(statement, 7, legacyState.hubMinimum); sqlite3_bind_int64(statement, 8, max(1, legacyState.storageGeneration))
                bindText(statement, 9, legacyState.updatedAt); try requireDone(statement)
            }
        }
        if let archivedReceipts = legacyTables["sync_inbound_receipts"] {
            let required = ["space_id", "sender_device_id", "sender_seq", "key_epoch", "event_id", "envelope_sha256", "committed_at"]
            if required.allSatisfy({ columnExists($0, in: archivedReceipts, on: writeDB) }) {
                try execute("""
                INSERT OR IGNORE INTO sync_inbound_receipts(
                  space_id,sender_device_id,sender_seq,key_epoch,event_id,envelope_sha256,committed_at
                )
                SELECT lower(space_id),lower(sender_device_id),sender_seq,key_epoch,lower(event_id),lower(envelope_sha256),committed_at
                FROM \(archivedReceipts)
                WHERE sender_seq>=1 AND key_epoch>=1 AND length(envelope_sha256)=64
                  AND length(committed_at)=24 AND strftime('%Y-%m-%dT%H:%M:%fZ',committed_at)=committed_at;
                """, on: writeDB)
            }
        }
        if legacySync {
            try execute("PRAGMA foreign_keys=ON;", on: writeDB)
            try execute(migrationSchema, on: writeDB)
        }

        // 仅保存 macOS 配对过程的非秘密最小提交和异步资源状态；跨端权威表仍完全来自 schema.sql。
        try execute("""
        CREATE TABLE IF NOT EXISTS macos_pairing_commits (
          request_id TEXT PRIMARY KEY,
          peer_device_id TEXT NOT NULL,
          peer_tls_spki_sha256 TEXT NOT NULL,
          transcript_hash TEXT,
          encrypted_bootstrap BLOB,
          bootstrap_sha256 TEXT,
          confirm_true_sha256 TEXT,
          confirm_false_sha256 TEXT,
          final_peer_id TEXT,
          state TEXT NOT NULL CHECK(state IN ('pending','committed','aborted','expired')),
          verification_failures INTEGER NOT NULL DEFAULT 0,
          expires_at TEXT NOT NULL,
          commit_expires_at TEXT,
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_source_icon_queue (
          icon_hash TEXT PRIMARY KEY,
          local_file TEXT,
          state TEXT NOT NULL CHECK(state IN ('pending_upload','pending_download','completed','failed')),
          attempts INTEGER NOT NULL DEFAULT 0,
          last_error TEXT,
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_pending_apply_acks_v2 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          event_id TEXT NOT NULL,
          ack_json BLOB NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          next_retry_at TEXT,
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,event_id)
        );
        CREATE TABLE IF NOT EXISTS macos_inbound_blob_bindings (
          transfer_id TEXT PRIMARY KEY,
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT NOT NULL,
          is_generated_zip INTEGER NOT NULL CHECK(is_generated_zip IN (0,1)),
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_blob_transfer_kinds (
          transfer_id TEXT PRIMARY KEY,
          is_generated_zip INTEGER NOT NULL CHECK(is_generated_zip IN (0,1)),
          source_revision TEXT NOT NULL DEFAULT '',
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_pairing_request_state_v2 (
          request_id TEXT PRIMARY KEY,
          request_sha256 TEXT NOT NULL,
          source_key TEXT NOT NULL,
          peer_device_id TEXT NOT NULL,
          peer_device_name TEXT NOT NULL,
          peer_platform TEXT NOT NULL,
          peer_tls_spki_sha256 TEXT NOT NULL,
          response_json BLOB,
          verification_failures INTEGER NOT NULL DEFAULT 0,
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_pairing_rate_limits_v2 (
          source_key TEXT PRIMARY KEY,
          window_started_at TEXT NOT NULL,
          attempts INTEGER NOT NULL DEFAULT 0,
          last_attempt_at TEXT,
          blocked_until TEXT,
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_pairing_applicant_confirms_v2 (
          request_id TEXT PRIMARY KEY,
          target_device_id TEXT NOT NULL,
          target_tls_spki_sha256 TEXT NOT NULL,
          confirm_body BLOB NOT NULL,
          state TEXT NOT NULL CHECK(state IN ('pending','committed','aborted')),
          attempts INTEGER NOT NULL DEFAULT 0,
          next_retry_at TEXT,
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_post_ack_publish_intents_v3 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          event_id TEXT NOT NULL,
          route_scope TEXT NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT,
          state TEXT NOT NULL CHECK(state IN ('pending_ack','acknowledged','completed','obsolete')),
          download_notified INTEGER NOT NULL DEFAULT 0 CHECK(download_notified IN (0,1)),
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,event_id,route_scope)
        );
        CREATE TABLE IF NOT EXISTS macos_post_ack_publish_events_v4 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          event_id TEXT NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT,
          state TEXT NOT NULL CHECK(state IN ('pending_ack','acknowledged','completed','obsolete')),
          download_notified INTEGER NOT NULL DEFAULT 0 CHECK(download_notified IN (0,1)),
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,event_id)
        );
        CREATE TABLE IF NOT EXISTS macos_blob_route_jobs_v3 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT NOT NULL,
          target_scope TEXT NOT NULL,
          transfer_id TEXT NOT NULL,
          snapshot_file TEXT NOT NULL,
          is_generated_zip INTEGER NOT NULL DEFAULT 0 CHECK(is_generated_zip IN (0,1)),
          state TEXT NOT NULL CHECK(state IN ('pending','running','completed','failed','cancelled','obsolete')),
          attempts INTEGER NOT NULL DEFAULT 0,
          next_retry_at TEXT,
          last_error TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,sync_key,source_revision,blob_id,target_scope)
        );
        CREATE TABLE IF NOT EXISTS macos_blob_route_facts_v3 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT NOT NULL,
          target_scope TEXT NOT NULL,
          ready INTEGER NOT NULL CHECK(ready IN (0,1)),
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,sync_key,source_revision,blob_id,target_scope)
        );
        CREATE TABLE IF NOT EXISTS macos_blob_item_facts_v4 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT NOT NULL,
          blob_local_ready INTEGER NOT NULL DEFAULT 0 CHECK(blob_local_ready IN (0,1)),
          blob_hub_ready INTEGER NOT NULL DEFAULT 0 CHECK(blob_hub_ready IN (0,1)),
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,sync_key,source_revision,blob_id)
        );
        CREATE TABLE IF NOT EXISTS macos_blob_version_bindings_v5 (
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT NOT NULL,
          transfer_id TEXT NOT NULL,
          snapshot_file TEXT NOT NULL,
          is_generated_zip INTEGER NOT NULL CHECK(is_generated_zip IN (0,1)),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          PRIMARY KEY(space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id)
        );
        CREATE TABLE IF NOT EXISTS macos_outbox_blob_events_v5 (
          outbox_id INTEGER PRIMARY KEY REFERENCES sync_outbox(id) ON DELETE CASCADE,
          event_id TEXT NOT NULL UNIQUE,
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          blob_id TEXT NOT NULL,
          transfer_id TEXT NOT NULL,
          snapshot_file TEXT NOT NULL,
          is_generated_zip INTEGER NOT NULL CHECK(is_generated_zip IN (0,1)),
          created_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_outbox_event_blob_kinds_v5 (
          outbox_id INTEGER PRIMARY KEY REFERENCES sync_outbox(id) ON DELETE CASCADE,
          has_blob INTEGER NOT NULL CHECK(has_blob IN (0,1))
        );
        CREATE TABLE IF NOT EXISTS macos_file_leases_v2 (
          lease_id TEXT PRIMARY KEY,
          space_id TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          sync_key TEXT NOT NULL,
          source_revision TEXT NOT NULL,
          path TEXT NOT NULL UNIQUE,
          purpose TEXT NOT NULL,
          reserved_bytes INTEGER NOT NULL DEFAULT 0 CHECK(reserved_bytes >= 0),
          state TEXT NOT NULL CHECK(state IN ('creating','transferred','published','released','failed')),
          transfer_id TEXT,
          expires_at TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_key_rotations_v2 (
          rotation_id TEXT PRIMARY KEY,
          request_sha256 TEXT NOT NULL,
          space_id TEXT NOT NULL,
          from_key_epoch INTEGER NOT NULL,
          to_key_epoch INTEGER NOT NULL,
          sender_device_id TEXT NOT NULL,
          committed_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS macos_outgoing_key_rotations_v2 (
          rotation_id TEXT PRIMARY KEY,
          request_body BLOB NOT NULL,
          request_sha256 TEXT NOT NULL,
          space_id TEXT NOT NULL,
          from_key_epoch INTEGER NOT NULL,
          to_key_epoch INTEGER NOT NULL,
          hub_token_rotated INTEGER NOT NULL CHECK(hub_token_rotated IN (0,1)),
          state TEXT NOT NULL CHECK(state IN ('prepared','activated')),
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS idx_macos_outgoing_rotation_prepared_v2
          ON macos_outgoing_key_rotations_v2(space_id) WHERE state='prepared';
        CREATE TABLE IF NOT EXISTS macos_outgoing_key_rotation_targets_v2 (
          rotation_id TEXT NOT NULL REFERENCES macos_outgoing_key_rotations_v2(rotation_id) ON DELETE CASCADE,
          target_device_id TEXT NOT NULL,
          target_device_name TEXT NOT NULL,
          state TEXT NOT NULL CHECK(state IN ('pending','delivered','failed')),
          attempts INTEGER NOT NULL DEFAULT 0,
          last_error TEXT,
          updated_at TEXT NOT NULL,
          PRIMARY KEY(rotation_id,target_device_id)
        );
        CREATE TABLE IF NOT EXISTS macos_source_icon_routes_v2 (
          icon_hash TEXT NOT NULL,
          key_epoch INTEGER NOT NULL,
          target_scope TEXT NOT NULL,
          direction TEXT NOT NULL CHECK(direction IN ('upload','download')),
          local_file TEXT,
          state TEXT NOT NULL CHECK(state IN ('pending','completed','failed')),
          attempts INTEGER NOT NULL DEFAULT 0,
          next_retry_at TEXT,
          last_error TEXT,
          updated_at TEXT NOT NULL,
          PRIMARY KEY(icon_hash,key_epoch,target_scope)
        );
        CREATE INDEX IF NOT EXISTS idx_macos_source_icon_routes_retry_v2
          ON macos_source_icon_routes_v2(key_epoch,state,next_retry_at);
        CREATE INDEX IF NOT EXISTS idx_macos_publish_ready_v3
          ON macos_post_ack_publish_intents_v3(space_id,key_epoch,state,updated_at);
        CREATE INDEX IF NOT EXISTS idx_macos_publish_event_ready_v4
          ON macos_post_ack_publish_events_v4(space_id,key_epoch,state,updated_at);
        CREATE INDEX IF NOT EXISTS idx_macos_blob_jobs_retry_v3
          ON macos_blob_route_jobs_v3(space_id,key_epoch,state,next_retry_at);
        CREATE INDEX IF NOT EXISTS idx_macos_outbox_blob_version_v5
          ON macos_outbox_blob_events_v5(space_id,key_epoch,sync_key,source_revision,blob_id);
        """, on: writeDB)
        // 早期单行队列迁移为 epoch + target_scope 独立路线；旧表只作为历史兼容输入。
        try execute("""
        INSERT OR IGNORE INTO macos_source_icon_routes_v2(
          icon_hash,key_epoch,target_scope,direction,local_file,state,attempts,next_retry_at,last_error,updated_at
        )
        SELECT q.icon_hash,s.key_epoch,'unrouted',
          CASE WHEN q.local_file IS NULL THEN 'download' ELSE 'upload' END,
          q.local_file,
          CASE WHEN q.state='completed' THEN 'completed' WHEN q.state='failed' THEN 'failed' ELSE 'pending' END,
          q.attempts,NULL,q.last_error,q.updated_at
        FROM macos_source_icon_queue q JOIN sync_state s ON s.singleton_id=1;
        """, on: writeDB)
        if !columnExists("response_json", in: "macos_pairing_request_state_v2", on: writeDB) {
            try execute("ALTER TABLE macos_pairing_request_state_v2 ADD COLUMN response_json BLOB;", on: writeDB)
        }
        if !columnExists("source_revision", in: "macos_blob_transfer_kinds", on: writeDB) {
            try execute("ALTER TABLE macos_blob_transfer_kinds ADD COLUMN source_revision TEXT NOT NULL DEFAULT '';", on: writeDB)
        }
        if !columnExists("target_host", in: "macos_pairing_applicant_confirms_v2", on: writeDB) {
            try execute("ALTER TABLE macos_pairing_applicant_confirms_v2 ADD COLUMN target_host TEXT;", on: writeDB)
        }
        if !columnExists("target_port", in: "macos_pairing_applicant_confirms_v2", on: writeDB) {
            try execute("ALTER TABLE macos_pairing_applicant_confirms_v2 ADD COLUMN target_port INTEGER;", on: writeDB)
        }
        if !columnExists("download_notified", in: "macos_post_ack_publish_intents_v3", on: writeDB) {
            try execute("ALTER TABLE macos_post_ack_publish_intents_v3 ADD COLUMN download_notified INTEGER NOT NULL DEFAULT 0;", on: writeDB)
        }
        if !columnExists("is_generated_zip", in: "macos_blob_route_jobs_v3", on: writeDB) {
            try execute("ALTER TABLE macos_blob_route_jobs_v3 ADD COLUMN is_generated_zip INTEGER NOT NULL DEFAULT 0;", on: writeDB)
        }
        if !columnExists("reserved_bytes", in: "macos_file_leases_v2", on: writeDB) {
            try execute("ALTER TABLE macos_file_leases_v2 ADD COLUMN reserved_bytes INTEGER NOT NULL DEFAULT 0;", on: writeDB)
        }
        try execute("""
        INSERT OR IGNORE INTO macos_post_ack_publish_events_v4(
          space_id,key_epoch,event_id,sync_key,source_revision,blob_id,state,download_notified,updated_at
        )
        SELECT space_id,key_epoch,event_id,MIN(sync_key),MIN(source_revision),MIN(blob_id),
          CASE WHEN MAX(CASE state WHEN 'completed' THEN 3 WHEN 'acknowledged' THEN 2 WHEN 'pending_ack' THEN 1 ELSE 0 END)=3 THEN 'completed'
               WHEN MAX(CASE state WHEN 'completed' THEN 3 WHEN 'acknowledged' THEN 2 WHEN 'pending_ack' THEN 1 ELSE 0 END)=2 THEN 'acknowledged'
               WHEN MAX(CASE state WHEN 'completed' THEN 3 WHEN 'acknowledged' THEN 2 WHEN 'pending_ack' THEN 1 ELSE 0 END)=1 THEN 'pending_ack'
               ELSE 'obsolete' END,
          MAX(download_notified),MAX(updated_at)
        FROM macos_post_ack_publish_intents_v3 GROUP BY space_id,key_epoch,event_id;
        INSERT OR IGNORE INTO macos_blob_version_bindings_v5(
          space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id,snapshot_file,
          is_generated_zip,created_at,updated_at
        )
        SELECT t.space_id,t.key_epoch,t.sync_key,k.source_revision,t.blob_id,t.transfer_id,t.snapshot_file,
          k.is_generated_zip,t.updated_at,t.updated_at
        FROM sync_blob_transfers t JOIN macos_blob_transfer_kinds k ON k.transfer_id=t.transfer_id
        WHERE t.snapshot_file IS NOT NULL AND k.source_revision<>'';
        INSERT OR IGNORE INTO macos_outbox_blob_events_v5(
          outbox_id,event_id,space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id,
          snapshot_file,is_generated_zip,created_at
        )
        SELECT o.id,o.event_id,o.space_id,o.key_epoch,o.sync_key,o.source_revision,
          i.blob_id,MIN(j.transfer_id),MIN(j.snapshot_file),MIN(j.is_generated_zip),o.created_at
        FROM sync_outbox o JOIN clipboard_items i
          ON i.sync_key=o.sync_key AND i.source_revision=o.source_revision AND i.blob_id IS NOT NULL
        JOIN macos_blob_route_jobs_v3 j
          ON j.space_id=o.space_id AND j.key_epoch=o.key_epoch AND j.sync_key=o.sync_key
          AND j.source_revision=o.source_revision AND j.blob_id=i.blob_id
        WHERE o.op_type='upsert_item'
        GROUP BY o.id;
        INSERT OR IGNORE INTO macos_outbox_blob_events_v5(
          outbox_id,event_id,space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id,
          snapshot_file,is_generated_zip,created_at
        )
        SELECT o.id,o.event_id,o.space_id,o.key_epoch,o.sync_key,o.source_revision,
          MIN(j.blob_id),MIN(j.transfer_id),MIN(j.snapshot_file),MIN(j.is_generated_zip),o.created_at
        FROM sync_outbox o JOIN macos_blob_route_jobs_v3 j
          ON j.space_id=o.space_id AND j.key_epoch=o.key_epoch AND j.sync_key=o.sync_key
          AND j.source_revision=o.source_revision
        WHERE o.op_type='upsert_item'
        GROUP BY o.id HAVING COUNT(DISTINCT j.blob_id)=1;
        INSERT OR REPLACE INTO macos_outbox_event_blob_kinds_v5(outbox_id,has_blob)
        SELECT o.id,CASE WHEN EXISTS(
          SELECT 1 FROM macos_outbox_blob_events_v5 e WHERE e.outbox_id=o.id
        ) OR EXISTS(
          SELECT 1 FROM macos_blob_route_jobs_v3 j
          WHERE j.space_id=o.space_id AND j.key_epoch=o.key_epoch AND j.sync_key=o.sync_key
            AND j.source_revision=o.source_revision
        ) THEN 1 ELSE 0 END
        FROM sync_outbox o WHERE o.op_type='upsert_item';
        """, on: writeDB)
        if legacySync {
            try execute("COMMIT; PRAGMA foreign_keys=ON;", on: writeDB)
            legacyMigrationCommitted = true
        }
    }

    /// 由 SyncEngine 在启动时注入稳定设备身份。之后所有业务写事务自动生成唯一 v2 envelope 与路线行。
    public func configureSyncOutbox(
        deviceId: String,
        enabled: Bool,
        syncSensitive: Bool
    ) {
        writeQueue.sync {
            syncDeviceId = deviceId.lowercased()
            syncOutboxEnabled = enabled
            syncSensitiveEnabled = syncSensitive
        }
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
        decoded.storageCleanupTriggerPercent = max(50, min(100, decoded.storageCleanupTriggerPercent))
        decoded.storageCleanupTargetPercent = max(
            10, min(decoded.storageCleanupTriggerPercent - 1, decoded.storageCleanupTargetPercent)
        )
        decoded.storageCheckMinIntervalMinutes = max(1, decoded.storageCheckMinIntervalMinutes)
        decoded.storageFallbackIntervalMinutes = max(5, decoded.storageFallbackIntervalMinutes)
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
            if let hash = app.iconHash, !hash.isEmpty {
                let now = Self.timestamp(Date())
                withStatement("""
                INSERT INTO macos_source_icon_routes_v2(
                  icon_hash,key_epoch,target_scope,direction,local_file,state,last_error,updated_at
                )
                SELECT ?,s.key_epoch,'unrouted','upload',?,'pending',NULL,? FROM sync_state s WHERE s.singleton_id=1
                ON CONFLICT(icon_hash,key_epoch,target_scope) DO UPDATE SET
                  direction='upload',local_file=COALESCE(excluded.local_file,local_file),
                  state=CASE WHEN macos_source_icon_routes_v2.state='completed' THEN 'completed' ELSE 'pending' END,
                  next_retry_at=NULL,last_error=NULL,updated_at=excluded.updated_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, hash); bindText(statement, 2, "app-icons/\(hash).png")
                    bindText(statement, 3, now); sqlite3_step(statement)
                }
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
            try? transaction {
                try withThrowingStatement("""
                INSERT INTO clipboard_groups (id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at)
                VALUES (?,?,?,?,?,?,?,NULL)
                ON CONFLICT(id) DO UPDATE SET name=excluded.name,icon=excluded.icon,
                  is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,
                  updated_at=excluded.updated_at,deleted_at=NULL;
                """, on: writeDB) { statement in
                    bindText(statement, 1, group.id); bindText(statement, 2, group.name); bindText(statement, 3, group.icon)
                    sqlite3_bind_int(statement, 4, group.isHidden ? 1 : 0)
                    sqlite3_bind_int64(statement, 5, Int64(group.sortOrder))
                    bindText(statement, 6, now); bindText(statement, 7, now); try requireDone(statement)
                }
                var createdAt = now
                try withThrowingStatement("SELECT created_at FROM clipboard_groups WHERE id=?;", on: writeDB) { statement in
                    bindText(statement, 1, group.id)
                    if sqlite3_step(statement) == SQLITE_ROW { createdAt = colText(statement, 0) }
                }
                let wire = ClipboardGroupWire(
                    group: group, createdAt: createdAt, updatedAt: now, deletedAt: nil
                )
                let payload = SyncGroupPayload(payloadVersion: 2, group: wire, deletedAt: nil)
                try enqueuePayloadUnlocked(
                    try JSONEncoder.protocolV2.encode(payload), syncKey: group.id,
                    sourceRevision: SyncCrypto.uuidV7(), operation: .upsertGroup, lane: .meta, compress: false
                )
            }
        }
    }

    public func applyRemoteGroup(_ payload: SyncGroupPayload) throws {
        return try writeQueue.sync {
            try transaction {
                try withThrowingStatement("""
                INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at)
                VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
                  name=excluded.name,icon=excluded.icon,is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,
                  updated_at=excluded.updated_at,deleted_at=excluded.deleted_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, payload.group.id); bindText(statement, 2, payload.group.name)
                    bindText(statement, 3, payload.group.icon); sqlite3_bind_int(statement, 4, payload.group.isHidden ? 1 : 0)
                    sqlite3_bind_int64(statement, 5, Int64(payload.group.sortOrder)); bindText(statement, 6, payload.group.createdAt)
                    bindText(statement, 7, payload.group.updatedAt); bindOptionalText(statement, 8, payload.group.deletedAt)
                    try requireDone(statement)
                }
                if payload.deletedAt != nil {
                    try withThrowingStatement("UPDATE clipboard_items SET group_id=NULL WHERE group_id=?;", on: writeDB) { statement in
                        bindText(statement, 1, payload.group.id); try requireDone(statement)
                    }
                }
            }
        }
    }

    public func assignItemToGroup(itemId: String, groupId: String?, deviceId: String) {
        metadataItemUpdate(
            itemId: itemId, operation: .updateMeta,
            changes: { .init(groupId: .replacing(with: $0.groupId)) },
            sql: "UPDATE clipboard_items SET group_id=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;"
        ) { statement, now in
            bindOptionalText(statement, 1, groupId); bindText(statement, 2, deviceId)
            bindText(statement, 3, now); bindText(statement, 4, itemId)
        }
    }

    public func deleteGroup(groupId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            try? transaction {
                try withThrowingStatement("UPDATE clipboard_items SET group_id=NULL WHERE group_id=?;", on: writeDB) { statement in
                    bindText(statement, 1, groupId); try requireDone(statement)
                }
                var group: ClipboardGroup?
                var createdAt: String?
                try withThrowingStatement("SELECT id,name,icon,is_hidden,sort_order,created_at FROM clipboard_groups WHERE id=?;", on: writeDB) { statement in
                    bindText(statement, 1, groupId)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        group = .init(id: colText(statement, 0), name: colText(statement, 1), icon: colText(statement, 2),
                                      isHidden: sqlite3_column_int(statement, 3) != 0,
                                      sortOrder: Int(sqlite3_column_int64(statement, 4)))
                        createdAt = colText(statement, 5)
                    }
                }
                try withThrowingStatement("UPDATE clipboard_groups SET deleted_at=?,updated_at=? WHERE id=?;", on: writeDB) { statement in
                    bindText(statement, 1, now); bindText(statement, 2, now); bindText(statement, 3, groupId); try requireDone(statement)
                }
                if let group, let createdAt {
                    let wire = ClipboardGroupWire(
                        group: group, createdAt: createdAt, updatedAt: now, deletedAt: now
                    )
                    let payload = SyncGroupPayload(payloadVersion: 2, group: wire, deletedAt: now)
                    try enqueuePayloadUnlocked(
                        try JSONEncoder.protocolV2.encode(payload), syncKey: groupId,
                        sourceRevision: SyncCrypto.uuidV7(), operation: .deleteGroup, lane: .meta, compress: false
                    )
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
                var existing: (id: String, sourceRevision: String, blobId: String?)?
                try withThrowingStatement(
                    "SELECT id,source_revision,blob_id FROM clipboard_items WHERE content_hash=? AND deleted_at IS NULL LIMIT 1;",
                    on: writeDB
                ) { statement in
                    bindText(statement, 1, item.contentHash)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existing = (colText(statement, 0), colText(statement, 1), colOptionalText(statement, 2))
                    }
                }
                if let existing {
                    let revision = SyncCrypto.uuidV7()
                    try withThrowingStatement(
                        "UPDATE clipboard_items SET updated_at=?,use_count=use_count+1,source_revision=? WHERE id=?;",
                        on: writeDB
                    ) { statement in
                        bindText(statement, 1, Self.timestamp(item.updatedAt)); bindText(statement, 2, revision); bindText(statement, 3, existing.id)
                        try requireDone(statement)
                    }
                    if let blobId = existing.blobId {
                        try rebindBlobVersionUnlocked(
                            syncKey: existing.id, from: existing.sourceRevision,
                            to: revision, blobId: blobId
                        )
                    }
                    if let reused = try loadItemUnlocked(itemId: existing.id) {
                        try enqueueItemEventUnlocked(reused, operation: .upsertItem, lane: .realtime)
                    }
                    return
                }
                try insertItem(item)
                try enqueueItemEventUnlocked(item, operation: .upsertItem, lane: .realtime)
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
            try transaction { changed = try applyRemoteItemUnlocked(item) }
            return changed
        }
    }

    public func queryItems(
        tab: ClipboardFilterTab,
        groupId: String?,
        sourceAppId: String? = nil,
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
            if let sourceAppId, !sourceAppId.isEmpty { clauses.append("i.source_app_id=?"); bindings.append(sourceAppId) }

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

    public func countItems(
        tab: ClipboardFilterTab, groupId: String?, sourceAppId: String?, keyword: String
    ) -> Int {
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
            if let sourceAppId, !sourceAppId.isEmpty { clauses.append("i.source_app_id=?"); bindings.append(sourceAppId) }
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
            var count = 0
            withStatement("SELECT COUNT(*) FROM clipboard_items i WHERE \(clauses.joined(separator: " AND "));", on: readDB) { statement in
                for (index, value) in bindings.enumerated() { bindText(statement, Int32(index + 1), value) }
                if sqlite3_step(statement) == SQLITE_ROW { count = Int(sqlite3_column_int64(statement, 0)) }
            }
            return count
        }
    }

    public func fetchFullContent(itemId: String) -> String? {
        fetchTextPayload(itemId: itemId)?.plainText
    }

    public func item(syncKey: String) -> ClipboardItem? {
        writeQueue.sync { try? loadItemUnlocked(itemId: syncKey) }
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

    /// 返回尚未生成本地 Blob 的媒体条目。仅暴露给同步引擎在路由恢复后继续 Lane 3，
    /// 不把完整内容带入主列表查询。
    public func itemsAwaitingBlob(limit: Int = 32) -> [ClipboardItem] {
        writeQueue.sync {
            var ids: [String] = []
            try? withThrowingStatement("""
            SELECT id FROM clipboard_items
            WHERE deleted_at IS NULL AND blob_id IS NULL AND kind IN ('image','files')
            ORDER BY updated_at ASC LIMIT ?;
            """, on: writeDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(max(1, min(limit, 100))))
                while sqlite3_step(statement) == SQLITE_ROW { ids.append(colText(statement, 0)) }
            }
            return ids.compactMap { try? loadItemUnlocked(itemId: $0) }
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
        metadataItemUpdate(
            itemId: itemId, operation: .updateMeta,
            changes: { .init(isFavorite: $0.isFavorite) },
            sql: "UPDATE clipboard_items SET is_favorite=1-is_favorite,updated_by_device_id=?,meta_updated_at=? WHERE id=?;"
        ) { statement, now in
            bindText(statement, 1, deviceId); bindText(statement, 2, now); bindText(statement, 3, itemId)
        }
    }

    public func togglePinned(itemId: String, deviceId: String) {
        metadataItemUpdate(
            itemId: itemId, operation: .updateMeta,
            changes: { .init(isPinned: $0.isPinned) },
            sql: "UPDATE clipboard_items SET is_pinned=1-is_pinned,updated_by_device_id=?,meta_updated_at=? WHERE id=?;"
        ) { statement, now in
            bindText(statement, 1, deviceId); bindText(statement, 2, now); bindText(statement, 3, itemId)
        }
    }

    public func updateNote(itemId: String, note: String?, deviceId: String) {
        metadataItemUpdate(
            itemId: itemId, operation: .updateMeta,
            changes: { .init(note: .replacing(with: $0.note)) },
            sql: "UPDATE clipboard_items SET note=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;"
        ) { statement, now in
            bindOptionalText(statement, 1, note); bindText(statement, 2, deviceId)
            bindText(statement, 3, now); bindText(statement, 4, itemId)
        }
    }

    public func softDelete(itemId: String, deviceId: String) {
        metadataItemUpdate(itemId: itemId, operation: .deleteItem, sql: "UPDATE clipboard_items SET deleted_at=?,updated_by_device_id=?,meta_updated_at=? WHERE id=?;") { statement, now in
            bindText(statement, 1, now); bindText(statement, 2, deviceId); bindText(statement, 3, now); bindText(statement, 4, itemId)
        }
    }

    public func markReused(itemId: String) {
        writeQueue.sync {
            try? transaction {
                var oldRevision: String?; var blobId: String?
                try withThrowingStatement(
                    "SELECT source_revision,blob_id FROM clipboard_items WHERE id=?;", on: writeDB
                ) { statement in
                    bindText(statement, 1, itemId)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        oldRevision = colText(statement, 0); blobId = colOptionalText(statement, 1)
                    }
                }
                let revision = SyncCrypto.uuidV7()
                try withThrowingStatement("UPDATE clipboard_items SET use_count=use_count+1,updated_at=?,source_revision=? WHERE id=?;", on: writeDB) { statement in
                    bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, revision)
                    bindText(statement, 3, itemId); try requireDone(statement)
                }
                if let oldRevision, let blobId {
                    try rebindBlobVersionUnlocked(
                        syncKey: itemId, from: oldRevision, to: revision, blobId: blobId
                    )
                }
                if let item = try loadItemUnlocked(itemId: itemId) {
                    try enqueueItemEventUnlocked(item, operation: .upsertItem, lane: .realtime)
                }
            }
        }
    }

    public func clearItems(favoriteOnly: Bool, deviceId: String) {
        writeQueue.sync {
            let now = Self.timestamp(Date())
            let filter = favoriteOnly ? "is_favorite=1 AND is_pinned=0" : "is_favorite=0 AND is_pinned=0"
            try? transaction {
                var ids: [String] = []
                try withThrowingStatement("SELECT id FROM clipboard_items WHERE deleted_at IS NULL AND \(filter);", on: writeDB) { statement in
                    while sqlite3_step(statement) == SQLITE_ROW { ids.append(colText(statement, 0)) }
                }
                try withThrowingStatement("UPDATE clipboard_items SET deleted_at=?,updated_by_device_id=?,meta_updated_at=? WHERE deleted_at IS NULL AND \(filter);", on: writeDB) { statement in
                    bindText(statement, 1, now); bindText(statement, 2, deviceId); bindText(statement, 3, now)
                    try requireDone(statement)
                }
                for id in ids {
                    if let item = try loadItemUnlocked(itemId: id) {
                        try enqueueItemEventUnlocked(item, operation: .deleteItem, lane: .meta)
                    }
                }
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

    public func switchActiveSyncState(
        spaceId: String, spaceName: String, keyEpoch: Int, firstPeer: StoredSyncPeer? = nil
    ) throws -> ActiveSyncState {
        guard UUID(uuidString: spaceId) != nil, keyEpoch >= 1 else { throw DatabaseWriteError.invalidRemoteIdentity }
        return try writeQueue.sync {
            try transaction {
                try updateActiveSyncState(spaceId: spaceId.lowercased(), spaceName: spaceName, keyEpoch: keyEpoch)
                if let firstPeer { try upsertSyncPeerUnlocked(firstPeer) }
            }
            var generation: Int64 = 1
            try withThrowingStatement("SELECT storage_generation FROM sync_state WHERE singleton_id=1;", on: writeDB) { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else { throw DatabaseWriteError.sqlite("sync_state 单例行缺失") }
                generation = sqlite3_column_int64(statement, 0)
            }
            return .init(spaceId: spaceId.lowercased(), spaceName: spaceName, keyEpoch: keyEpoch, storageGeneration: generation)
        }
    }

    /// 配对 bootstrap 的唯一提交点：空间状态、首 peer 与 true-confirm 重试意图同事务生效。
    public func commitPairingBootstrap(
        spaceId: String, spaceName: String, keyEpoch: Int, switchingSpace: Bool,
        firstPeer: StoredSyncPeer, requestId: String, targetDeviceId: String,
        targetPin: String, confirmation: PairConfirmBody, targetHost: String, targetPort: Int
    ) throws -> ActiveSyncState {
        guard UUID(uuidString: spaceId) != nil, keyEpoch >= 1,
              !requestId.isEmpty, !targetDeviceId.isEmpty, !targetPin.isEmpty,
              !targetHost.isEmpty, (1...65535).contains(targetPort),
              confirmation.protocolVersion == 2, confirmation.requestId == requestId,
              confirmation.accepted else { throw DatabaseWriteError.invalidRemoteIdentity }
        return try writeQueue.sync {
            let normalizedSpaceId = spaceId.lowercased()
            try transaction {
                if switchingSpace {
                    try updateActiveSyncState(
                        spaceId: normalizedSpaceId, spaceName: spaceName, keyEpoch: keyEpoch
                    )
                } else {
                    var currentSpace = ""; var currentEpoch = 0
                    try withThrowingStatement(
                        "SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1;", on: writeDB
                    ) { statement in
                        guard sqlite3_step(statement) == SQLITE_ROW else {
                            throw DatabaseWriteError.sqlite("sync_state 单例行缺失")
                        }
                        currentSpace = colText(statement, 0)
                        currentEpoch = Int(sqlite3_column_int64(statement, 1))
                    }
                    guard currentSpace == normalizedSpaceId, currentEpoch == keyEpoch else {
                        throw DatabaseWriteError.invalidRemoteIdentity
                    }
                }
                try upsertSyncPeerUnlocked(firstPeer)
                try persistApplicantConfirmationUnlocked(
                    requestId: requestId, targetDeviceId: targetDeviceId, targetPin: targetPin,
                    body: confirmation, targetHost: targetHost, targetPort: targetPort
                )
            }
            var generation: Int64 = 1
            try withThrowingStatement(
                "SELECT storage_generation FROM sync_state WHERE singleton_id=1;", on: writeDB
            ) { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else {
                    throw DatabaseWriteError.sqlite("sync_state 单例行缺失")
                }
                generation = sqlite3_column_int64(statement, 0)
            }
            return .init(
                spaceId: normalizedSpaceId, spaceName: spaceName,
                keyEpoch: keyEpoch, storageGeneration: generation
            )
        }
    }

    private func updateActiveSyncState(spaceId: String, spaceName: String, keyEpoch: Int) throws {
        // 空间切换与旧路线清理处于同一写事务；本地历史和 sender 高水位均保留。
        try withThrowingStatement("UPDATE sync_blob_transfers SET state='paused',last_error='space_switched',updated_at=? WHERE state IN ('pending','running');", on: writeDB) {
            bindText($0, 1, Self.timestamp(Date())); try requireDone($0)
        }
        try withThrowingStatement("DELETE FROM macos_pending_apply_acks_v2;", on: writeDB) { try requireDone($0) }
        try withThrowingStatement("UPDATE macos_post_ack_publish_intents_v3 SET state='obsolete',updated_at=? WHERE state<>'completed';", on: writeDB) {
            bindText($0, 1, Self.timestamp(Date())); try requireDone($0)
        }
        try withThrowingStatement("UPDATE macos_post_ack_publish_events_v4 SET state='obsolete',updated_at=? WHERE state<>'completed';", on: writeDB) {
            bindText($0, 1, Self.timestamp(Date())); try requireDone($0)
        }
        try withThrowingStatement("UPDATE macos_blob_route_jobs_v3 SET state='obsolete',updated_at=? WHERE state IN ('pending','running','failed');", on: writeDB) {
            bindText($0, 1, Self.timestamp(Date())); try requireDone($0)
        }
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

    // MARK: - Protocol Suite v2 持久队列、收据与设备事实

    public func pendingOutboxDeliveries(targetScope: String, limit: Int = 100) throws -> [PendingOutboxDelivery] {
        try readQueue.sync {
            var result: [PendingOutboxDelivery] = []
            try withThrowingStatement("""
            SELECT o.id,d.target_scope,d.attempts,o.event_id,o.space_id,o.key_epoch,o.sender_seq,
              o.sync_key,o.op_type,o.source_revision,o.created_at,o.envelope,o.envelope_sha256
            FROM sync_outbox_deliveries d JOIN sync_outbox o ON o.id=d.outbox_id
            WHERE d.target_scope=? AND d.state IN ('pending','in_flight')
              AND (d.next_retry_at IS NULL OR d.next_retry_at<=?)
              AND (o.op_type<>'upsert_item'
                OR EXISTS(SELECT 1 FROM macos_outbox_event_blob_kinds_v5 k
                  WHERE k.outbox_id=o.id AND k.has_blob=0)
                OR EXISTS(SELECT 1 FROM macos_blob_route_facts_v3 b
                  JOIN macos_outbox_blob_events_v5 e ON e.outbox_id=o.id
                    AND e.space_id=b.space_id AND e.key_epoch=b.key_epoch AND e.sync_key=b.sync_key
                    AND e.source_revision=b.source_revision AND e.blob_id=b.blob_id
                  WHERE b.target_scope=d.target_scope AND b.ready=1))
            ORDER BY CASE o.lane WHEN 'realtime' THEN 0 WHEN 'meta' THEN 1 ELSE 2 END,o.sender_seq
            LIMIT ?;
            """, on: readDB) { statement in
                bindText(statement, 1, targetScope); bindText(statement, 2, Self.timestamp(Date()))
                sqlite3_bind_int64(statement, 3, Int64(max(1, min(limit, ProtocolV2.eventBatchCount))))
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let operation = SyncOperation(rawValue: colText(statement, 8)) else { continue }
                    let envelope = sqlite3_column_blob(statement, 11).map {
                        Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 11)))
                    } ?? Data()
                    let record = EventRecord(
                        protocolVersion: 2, cryptoProfile: 1, eventId: colText(statement, 3),
                        spaceId: colText(statement, 4), keyEpoch: Int(sqlite3_column_int64(statement, 5)),
                        senderDeviceId: syncDeviceId ?? "", senderSeq: sqlite3_column_int64(statement, 6),
                        syncKey: colText(statement, 7), opType: operation,
                        sourceRevision: colText(statement, 9), createdAt: colText(statement, 10),
                        envelope: SyncCrypto.base64UrlEncode(envelope), envelopeSHA256: colText(statement, 12)
                    )
                    result.append(.init(
                        outboxId: sqlite3_column_int64(statement, 0), targetScope: colText(statement, 1),
                        attempts: Int(sqlite3_column_int64(statement, 2)), record: record
                    ))
                }
            }
            return result
        }
    }

    /// 返回当前可达路线下一次精确唤醒时间；调度器据此设置单次计时器，不轮询数据库。
    public func nextOutboxRetryDate(targetScopes: [String]) -> Date? {
        guard !targetScopes.isEmpty else { return nil }
        return readQueue.sync {
            var earliest: Date?
            for scope in Set(targetScopes) {
                withStatement("""
                SELECT MIN(next_retry_at) FROM sync_outbox_deliveries
                WHERE target_scope=? AND state='pending' AND next_retry_at IS NOT NULL;
                """, on: readDB) { statement in
                    bindText(statement, 1, scope)
                    if sqlite3_step(statement) == SQLITE_ROW,
                       let value = colOptionalText(statement, 0), let date = Self.parseTimestamp(value),
                       earliest == nil || date < earliest! { earliest = date }
                }
            }
            return earliest
        }
    }

    public func resetOutboxRetryBackoff() {
        writeQueue.sync {
            try? withThrowingStatement("""
            UPDATE sync_outbox_deliveries SET attempts=0,next_retry_at=NULL,
              state=CASE WHEN state='in_flight' THEN 'pending' ELSE state END,updated_at=?
            WHERE state IN ('pending','in_flight');
            """, on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); try requireDone(statement)
            }
        }
    }

    public func localEvents(afterSenderSeq: Int64, targetScope: String? = nil, limit: Int = 100) throws -> [EventRecord] {
        try readQueue.sync {
            var records: [EventRecord] = []
            let routeJoin = targetScope == nil ? "" : "JOIN sync_outbox_deliveries d ON d.outbox_id=o.id AND d.target_scope=?"
            let routeGate = targetScope == nil ? "" : """
              AND (o.op_type<>'upsert_item'
                OR EXISTS(SELECT 1 FROM macos_outbox_event_blob_kinds_v5 k
                  WHERE k.outbox_id=o.id AND k.has_blob=0)
                OR EXISTS(SELECT 1 FROM macos_blob_route_facts_v3 b
                  JOIN macos_outbox_blob_events_v5 e ON e.outbox_id=o.id
                    AND e.space_id=b.space_id AND e.key_epoch=b.key_epoch AND e.sync_key=b.sync_key
                    AND e.source_revision=b.source_revision AND e.blob_id=b.blob_id
                  WHERE b.target_scope=d.target_scope AND b.ready=1))
            """
            let sql = """
            SELECT event_id,space_id,key_epoch,sender_seq,sync_key,op_type,source_revision,created_at,envelope,envelope_sha256
            FROM sync_outbox o \(routeJoin) WHERE o.sender_seq>? \(routeGate) ORDER BY o.sender_seq LIMIT ?;
            """
            try withThrowingStatement(sql, on: readDB) { statement in
                var index: Int32 = 1
                if let targetScope { bindText(statement, index, targetScope); index += 1 }
                sqlite3_bind_int64(statement, index, max(0, afterSenderSeq)); index += 1
                sqlite3_bind_int64(statement, index, Int64(max(1, min(limit, 100))))
                while sqlite3_step(statement) == SQLITE_ROW {
                    guard let operation = SyncOperation(rawValue: colText(statement, 5)) else { continue }
                    let envelope = sqlite3_column_blob(statement, 8).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 8))) } ?? Data()
                    records.append(.init(
                        protocolVersion: 2, cryptoProfile: 1, eventId: colText(statement, 0), spaceId: colText(statement, 1),
                        keyEpoch: Int(sqlite3_column_int64(statement, 2)), senderDeviceId: syncDeviceId ?? "",
                        senderSeq: sqlite3_column_int64(statement, 3), syncKey: colText(statement, 4), opType: operation,
                        sourceRevision: colText(statement, 6), createdAt: colText(statement, 7),
                        envelope: SyncCrypto.base64UrlEncode(envelope), envelopeSHA256: colText(statement, 9)
                    ))
                }
            }
            return records
        }
    }

    public func localLatestSenderSeq() -> Int64 {
        readQueue.sync {
            var value: Int64 = 0
            withStatement("SELECT sender_seq_high_water FROM sync_state WHERE singleton_id=1;", on: readDB) {
                if sqlite3_step($0) == SQLITE_ROW { value = sqlite3_column_int64($0, 0) }
            }
            return value
        }
    }

    /// `min_available_seq` 是已经裁剪完成的 sender_seq 边界；客户端下一条必须期待 min+1。
    public func localMinimumAvailableSenderSeq() -> Int64 {
        readQueue.sync {
            var retained: Int64?
            withStatement("SELECT MIN(sender_seq) FROM sync_outbox;", on: readDB) { statement in
                if sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL {
                    retained = sqlite3_column_int64(statement, 0)
                }
            }
            return retained.map { max(0, $0 - 1) } ?? localLatestSenderSeqUnlocked(on: readDB)
        }
    }

    private func localLatestSenderSeqUnlocked(on connection: OpaquePointer?) -> Int64 {
        var value: Int64 = 0
        withStatement("SELECT sender_seq_high_water FROM sync_state WHERE singleton_id=1;", on: connection) {
            if sqlite3_step($0) == SQLITE_ROW { value = sqlite3_column_int64($0, 0) }
        }
        return value
    }

    public func markDeliveryInFlight(outboxId: Int64, targetScope: String) throws {
        try updateDelivery(outboxId: outboxId, targetScope: targetScope, state: "in_flight", error: nil, retryAt: nil, ack: nil)
    }

    public func markDeliveryFailed(
        outboxId: Int64,
        targetScope: String,
        error: String,
        retryAfter seconds: Int,
        permanent: Bool = false
    ) throws {
        let retry = permanent ? nil : Date().addingTimeInterval(TimeInterval(max(1, seconds)))
        try updateDelivery(
            outboxId: outboxId, targetScope: targetScope,
            state: permanent ? "permanent_failure" : "pending", error: error,
            retryAt: retry.map(Self.timestamp), ack: nil
        )
    }

    public func markDeliveryAcked(outboxId: Int64, targetScope: String, ack: EventAck) throws {
        try writeQueue.sync {
            try markDeliveryAckedUnlocked(outboxId: outboxId, targetScope: targetScope, ack: ack)
        }
    }

    public func applyOutboundAck(_ ack: EventAck) throws {
        try writeQueue.sync {
            var outboxId: Int64?
            var sourceRevision: String?
            try withThrowingStatement("SELECT id,source_revision FROM sync_outbox WHERE event_id=? AND sender_seq=? AND sync_key=?;", on: writeDB) { statement in
                bindText(statement, 1, ack.eventId); sqlite3_bind_int64(statement, 2, ack.senderSeq); bindText(statement, 3, ack.syncKey)
                if sqlite3_step(statement) == SQLITE_ROW {
                    outboxId = sqlite3_column_int64(statement, 0); sourceRevision = colText(statement, 1)
                }
            }
            guard let outboxId else { return }
            guard ack.protocolVersion == 2, ack.senderDeviceId == syncDeviceId,
                  ack.sourceRevision == sourceRevision,
                  ack.status == "committed" || ack.status == "already_committed",
                  Self.parseTimestamp(ack.committedAt) != nil else {
                throw ProtocolV2Error.invalidRecord("event_ack")
            }
            if ack.route == "hub_ingest" {
                guard ack.hubSeq != nil, ack.peerDeviceId == nil else { throw ProtocolV2Error.invalidRecord("hub_ingest_ack") }
                try markDeliveryAckedUnlocked(outboxId: outboxId, targetScope: "hub", ack: ack)
            } else if ack.route == "peer_lan", let peer = ack.peerDeviceId {
                guard ack.hubSeq == nil else { throw ProtocolV2Error.invalidRecord("peer_lan_ack") }
                try markDeliveryAckedUnlocked(outboxId: outboxId, targetScope: "peer:\(peer)", ack: ack)
            } else if ack.route == "hub_apply", let peer = ack.peerDeviceId, let hubSeq = ack.hubSeq {
                let now = Self.timestamp(Date())
                try requireActiveSpace { spaceId, epoch in
                    try ensureItemFactsUnlocked(spaceId: spaceId, epoch: epoch, syncKey: ack.syncKey, blobLocalReady: false, now: now)
                    try withThrowingStatement("""
                    INSERT INTO sync_item_peer_facts(space_id,key_epoch,sync_key,peer_device_id,hub_applied_sender_seq,hub_applied_hub_seq,updated_at)
                    VALUES(?,?,?,?,?,?,?) ON CONFLICT(space_id,key_epoch,sync_key,peer_device_id) DO UPDATE SET
                      hub_applied_sender_seq=MAX(COALESCE(hub_applied_sender_seq,0),excluded.hub_applied_sender_seq),
                      hub_applied_hub_seq=MAX(COALESCE(hub_applied_hub_seq,0),excluded.hub_applied_hub_seq),updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch)); bindText(statement, 3, ack.syncKey)
                        bindText(statement, 4, peer); sqlite3_bind_int64(statement, 5, ack.senderSeq); sqlite3_bind_int64(statement, 6, hubSeq)
                        bindText(statement, 7, now); try requireDone(statement)
                    }
                }
            }
        }
    }

    public func commitInboundEvent(
        record: EventRecord,
        item: ClipboardItem,
        blob: ClipboardItemWire.BlobReference? = nil,
        hubSeq: Int64?,
        publishRoute: String
    ) throws -> InboundCommitResult {
        guard item.syncKey == record.syncKey, item.sourceRevision == record.sourceRevision else {
            throw DatabaseWriteError.invalidRemoteIdentity
        }
        return try writeQueue.sync {
            var result: InboundCommitResult = .replay
            try transaction {
                var existing: (epoch: Int, eventId: String, hash: String)?
                try withThrowingStatement("""
                SELECT key_epoch,event_id,envelope_sha256 FROM sync_inbound_receipts
                WHERE space_id=? AND sender_device_id=? AND sender_seq=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.spaceId); bindText(statement, 2, record.senderDeviceId)
                    sqlite3_bind_int64(statement, 3, record.senderSeq)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existing = (Int(sqlite3_column_int64(statement, 0)), colText(statement, 1), colText(statement, 2))
                    }
                }
                if let existing {
                    guard existing.epoch == record.keyEpoch, existing.eventId == record.eventId,
                          existing.hash == record.envelopeSHA256 else { throw ProtocolV2Error.receiptConflict }
                    if let hubSeq {
                        try persistApplyAckUnlocked(record: record, hubSeq: hubSeq, status: "already_committed")
                        try advanceHubCursorUnlocked(to: hubSeq)
                    }
                    var currentRevision: String?
                    try withThrowingStatement("SELECT source_revision FROM clipboard_items WHERE sync_key=?;", on: writeDB) {
                        bindText($0, 1, record.syncKey)
                        if sqlite3_step($0) == SQLITE_ROW { currentRevision = colText($0, 0) }
                    }
                    if currentRevision == record.sourceRevision {
                        try upsertPostAckPublishIntentUnlocked(record: record, routeScope: publishRoute, blobId: blob?.blobId)
                    }
                    result = .replay
                    return
                }
                var priorRevision: String?
                try withThrowingStatement("SELECT source_revision FROM clipboard_items WHERE sync_key=?;", on: writeDB) { statement in
                    bindText(statement, 1, item.syncKey)
                    if sqlite3_step(statement) == SQLITE_ROW { priorRevision = colText(statement, 0) }
                }
                let contentChanged = priorRevision == nil || item.sourceRevision > priorRevision!
                _ = try applyRemoteItemUnlocked(item)
                let now = Self.timestamp(Date())
                try withThrowingStatement("""
                INSERT INTO sync_inbound_receipts(space_id,sender_device_id,sender_seq,key_epoch,event_id,envelope_sha256,committed_at)
                VALUES(?,?,?,?,?,?,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.spaceId); bindText(statement, 2, record.senderDeviceId)
                    sqlite3_bind_int64(statement, 3, record.senderSeq); sqlite3_bind_int64(statement, 4, Int64(record.keyEpoch))
                    bindText(statement, 5, record.eventId); bindText(statement, 6, record.envelopeSHA256)
                    bindText(statement, 7, now); try requireDone(statement)
                }
                try ensureItemFactsUnlocked(
                    spaceId: record.spaceId, epoch: record.keyEpoch, syncKey: record.syncKey,
                    blobLocalReady: item.blobId == nil, now: now
                )
                if contentChanged {
                    try resetBlobVersionFactsUnlocked(
                        spaceId: record.spaceId, epoch: record.keyEpoch, syncKey: record.syncKey,
                        sourceRevision: record.sourceRevision, blobId: blob?.blobId,
                        localReady: blob == nil, now: now
                    )
                }
                if contentChanged {
                    try upsertPostAckPublishIntentUnlocked(record: record, routeScope: publishRoute, blobId: blob?.blobId)
                }
                if let blob, contentChanged {
                    let suffix = blob.isZip ? "zip" : (item.kind == .image ? "png" : "blob")
                    let destination = dataDir.appendingPathComponent(
                        "files/received/\(item.syncKey)-\(item.sourceRevision)-\(blob.blobId)-\(record.eventId).\(suffix)"
                    )
                    let leaseId = "inbound:\(record.eventId)"
                    let nowDate = Date()
                    try reserveFileLeaseUnlocked(
                        leaseId: leaseId, spaceId: record.spaceId, epoch: record.keyEpoch,
                        syncKey: record.syncKey, sourceRevision: record.sourceRevision,
                        path: destination.path, purpose: "inbound_blob", reservedBytes: blob.plaintextBytes,
                        state: "transferred", transferId: record.eventId,
                        expiresAt: nowDate.addingTimeInterval(7 * 86_400), now: nowDate
                    )
                    try withThrowingStatement("""
                    INSERT OR IGNORE INTO sync_blob_transfers(transfer_id,space_id,key_epoch,sync_key,blob_id,plaintext_sha256,
                      direction,source_kind,snapshot_file,plaintext_bytes,ciphertext_bytes,chunk_size,chunk_count,state,updated_at)
                    VALUES(?,?,?,?,?,?,'download',?,?,?,0,?,?,'pending',?);
                    """, on: writeDB) { statement in
                        bindText(statement, 1, record.eventId); bindText(statement, 2, record.spaceId); sqlite3_bind_int64(statement, 3, Int64(record.keyEpoch))
                        bindText(statement, 4, item.syncKey); bindText(statement, 5, blob.blobId); bindText(statement, 6, blob.plaintextSHA256Hex)
                        bindText(statement, 7, hubSeq == nil ? "lan" : "hub"); bindText(statement, 8, destination.path)
                        sqlite3_bind_int64(statement, 9, blob.plaintextBytes); sqlite3_bind_int64(statement, 10, Int64(blob.chunkSize))
                        sqlite3_bind_int64(statement, 11, Int64(blob.chunkCount)); bindText(statement, 12, now); try requireDone(statement)
                    }
                    try withThrowingStatement("""
                    INSERT INTO macos_inbound_blob_bindings(transfer_id,space_id,key_epoch,sync_key,source_revision,blob_id,is_generated_zip,updated_at)
                    VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(transfer_id) DO UPDATE SET
                      space_id=excluded.space_id,key_epoch=excluded.key_epoch,sync_key=excluded.sync_key,
                      source_revision=excluded.source_revision,blob_id=excluded.blob_id,
                      is_generated_zip=excluded.is_generated_zip,updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, record.eventId); bindText(statement, 2, record.spaceId)
                        sqlite3_bind_int64(statement, 3, Int64(record.keyEpoch)); bindText(statement, 4, record.syncKey)
                        bindText(statement, 5, record.sourceRevision); bindText(statement, 6, blob.blobId)
                        sqlite3_bind_int(statement, 7, blob.isZip ? 1 : 0); bindText(statement, 8, now); try requireDone(statement)
                    }
                }
                if let hubSeq {
                    try persistApplyAckUnlocked(record: record, hubSeq: hubSeq, status: "committed")
                    try withThrowingStatement("""
                    UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,?),
                      hub_applied_seq=MAX(hub_applied_seq,?),updated_at=? WHERE singleton_id=1;
                    """, on: writeDB) { statement in
                        sqlite3_bind_int64(statement, 1, hubSeq); sqlite3_bind_int64(statement, 2, hubSeq)
                        bindText(statement, 3, now); try requireDone(statement)
                    }
                }
                // 自动写回只响应内容版本真正前进；独立元数据 LWW 不得把旧 content 写回系统剪贴板。
                result = .committed(changed: contentChanged)
            }
            return result
        }
    }

    public func pendingRemoteBlob(syncKey: String) -> PendingRemoteBlob? {
        readQueue.sync {
            var value: PendingRemoteBlob?
            withStatement("""
            SELECT t.transfer_id,t.space_id,t.key_epoch,t.sync_key,b.source_revision,t.blob_id,t.plaintext_sha256,
              t.plaintext_bytes,t.chunk_count,t.snapshot_file,b.is_generated_zip,t.attempt_generation
            FROM sync_blob_transfers t
            JOIN macos_inbound_blob_bindings b ON b.transfer_id=t.transfer_id AND b.space_id=t.space_id
              AND b.key_epoch=t.key_epoch AND b.sync_key=t.sync_key AND b.blob_id=t.blob_id
            JOIN sync_state s ON s.singleton_id=1 AND s.space_id=t.space_id AND s.key_epoch=t.key_epoch
            JOIN clipboard_items i ON i.sync_key=t.sync_key AND i.source_revision=b.source_revision AND i.blob_id=t.blob_id
            WHERE t.sync_key=? AND t.direction='download' AND t.state IN ('pending','failed','paused')
            ORDER BY t.updated_at DESC LIMIT 1;
            """, on: readDB) { s in
                bindText(s, 1, syncKey)
                if sqlite3_step(s) == SQLITE_ROW, let path = colOptionalText(s, 9) {
                    value = .init(
                        transferId: colText(s, 0), spaceId: colText(s, 1), keyEpoch: Int(sqlite3_column_int64(s, 2)),
                        syncKey: colText(s, 3), sourceRevision: colText(s, 4), blobId: colText(s, 5),
                        plaintextSHA256: colText(s, 6), plaintextBytes: sqlite3_column_int64(s, 7),
                        chunkCount: Int(sqlite3_column_int64(s, 8)), destination: URL(fileURLWithPath: path),
                        isGeneratedZip: sqlite3_column_int(s, 10) != 0, attemptGeneration: Int(sqlite3_column_int64(s, 11))
                    )
                }
            }
            return value
        }
    }
    public func pendingRemoteBlobKeys() -> [String] {
        readQueue.sync {
            var values: [String] = []
            withStatement("""
            SELECT DISTINCT t.sync_key FROM sync_blob_transfers t JOIN sync_state s ON s.singleton_id=1
              AND s.space_id=t.space_id AND s.key_epoch=t.key_epoch
            WHERE t.direction='download' AND t.state IN ('pending','failed');
            """, on: readDB) {
                while sqlite3_step($0) == SQLITE_ROW { values.append(colText($0, 0)) }
            }
            return values
        }
    }

    public func completedBlobTransferGeneration(_ blob: PendingRemoteBlob) -> Int? {
        readQueue.sync {
            var generation: Int?
            withStatement("""
            SELECT attempt_generation FROM sync_blob_transfers
            WHERE transfer_id=? AND space_id=? AND key_epoch=? AND sync_key=? AND blob_id=? AND state='completed';
            """, on: readDB) { statement in
                bindText(statement, 1, blob.transferId); bindText(statement, 2, blob.spaceId)
                sqlite3_bind_int64(statement, 3, Int64(blob.keyEpoch)); bindText(statement, 4, blob.syncKey)
                bindText(statement, 5, blob.blobId)
                if sqlite3_step(statement) == SQLITE_ROW { generation = Int(sqlite3_column_int64(statement, 0)) }
            }
            return generation
        }
    }

    @discardableResult
    public func publishDownloadedBlob(_ blob: PendingRemoteBlob, localPath: String, generation: Int) throws -> Bool {
        try writeQueue.sync {
            var published = false
            try transaction {
                var current: (kind: String, revision: String, blobId: String?)?
                try withThrowingStatement("SELECT kind,source_revision,blob_id FROM clipboard_items WHERE sync_key=?;", on: writeDB) {
                    bindText($0, 1, blob.syncKey)
                    if sqlite3_step($0) == SQLITE_ROW { current = (colText($0, 0), colText($0, 1), colOptionalText($0, 2)) }
                }
                var activeSpace = ""; var activeEpoch = 0
                try withThrowingStatement("SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1;", on: writeDB) { statement in
                    if sqlite3_step(statement) == SQLITE_ROW {
                        activeSpace = colText(statement, 0); activeEpoch = Int(sqlite3_column_int64(statement, 1))
                    }
                }
                guard let current, current.revision == blob.sourceRevision, current.blobId == blob.blobId,
                      blob.spaceId == activeSpace, blob.keyEpoch == activeEpoch else { return }
                var completed = false
                try withThrowingStatement("""
                SELECT state='completed' FROM sync_blob_transfers
                WHERE transfer_id=? AND space_id=? AND key_epoch=? AND sync_key=? AND blob_id=? AND attempt_generation=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, blob.transferId); bindText(statement, 2, blob.spaceId)
                    sqlite3_bind_int64(statement, 3, Int64(blob.keyEpoch)); bindText(statement, 4, blob.syncKey)
                    bindText(statement, 5, blob.blobId); sqlite3_bind_int64(statement, 6, Int64(generation))
                    if sqlite3_step(statement) == SQLITE_ROW { completed = sqlite3_column_int(statement, 0) != 0 }
                }
                guard completed else { return }
                var content = localPath
                if current.kind == "files", let encoded = try? JSONEncoder().encode([localPath]) {
                    content = String(data: encoded, encoding: .utf8) ?? localPath
                }
                try withThrowingStatement("""
                UPDATE clipboard_items SET content=?,remote_file_state=NULL WHERE sync_key=? AND source_revision=? AND blob_id=?;
                """, on: writeDB) {
                    bindText($0, 1, content); bindText($0, 2, blob.syncKey); bindText($0, 3, blob.sourceRevision)
                    bindText($0, 4, blob.blobId); try requireDone($0)
                }
                guard sqlite3_changes(writeDB) == 1 else { return }
                try setBlobVersionReadyUnlocked(
                    spaceId: blob.spaceId, epoch: blob.keyEpoch, syncKey: blob.syncKey,
                    sourceRevision: blob.sourceRevision, blobId: blob.blobId,
                    localReady: true, now: Self.timestamp(Date())
                )
                published = true
            }
            return published
        }
    }

    public func setRemoteFileState(_ state: String, for blob: PendingRemoteBlob) {
        guard ["available", "downloading", "failed"].contains(state) else { return }
        writeQueue.sync {
            withStatement("""
            UPDATE clipboard_items SET remote_file_state=?
            WHERE sync_key=? AND source_revision=? AND blob_id=?
              AND EXISTS(SELECT 1 FROM sync_state s WHERE s.singleton_id=1 AND s.space_id=? AND s.key_epoch=?);
            """, on: writeDB) { statement in
                bindText(statement, 1, state); bindText(statement, 2, blob.syncKey)
                bindText(statement, 3, blob.sourceRevision); bindText(statement, 4, blob.blobId)
                bindText(statement, 5, blob.spaceId); sqlite3_bind_int64(statement, 6, Int64(blob.keyEpoch)); sqlite3_step(statement)
            }
        }
    }

    public func commitInboundGroup(record: EventRecord, payload: SyncGroupPayload, hubSeq: Int64?) throws -> InboundCommitResult {
        try writeQueue.sync {
            var result: InboundCommitResult = .replay
            try transaction {
                var existing: (Int, String, String)?
                try withThrowingStatement("""
                SELECT key_epoch,event_id,envelope_sha256 FROM sync_inbound_receipts
                WHERE space_id=? AND sender_device_id=? AND sender_seq=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.spaceId); bindText(statement, 2, record.senderDeviceId)
                    sqlite3_bind_int64(statement, 3, record.senderSeq)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existing = (Int(sqlite3_column_int64(statement, 0)), colText(statement, 1), colText(statement, 2))
                    }
                }
                if let existing {
                    guard existing.0 == record.keyEpoch, existing.1 == record.eventId, existing.2 == record.envelopeSHA256 else {
                        throw ProtocolV2Error.receiptConflict
                    }
                    if let hubSeq {
                        try persistApplyAckUnlocked(record: record, hubSeq: hubSeq, status: "already_committed")
                        try advanceHubCursorUnlocked(to: hubSeq)
                    }
                    return
                }
                try withThrowingStatement("""
                INSERT INTO clipboard_groups(id,name,icon,is_hidden,sort_order,created_at,updated_at,deleted_at)
                VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
                  name=excluded.name,icon=excluded.icon,is_hidden=excluded.is_hidden,sort_order=excluded.sort_order,
                  updated_at=excluded.updated_at,deleted_at=excluded.deleted_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, payload.group.id); bindText(statement, 2, payload.group.name)
                    bindText(statement, 3, payload.group.icon); sqlite3_bind_int(statement, 4, payload.group.isHidden ? 1 : 0)
                    sqlite3_bind_int64(statement, 5, Int64(payload.group.sortOrder)); bindText(statement, 6, payload.group.createdAt)
                    bindText(statement, 7, payload.group.updatedAt); bindOptionalText(statement, 8, payload.group.deletedAt)
                    try requireDone(statement)
                }
                if payload.deletedAt != nil {
                    try withThrowingStatement("UPDATE clipboard_items SET group_id=NULL WHERE group_id=?;", on: writeDB) { statement in
                        bindText(statement, 1, payload.group.id); try requireDone(statement)
                    }
                }
                try withThrowingStatement("""
                INSERT INTO sync_inbound_receipts(space_id,sender_device_id,sender_seq,key_epoch,event_id,envelope_sha256,committed_at)
                VALUES(?,?,?,?,?,?,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.spaceId); bindText(statement, 2, record.senderDeviceId)
                    sqlite3_bind_int64(statement, 3, record.senderSeq); sqlite3_bind_int64(statement, 4, Int64(record.keyEpoch))
                    bindText(statement, 5, record.eventId); bindText(statement, 6, record.envelopeSHA256)
                    bindText(statement, 7, Self.timestamp(Date())); try requireDone(statement)
                }
                if let hubSeq {
                    try persistApplyAckUnlocked(record: record, hubSeq: hubSeq, status: "committed")
                    try withThrowingStatement("""
                    UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,?),
                      hub_applied_seq=MAX(hub_applied_seq,?),updated_at=? WHERE singleton_id=1;
                    """, on: writeDB) { statement in
                        sqlite3_bind_int64(statement, 1, hubSeq); sqlite3_bind_int64(statement, 2, hubSeq)
                        bindText(statement, 3, Self.timestamp(Date())); try requireDone(statement)
                    }
                }
                result = .committed(changed: true)
            }
            return result
        }
    }

    public func commitInboundMetadata(
        record: EventRecord, payload: SyncMetadataPayload, hubSeq: Int64?
    ) throws -> InboundCommitResult {
        let noteBytes: Int
        if case .value(let note) = payload.changes.note {
            noteBytes = note?.lengthOfBytes(using: .utf8) ?? 0
        } else {
            noteBytes = 0
        }
        let groupId = payload.changes.groupId.replacement
        guard payload.payloadVersion == 2, payload.metaUpdatedAt.count == 24,
              Database.parseTimestamp(payload.metaUpdatedAt) != nil,
              !payload.changes.isEmpty, noteBytes <= ProtocolV2.inlineBlobLimit,
              groupId.map({ $0 == $0.lowercased() && $0.count == 36 && UUID(uuidString: $0) != nil }) ?? true else {
            throw ProtocolV2Error.invalidRecord("update_meta")
        }
        return try commitInboundMetadataLike(
            record: record, updatedByDeviceId: payload.updatedByDeviceId,
            metaUpdatedAt: payload.metaUpdatedAt, deletedAt: nil, changes: payload.changes, hubSeq: hubSeq
        )
    }

    public func commitInboundDelete(
        record: EventRecord, payload: SyncDeletePayload, hubSeq: Int64?
    ) throws -> InboundCommitResult {
        guard payload.payloadVersion == 2, payload.deletedAt.count == 24,
              payload.deletedAt == payload.metaUpdatedAt,
              Database.parseTimestamp(payload.metaUpdatedAt) != nil else {
            throw ProtocolV2Error.invalidRecord("delete_item")
        }
        return try commitInboundMetadataLike(
            record: record, updatedByDeviceId: payload.updatedByDeviceId,
            metaUpdatedAt: payload.metaUpdatedAt, deletedAt: payload.deletedAt, changes: nil, hubSeq: hubSeq
        )
    }

    private func commitInboundMetadataLike(
        record: EventRecord,
        updatedByDeviceId: String,
        metaUpdatedAt: String,
        deletedAt: String?,
        changes: SyncMetadataChanges?,
        hubSeq: Int64?
    ) throws -> InboundCommitResult {
        guard updatedByDeviceId == updatedByDeviceId.lowercased(), UUID(uuidString: updatedByDeviceId) != nil else {
            throw ProtocolV2Error.invalidRecord("updated_by_device_id")
        }
        return try writeQueue.sync {
            var result: InboundCommitResult = .replay
            try transaction {
                var receipt: (Int, String, String)?
                try withThrowingStatement("""
                SELECT key_epoch,event_id,envelope_sha256 FROM sync_inbound_receipts
                WHERE space_id=? AND sender_device_id=? AND sender_seq=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.spaceId); bindText(statement, 2, record.senderDeviceId)
                    sqlite3_bind_int64(statement, 3, record.senderSeq)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        receipt = (Int(sqlite3_column_int64(statement, 0)), colText(statement, 1), colText(statement, 2))
                    }
                }
                if let receipt {
                    guard receipt.0 == record.keyEpoch, receipt.1 == record.eventId, receipt.2 == record.envelopeSHA256 else {
                        throw ProtocolV2Error.receiptConflict
                    }
                    if let hubSeq {
                        try persistApplyAckUnlocked(record: record, hubSeq: hubSeq, status: "already_committed")
                        try advanceHubCursorUnlocked(to: hubSeq)
                    }
                    return
                }
                var existing: (meta: String, device: String, deleted: Bool)?
                try withThrowingStatement("""
                SELECT meta_updated_at,updated_by_device_id,deleted_at IS NOT NULL FROM clipboard_items WHERE sync_key=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.syncKey)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existing = (colText(statement, 0), colText(statement, 1), sqlite3_column_int(statement, 2) != 0)
                    }
                }
                guard let existing else { throw ProtocolV2Error.invalidRecord("unknown_sync_key") }
                let wins = metaUpdatedAt > existing.meta
                    || (metaUpdatedAt == existing.meta && updatedByDeviceId > existing.device)
                    || (metaUpdatedAt == existing.meta && updatedByDeviceId == existing.device && deletedAt != nil && !existing.deleted)
                if wins {
                    if let changes {
                        try withThrowingStatement("""
                        UPDATE clipboard_items SET
                          group_id=CASE WHEN ?=1 THEN ? ELSE group_id END,
                          is_favorite=CASE WHEN ?=1 THEN ? ELSE is_favorite END,
                          is_pinned=CASE WHEN ?=1 THEN ? ELSE is_pinned END,
                          is_sensitive=CASE WHEN ?=1 THEN ? ELSE is_sensitive END,
                          note=CASE WHEN ?=1 THEN ? ELSE note END,
                          updated_by_device_id=?,meta_updated_at=?,deleted_at=NULL
                        WHERE sync_key=?;
                        """, on: writeDB) { statement in
                            sqlite3_bind_int(statement, 1, changes.groupId.isPresent ? 1 : 0)
                            bindOptionalText(statement, 2, changes.groupId.replacement)
                            sqlite3_bind_int(statement, 3, changes.isFavorite == nil ? 0 : 1)
                            sqlite3_bind_int(statement, 4, changes.isFavorite == true ? 1 : 0)
                            sqlite3_bind_int(statement, 5, changes.isPinned == nil ? 0 : 1)
                            sqlite3_bind_int(statement, 6, changes.isPinned == true ? 1 : 0)
                            sqlite3_bind_int(statement, 7, changes.isSensitive == nil ? 0 : 1)
                            sqlite3_bind_int(statement, 8, changes.isSensitive == true ? 1 : 0)
                            sqlite3_bind_int(statement, 9, changes.note.isPresent ? 1 : 0)
                            bindOptionalText(statement, 10, changes.note.replacement)
                            bindText(statement, 11, updatedByDeviceId); bindText(statement, 12, metaUpdatedAt)
                            bindText(statement, 13, record.syncKey); try requireDone(statement)
                        }
                    } else if let deletedAt {
                        try withThrowingStatement("""
                        UPDATE clipboard_items SET updated_by_device_id=?,meta_updated_at=?,deleted_at=? WHERE sync_key=?;
                        """, on: writeDB) { statement in
                            bindText(statement, 1, updatedByDeviceId); bindText(statement, 2, metaUpdatedAt)
                            bindText(statement, 3, deletedAt); bindText(statement, 4, record.syncKey); try requireDone(statement)
                        }
                    }
                }
                let now = Self.timestamp(Date())
                try withThrowingStatement("""
                INSERT INTO sync_inbound_receipts(space_id,sender_device_id,sender_seq,key_epoch,event_id,envelope_sha256,committed_at)
                VALUES(?,?,?,?,?,?,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, record.spaceId); bindText(statement, 2, record.senderDeviceId)
                    sqlite3_bind_int64(statement, 3, record.senderSeq); sqlite3_bind_int64(statement, 4, Int64(record.keyEpoch))
                    bindText(statement, 5, record.eventId); bindText(statement, 6, record.envelopeSHA256); bindText(statement, 7, now)
                    try requireDone(statement)
                }
                try ensureItemFactsUnlocked(spaceId: record.spaceId, epoch: record.keyEpoch, syncKey: record.syncKey, blobLocalReady: false, now: now)
                if let hubSeq {
                    try persistApplyAckUnlocked(record: record, hubSeq: hubSeq, status: "committed")
                    try withThrowingStatement("""
                    UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,?),
                      hub_applied_seq=MAX(hub_applied_seq,?),updated_at=? WHERE singleton_id=1;
                    """, on: writeDB) { statement in
                        sqlite3_bind_int64(statement, 1, hubSeq); sqlite3_bind_int64(statement, 2, hubSeq)
                        bindText(statement, 3, now); try requireDone(statement)
                    }
                }
                result = .committed(changed: wins)
            }
            return result
        }
    }

    public func updateHubCursor(observed: Int64, applied: Int64, minimum: Int64) throws {
        try writeQueue.sync {
            try withThrowingStatement("""
            UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,?),
              hub_applied_seq=MAX(hub_applied_seq,?),hub_min_available_seq=MAX(hub_min_available_seq,?),updated_at=?
            WHERE singleton_id=1 AND ?>=hub_applied_seq AND ?<=?;
            """, on: writeDB) { statement in
                sqlite3_bind_int64(statement, 1, observed); sqlite3_bind_int64(statement, 2, applied)
                sqlite3_bind_int64(statement, 3, minimum); bindText(statement, 4, Self.timestamp(Date()))
                sqlite3_bind_int64(statement, 5, applied); sqlite3_bind_int64(statement, 6, applied)
                sqlite3_bind_int64(statement, 7, observed); try requireDone(statement)
            }
        }
    }

    private func advanceHubCursorUnlocked(to hubSeq: Int64) throws {
        try withThrowingStatement("""
        UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,?),
          hub_applied_seq=MAX(hub_applied_seq,?),updated_at=? WHERE singleton_id=1;
        """, on: writeDB) { statement in
            sqlite3_bind_int64(statement, 1, hubSeq); sqlite3_bind_int64(statement, 2, hubSeq)
            bindText(statement, 3, Self.timestamp(Date())); try requireDone(statement)
        }
    }

    private func persistApplyAckUnlocked(record: EventRecord, hubSeq: Int64, status _: String) throws {
        guard let receiver = syncDeviceId else { throw DatabaseWriteError.invalidLocalIdentity }
        let ack = EventAck(
            protocolVersion: 2, eventId: record.eventId, senderDeviceId: record.senderDeviceId,
            senderSeq: record.senderSeq, syncKey: record.syncKey, sourceRevision: record.sourceRevision,
            route: "hub_apply", status: "committed", committedAt: Self.timestamp(Date()),
            hubSeq: hubSeq, peerDeviceId: receiver
        )
        let encoded = try JSONEncoder.protocolV2.encode(ack)
        try withThrowingStatement("""
        INSERT INTO macos_pending_apply_acks_v2(space_id,key_epoch,event_id,ack_json,attempts,next_retry_at,updated_at)
        VALUES(?,?,?,?,0,NULL,?) ON CONFLICT(space_id,key_epoch,event_id) DO NOTHING;
        """, on: writeDB) { statement in
            bindText(statement, 1, record.spaceId); sqlite3_bind_int64(statement, 2, Int64(record.keyEpoch))
            bindText(statement, 3, record.eventId)
            _ = encoded.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            bindText(statement, 5, Self.timestamp(Date())); try requireDone(statement)
        }
    }

    public func pendingApplyAcks(limit: Int = 100) -> [PendingApplyAck] {
        readQueue.sync {
            var result: [PendingApplyAck] = []
            withStatement("""
            SELECT a.space_id,a.key_epoch,a.ack_json,a.attempts
            FROM macos_pending_apply_acks_v2 a JOIN sync_state s ON s.singleton_id=1
            WHERE a.space_id=s.space_id AND a.key_epoch=s.key_epoch
              AND (a.next_retry_at IS NULL OR a.next_retry_at<=?) ORDER BY a.updated_at LIMIT ?;
            """, on: readDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); sqlite3_bind_int64(statement, 2, Int64(max(1, min(limit, 100))))
                while sqlite3_step(statement) == SQLITE_ROW,
                      let bytes = sqlite3_column_blob(statement, 2) {
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 2)))
                    if let ack = try? JSONDecoder.protocolV2.decode(EventAck.self, from: data) {
                        result.append(.init(
                            spaceId: colText(statement, 0), keyEpoch: Int(sqlite3_column_int64(statement, 1)),
                            ack: ack, attempts: Int(sqlite3_column_int64(statement, 3))
                        ))
                    }
                }
            }
            return result
        }
    }

    public func completeApplyAcks(_ accepted: [PendingApplyAck]) throws {
        guard !accepted.isEmpty else { return }
        try writeQueue.sync {
            try transaction {
                for value in accepted {
                    try withThrowingStatement("""
                    DELETE FROM macos_pending_apply_acks_v2 WHERE space_id=? AND key_epoch=? AND event_id=?;
                    """, on: writeDB) {
                        bindText($0, 1, value.spaceId); sqlite3_bind_int64($0, 2, Int64(value.keyEpoch))
                        bindText($0, 3, value.ack.eventId); try requireDone($0)
                    }
                    try acknowledgePostAckPublishIntentUnlocked(
                        spaceId: value.spaceId, keyEpoch: value.keyEpoch,
                        eventId: value.ack.eventId, routeScope: "hub"
                    )
                }
            }
        }
    }

    public func acknowledgePostAckPublishIntent(eventId: String, routeScope: String) throws {
        try writeQueue.sync {
            try requireActiveSpace { spaceId, epoch in
                try acknowledgePostAckPublishIntentUnlocked(
                    spaceId: spaceId, keyEpoch: epoch, eventId: eventId, routeScope: routeScope
                )
            }
        }
    }

    public func readyPostAckPublishIntents(limit: Int = 32) -> [PostAckPublishIntent] {
        let rows: [(String, Int, String, String, String, String)] = readQueue.sync {
            var values: [(String, Int, String, String, String, String)] = []
            withStatement("""
            SELECT p.space_id,p.key_epoch,p.event_id,p.sync_key,p.source_revision
            FROM macos_post_ack_publish_events_v4 p
            JOIN sync_state s ON s.singleton_id=1 AND s.space_id=p.space_id AND s.key_epoch=p.key_epoch
            JOIN clipboard_items i ON i.sync_key=p.sync_key AND i.source_revision=p.source_revision
            LEFT JOIN macos_blob_item_facts_v4 f ON f.space_id=p.space_id AND f.key_epoch=p.key_epoch
              AND f.sync_key=p.sync_key AND f.source_revision=p.source_revision AND f.blob_id=p.blob_id
            WHERE p.state='acknowledged' AND (p.blob_id IS NULL OR COALESCE(f.blob_local_ready,0)=1)
              AND i.deleted_at IS NULL
            ORDER BY p.updated_at LIMIT ?;
            """, on: readDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(max(1, min(limit, 100))))
                while sqlite3_step(statement) == SQLITE_ROW {
                    values.append((
                        colText(statement, 0), Int(sqlite3_column_int64(statement, 1)),
                        colText(statement, 2), "event", colText(statement, 3), colText(statement, 4)
                    ))
                }
            }
            return values
        }
        return rows.compactMap { row in
            guard let item = item(syncKey: row.4), item.sourceRevision == row.5 else { return nil }
            return .init(
                spaceId: row.0, keyEpoch: row.1, eventId: row.2, routeScope: row.3,
                syncKey: row.4, sourceRevision: row.5, item: item
            )
        }
    }

    public func pendingPostAckBlobDownloadIntents(limit: Int = 32) -> [PostAckPublishIntent] {
        let rows: [(String, Int, String, String, String, String)] = readQueue.sync {
            var values: [(String, Int, String, String, String, String)] = []
            withStatement("""
            SELECT p.space_id,p.key_epoch,p.event_id,p.sync_key,p.source_revision
            FROM macos_post_ack_publish_events_v4 p
            JOIN sync_state s ON s.singleton_id=1 AND s.space_id=p.space_id AND s.key_epoch=p.key_epoch
            JOIN clipboard_items i ON i.sync_key=p.sync_key AND i.source_revision=p.source_revision
            LEFT JOIN macos_blob_item_facts_v4 f ON f.space_id=p.space_id AND f.key_epoch=p.key_epoch
              AND f.sync_key=p.sync_key AND f.source_revision=p.source_revision AND f.blob_id=p.blob_id
            WHERE p.state='acknowledged' AND p.blob_id IS NOT NULL AND p.download_notified=0
              AND COALESCE(f.blob_local_ready,0)=0 AND i.deleted_at IS NULL
            ORDER BY p.updated_at LIMIT ?;
            """, on: readDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(max(1, min(limit, 100))))
                while sqlite3_step(statement) == SQLITE_ROW {
                    values.append((
                        colText(statement, 0), Int(sqlite3_column_int64(statement, 1)),
                        colText(statement, 2), "event", colText(statement, 3), colText(statement, 4)
                    ))
                }
            }
            return values
        }
        return rows.compactMap { row in
            guard let item = item(syncKey: row.4), item.sourceRevision == row.5 else { return nil }
            return .init(
                spaceId: row.0, keyEpoch: row.1, eventId: row.2, routeScope: row.3,
                syncKey: row.4, sourceRevision: row.5, item: item
            )
        }
    }

    public func markPostAckBlobDownloadNotified(_ intent: PostAckPublishIntent) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_post_ack_publish_events_v4 SET download_notified=1,updated_at=?
            WHERE space_id=? AND key_epoch=? AND event_id=? AND state='acknowledged';
            """, on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, intent.spaceId)
                sqlite3_bind_int64(statement, 3, Int64(intent.keyEpoch)); bindText(statement, 4, intent.eventId)
                sqlite3_step(statement)
            }
        }
    }

    public func resetPostAckBlobDownloadNotification(_ intent: PostAckPublishIntent) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_post_ack_publish_events_v4 SET download_notified=0,updated_at=?
            WHERE space_id=? AND key_epoch=? AND event_id=? AND state='acknowledged';
            """, on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, intent.spaceId)
                sqlite3_bind_int64(statement, 3, Int64(intent.keyEpoch)); bindText(statement, 4, intent.eventId)
                sqlite3_step(statement)
            }
        }
    }

    public func resetPostAckBlobDownloadNotificationsForRecovery() {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_post_ack_publish_events_v4 SET download_notified=0,updated_at=?
            WHERE state='acknowledged' AND blob_id IS NOT NULL
              AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) {
                bindText($0, 1, Self.timestamp(Date())); sqlite3_step($0)
            }
        }
    }

    public func completePostAckPublishIntent(_ intent: PostAckPublishIntent) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_post_ack_publish_events_v4 SET state='completed',updated_at=?
            WHERE space_id=? AND key_epoch=? AND event_id=? AND state='acknowledged';
            """, on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, intent.spaceId)
                sqlite3_bind_int64(statement, 3, Int64(intent.keyEpoch)); bindText(statement, 4, intent.eventId)
                sqlite3_step(statement)
            }
        }
    }

    private func upsertPostAckPublishIntentUnlocked(record: EventRecord, routeScope: String, blobId: String?) throws {
        try withThrowingStatement("""
        INSERT INTO macos_post_ack_publish_intents_v3(
          space_id,key_epoch,event_id,route_scope,sync_key,source_revision,blob_id,state,updated_at
        ) VALUES(?,?,?,?,?,?,?,'pending_ack',?) ON CONFLICT(space_id,key_epoch,event_id,route_scope) DO NOTHING;
        """, on: writeDB) { statement in
            bindText(statement, 1, record.spaceId); sqlite3_bind_int64(statement, 2, Int64(record.keyEpoch))
            bindText(statement, 3, record.eventId); bindText(statement, 4, routeScope)
            bindText(statement, 5, record.syncKey); bindText(statement, 6, record.sourceRevision)
            bindOptionalText(statement, 7, blobId); bindText(statement, 8, Self.timestamp(Date())); try requireDone(statement)
        }
        try withThrowingStatement("""
        INSERT INTO macos_post_ack_publish_events_v4(
          space_id,key_epoch,event_id,sync_key,source_revision,blob_id,state,download_notified,updated_at
        ) VALUES(?,?,?,?,?,?,'pending_ack',0,?) ON CONFLICT(space_id,key_epoch,event_id) DO NOTHING;
        """, on: writeDB) { statement in
            bindText(statement, 1, record.spaceId); sqlite3_bind_int64(statement, 2, Int64(record.keyEpoch))
            bindText(statement, 3, record.eventId); bindText(statement, 4, record.syncKey)
            bindText(statement, 5, record.sourceRevision); bindOptionalText(statement, 6, blobId)
            bindText(statement, 7, Self.timestamp(Date())); try requireDone(statement)
        }
    }

    private func acknowledgePostAckPublishIntentUnlocked(
        spaceId: String, keyEpoch: Int, eventId: String, routeScope: String
    ) throws {
        try withThrowingStatement("""
        UPDATE macos_post_ack_publish_intents_v3 SET state='acknowledged',updated_at=?
        WHERE space_id=? AND key_epoch=? AND event_id=? AND route_scope=? AND state='pending_ack';
        """, on: writeDB) { statement in
            bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, spaceId)
            sqlite3_bind_int64(statement, 3, Int64(keyEpoch)); bindText(statement, 4, eventId)
            bindText(statement, 5, routeScope); try requireDone(statement)
        }
        try withThrowingStatement("""
        UPDATE macos_post_ack_publish_events_v4 SET state='acknowledged',updated_at=?
        WHERE space_id=? AND key_epoch=? AND event_id=? AND state='pending_ack';
        """, on: writeDB) { statement in
            bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, spaceId)
            sqlite3_bind_int64(statement, 3, Int64(keyEpoch)); bindText(statement, 4, eventId); try requireDone(statement)
        }
    }

    public func deferApplyAcks(eventIds: [String], seconds: Int) {
        guard !eventIds.isEmpty else { return }
        writeQueue.sync {
            for id in eventIds {
                try? withThrowingStatement("""
                UPDATE macos_pending_apply_acks_v2 SET attempts=attempts+1,next_retry_at=?,updated_at=? WHERE event_id=?
                  AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
                """, on: writeDB) { statement in
                    let now = Date(); bindText(statement, 1, Self.timestamp(now.addingTimeInterval(TimeInterval(seconds))))
                    bindText(statement, 2, Self.timestamp(now)); bindText(statement, 3, id); try requireDone(statement)
                }
            }
        }
    }

    public func nextApplyAckRetryDate() -> Date? {
        readQueue.sync {
            var value: Date?
            withStatement("""
            SELECT MIN(a.next_retry_at) FROM macos_pending_apply_acks_v2 a JOIN sync_state s ON s.singleton_id=1
            WHERE a.space_id=s.space_id AND a.key_epoch=s.key_epoch AND a.next_retry_at IS NOT NULL;
            """, on: readDB) { statement in
                if sqlite3_step(statement) == SQLITE_ROW, let text = colOptionalText(statement, 0) { value = Self.date(text) }
            }
            return value
        }
    }

    public func resetApplyAckRetryBackoff() {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_pending_apply_acks_v2 SET next_retry_at=NULL,updated_at=?
            WHERE (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) {
                bindText($0, 1, Self.timestamp(Date())); sqlite3_step($0)
            }
        }
    }

    public func hubCursor() -> (observed: Int64, applied: Int64, minimum: Int64) {
        readQueue.sync {
            var value: (Int64, Int64, Int64) = (0, 0, 0)
            withStatement("SELECT hub_observed_latest_seq,hub_applied_seq,hub_min_available_seq FROM sync_state WHERE singleton_id=1;", on: readDB) { statement in
                if sqlite3_step(statement) == SQLITE_ROW {
                    value = (sqlite3_column_int64(statement, 0), sqlite3_column_int64(statement, 1), sqlite3_column_int64(statement, 2))
                }
            }
            return value
        }
    }

    public func listSyncPeers(includeRevoked: Bool = false) -> [StoredSyncPeer] {
        readQueue.sync {
            var peers: [StoredSyncPeer] = []
            let sql = """
            SELECT device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at,revoked_at
            FROM sync_peers \(includeRevoked ? "" : "WHERE revoked_at IS NULL") ORDER BY device_name,device_id;
            """
            withStatement(sql, on: readDB) { statement in
                while sqlite3_step(statement) == SQLITE_ROW {
                    peers.append(.init(
                        deviceId: colText(statement, 0), deviceName: colText(statement, 1), platform: colText(statement, 2),
                        tlsSPKISHA256: colText(statement, 3), authenticatedEpoch: Int(sqlite3_column_int64(statement, 4)),
                        lanHost: colOptionalText(statement, 5), lanPort: colOptionalInt(statement, 6),
                        lastSeenAt: colOptionalText(statement, 7).map(Self.date),
                        revokedAt: colOptionalText(statement, 8).map(Self.date)
                    ))
                }
            }
            return peers
        }
    }

    public func upsertSyncPeer(_ peer: StoredSyncPeer) throws {
        try writeQueue.sync {
            try transaction { try upsertSyncPeerUnlocked(peer) }
        }
    }

    /// 保存轮换的唯一请求体与目标快照。密钥本身只在调用前写入 Keychain，不进入 SQLite。
    public func prepareOutgoingKeyRotation(
        rotationId: String, requestBody: Data, requestSHA256: String,
        spaceId: String, fromEpoch: Int, toEpoch: Int, hubTokenRotated: Bool,
        targets: [StoredSyncPeer]
    ) throws {
        try writeQueue.sync {
            try transaction {
                var preparedId: String?
                try withThrowingStatement("""
                SELECT rotation_id FROM macos_outgoing_key_rotations_v2
                WHERE space_id=? AND state='prepared' LIMIT 1;
                """, on: writeDB) { statement in
                    bindText(statement, 1, spaceId)
                    if sqlite3_step(statement) == SQLITE_ROW { preparedId = colText(statement, 0) }
                }
                if let preparedId {
                    guard preparedId == rotationId else { throw DatabaseWriteError.invalidRemoteIdentity }
                    return
                }
                let now = Self.timestamp(Date())
                try withThrowingStatement("""
                INSERT INTO macos_outgoing_key_rotations_v2(
                  rotation_id,request_body,request_sha256,space_id,from_key_epoch,to_key_epoch,
                  hub_token_rotated,state,created_at,updated_at
                ) VALUES(?,?,?,?,?,?,?,'prepared',?,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, rotationId)
                    _ = requestBody.withUnsafeBytes {
                        sqlite3_bind_blob(
                            statement, 2, $0.baseAddress, Int32($0.count),
                            unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                        )
                    }
                    bindText(statement, 3, requestSHA256); bindText(statement, 4, spaceId)
                    sqlite3_bind_int64(statement, 5, Int64(fromEpoch)); sqlite3_bind_int64(statement, 6, Int64(toEpoch))
                    sqlite3_bind_int(statement, 7, hubTokenRotated ? 1 : 0)
                    bindText(statement, 8, now); bindText(statement, 9, now); try requireDone(statement)
                }
                for target in targets where target.revokedAt == nil && target.authenticatedEpoch == fromEpoch {
                    try withThrowingStatement("""
                    INSERT INTO macos_outgoing_key_rotation_targets_v2(
                      rotation_id,target_device_id,target_device_name,state,updated_at
                    ) VALUES(?,?,?,'pending',?);
                    """, on: writeDB) { statement in
                        bindText(statement, 1, rotationId); bindText(statement, 2, target.deviceId)
                        bindText(statement, 3, target.deviceName); bindText(statement, 4, now); try requireDone(statement)
                    }
                }
            }
        }
    }

    public func preparedOutgoingKeyRotation(spaceId: String) -> StoredOutgoingKeyRotation? {
        readQueue.sync {
            var header: (String, Data, String, Int, Int, Bool)?
            withStatement("""
            SELECT rotation_id,request_body,request_sha256,from_key_epoch,to_key_epoch,hub_token_rotated
            FROM macos_outgoing_key_rotations_v2 WHERE space_id=? AND state='prepared' LIMIT 1;
            """, on: readDB) { statement in
                bindText(statement, 1, spaceId)
                if sqlite3_step(statement) == SQLITE_ROW {
                    let body = sqlite3_column_blob(statement, 1).map {
                        Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 1)))
                    } ?? Data()
                    header = (
                        colText(statement, 0), body, colText(statement, 2),
                        Int(sqlite3_column_int64(statement, 3)), Int(sqlite3_column_int64(statement, 4)),
                        sqlite3_column_int(statement, 5) != 0
                    )
                }
            }
            guard let header else { return nil }
            var targets: [OutgoingKeyRotationTarget] = []
            withStatement("""
            SELECT target_device_id,target_device_name,state,attempts
            FROM macos_outgoing_key_rotation_targets_v2 WHERE rotation_id=? ORDER BY target_device_name;
            """, on: readDB) { statement in
                bindText(statement, 1, header.0)
                while sqlite3_step(statement) == SQLITE_ROW {
                    targets.append(.init(
                        deviceId: colText(statement, 0), deviceName: colText(statement, 1),
                        state: colText(statement, 2), attempts: Int(sqlite3_column_int64(statement, 3))
                    ))
                }
            }
            return .init(
                rotationId: header.0, requestBody: header.1, requestSHA256: header.2,
                spaceId: spaceId, fromEpoch: header.3, toEpoch: header.4,
                hubTokenRotated: header.5, targets: targets
            )
        }
    }

    public func updateOutgoingKeyRotationTarget(
        rotationId: String, deviceId: String, delivered: Bool,
        terminalFailure: Bool = true, error: String? = nil
    ) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_outgoing_key_rotation_targets_v2
            SET state=?,attempts=attempts+1,last_error=?,updated_at=?
            WHERE rotation_id=? AND target_device_id=? AND state='pending';
            """, on: writeDB) { statement in
                bindText(statement, 1, delivered ? "delivered" : (terminalFailure ? "failed" : "pending"))
                bindOptionalText(statement, 2, error); bindText(statement, 3, Self.timestamp(Date()))
                bindText(statement, 4, rotationId); bindText(statement, 5, deviceId); sqlite3_step(statement)
            }
        }
    }

    /// 激活同空间新 epoch；只更新密钥边界与 peer epoch，不触碰 sender 高水位、历史、收据或 Outbox。
    /// 返回 true 表示完全相同的 rotation_id 已提交过。
    public func commitKeyRotation(
        rotationId: String, requestSHA256: String, spaceId: String,
        fromEpoch: Int, toEpoch: Int, senderDeviceId: String,
        activatePreparedOutgoing: Bool = false
    ) throws -> Bool {
        try writeQueue.sync {
            var replay = false
            try transaction {
                var existing: (String, String, Int, Int, String)?
                try withThrowingStatement("""
                SELECT request_sha256,space_id,from_key_epoch,to_key_epoch,sender_device_id
                FROM macos_key_rotations_v2 WHERE rotation_id=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, rotationId)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existing = (
                            colText(statement, 0), colText(statement, 1),
                            Int(sqlite3_column_int64(statement, 2)), Int(sqlite3_column_int64(statement, 3)),
                            colText(statement, 4)
                        )
                    }
                }
                if let existing {
                    guard existing.0 == requestSHA256, existing.1 == spaceId,
                          existing.2 == fromEpoch, existing.3 == toEpoch,
                          existing.4 == senderDeviceId else {
                        throw DatabaseWriteError.invalidRemoteIdentity
                    }
                    replay = true
                    return
                }

                var currentSpace = ""; var currentEpoch = 0
                try withThrowingStatement("SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1;", on: writeDB) { statement in
                    guard sqlite3_step(statement) == SQLITE_ROW else {
                        throw DatabaseWriteError.sqlite("sync_state 单例行缺失")
                    }
                    currentSpace = colText(statement, 0)
                    currentEpoch = Int(sqlite3_column_int64(statement, 1))
                }
                guard currentSpace == spaceId, currentEpoch == fromEpoch, toEpoch > fromEpoch else {
                    throw DatabaseWriteError.invalidRemoteIdentity
                }
                try withThrowingStatement("""
                UPDATE sync_state SET key_epoch=?,storage_generation=storage_generation+1,updated_at=?
                WHERE singleton_id=1 AND space_id=? AND key_epoch=?;
                """, on: writeDB) { statement in
                    sqlite3_bind_int64(statement, 1, Int64(toEpoch)); bindText(statement, 2, Self.timestamp(Date()))
                    bindText(statement, 3, spaceId); sqlite3_bind_int64(statement, 4, Int64(fromEpoch)); try requireDone(statement)
                }
                guard sqlite3_changes(writeDB) == 1 else { throw DatabaseWriteError.invalidRemoteIdentity }
                try withThrowingStatement("""
                UPDATE sync_peers SET authenticated_epoch=? WHERE revoked_at IS NULL;
                """, on: writeDB) { statement in
                    sqlite3_bind_int64(statement, 1, Int64(toEpoch)); try requireDone(statement)
                }
                try withThrowingStatement("""
                INSERT INTO macos_key_rotations_v2(
                  rotation_id,request_sha256,space_id,from_key_epoch,to_key_epoch,sender_device_id,committed_at
                ) VALUES(?,?,?,?,?,?,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, rotationId); bindText(statement, 2, requestSHA256)
                    bindText(statement, 3, spaceId); sqlite3_bind_int64(statement, 4, Int64(fromEpoch))
                    sqlite3_bind_int64(statement, 5, Int64(toEpoch)); bindText(statement, 6, senderDeviceId)
                    bindText(statement, 7, Self.timestamp(Date())); try requireDone(statement)
                }
                if activatePreparedOutgoing {
                    try withThrowingStatement("""
                    UPDATE macos_outgoing_key_rotations_v2 SET state='activated',updated_at=?
                    WHERE rotation_id=? AND request_sha256=? AND state='prepared';
                    """, on: writeDB) { statement in
                        bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, rotationId)
                        bindText(statement, 3, requestSHA256); try requireDone(statement)
                    }
                    guard sqlite3_changes(writeDB) == 1 else { throw DatabaseWriteError.invalidRemoteIdentity }
                }
            }
            return replay
        }
    }

    private func upsertSyncPeerUnlocked(_ peer: StoredSyncPeer) throws {
        try withThrowingStatement("""
            INSERT INTO sync_peers(device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at,last_lan_cursor,revoked_at)
            VALUES(?,?,?,?,?,?,?,?,0,?) ON CONFLICT(device_id) DO UPDATE SET
              device_name=excluded.device_name,platform=excluded.platform,tls_spki_sha256=excluded.tls_spki_sha256,
              authenticated_epoch=excluded.authenticated_epoch,lan_host=COALESCE(excluded.lan_host,sync_peers.lan_host),
              lan_port=COALESCE(excluded.lan_port,sync_peers.lan_port),last_seen_at=excluded.last_seen_at,revoked_at=excluded.revoked_at;
            """, on: writeDB) { statement in
                bindText(statement, 1, peer.deviceId); bindText(statement, 2, peer.deviceName); bindText(statement, 3, peer.platform)
                bindText(statement, 4, peer.tlsSPKISHA256); sqlite3_bind_int64(statement, 5, Int64(peer.authenticatedEpoch))
                bindOptionalText(statement, 6, peer.lanHost); bindOptionalInt(statement, 7, peer.lanPort)
                bindOptionalText(statement, 8, peer.lastSeenAt.map(Self.timestamp)); bindOptionalText(statement, 9, peer.revokedAt.map(Self.timestamp))
                try requireDone(statement)
        }
        guard peer.revokedAt == nil else { return }
        let now = Self.timestamp(Date())
        let targetScope = "peer:\(peer.deviceId)"
        try withThrowingStatement("""
        INSERT OR IGNORE INTO sync_outbox_deliveries(outbox_id,target_scope,state,attempts,created_at,updated_at)
        SELECT id,?,'pending',0,?,? FROM sync_outbox;
        """, on: writeDB) { statement in
            bindText(statement, 1, targetScope); bindText(statement, 2, now); bindText(statement, 3, now)
            try requireDone(statement)
        }
        var snapshots: [(String, Int, String, String, String, String, Bool)] = []
        try withThrowingStatement("""
        SELECT e.space_id,e.key_epoch,e.sync_key,e.source_revision,e.blob_id,
          MIN(e.snapshot_file),MIN(e.is_generated_zip)
        FROM macos_outbox_blob_events_v5 e
        JOIN sync_outbox o ON o.id=e.outbox_id AND o.event_id=e.event_id
        JOIN sync_state s ON s.singleton_id=1 AND s.space_id=e.space_id AND s.key_epoch=e.key_epoch
        GROUP BY e.space_id,e.key_epoch,e.sync_key,e.source_revision,e.blob_id;
        """, on: writeDB) { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                snapshots.append((
                    colText(statement, 0), Int(sqlite3_column_int64(statement, 1)), colText(statement, 2),
                    colText(statement, 3), colText(statement, 4), colText(statement, 5),
                    sqlite3_column_int(statement, 6) != 0
                ))
            }
        }
        for snapshot in snapshots {
            try withThrowingStatement("""
            INSERT OR IGNORE INTO macos_blob_route_jobs_v3(
              space_id,key_epoch,sync_key,source_revision,blob_id,target_scope,transfer_id,snapshot_file,
              is_generated_zip,state,attempts,next_retry_at,last_error,created_at,updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,'pending',0,NULL,NULL,?,?);
            """, on: writeDB) { statement in
                bindText(statement, 1, snapshot.0); sqlite3_bind_int64(statement, 2, Int64(snapshot.1))
                bindText(statement, 3, snapshot.2); bindText(statement, 4, snapshot.3); bindText(statement, 5, snapshot.4)
                bindText(statement, 6, targetScope); bindText(statement, 7, SyncCrypto.uuidV7()); bindText(statement, 8, snapshot.5)
                sqlite3_bind_int(statement, 9, snapshot.6 ? 1 : 0); bindText(statement, 10, now); bindText(statement, 11, now)
                try requireDone(statement)
            }
        }
    }

    public func lanCursor(peerId: String) -> Int64 {
        readQueue.sync {
            var value: Int64 = 0
            withStatement("SELECT last_lan_cursor FROM sync_peers WHERE device_id=? AND revoked_at IS NULL;", on: readDB) {
                bindText($0, 1, peerId); if sqlite3_step($0) == SQLITE_ROW { value = sqlite3_column_int64($0, 0) }
            }
            return value
        }
    }

    public func updateLanCursor(peerId: String, cursor: Int64) throws {
        try writeQueue.sync {
            try withThrowingStatement("""
            UPDATE sync_peers SET last_lan_cursor=MAX(last_lan_cursor,?),last_seen_at=?
            WHERE device_id=? AND revoked_at IS NULL;
            """, on: writeDB) { statement in
                sqlite3_bind_int64(statement, 1, cursor); bindText(statement, 2, Self.timestamp(Date()))
                bindText(statement, 3, peerId); try requireDone(statement)
            }
        }
    }

    public func refreshPeerRoute(deviceId: String, host: String?, port: Int) throws {
        try writeQueue.sync {
            try withThrowingStatement("""
            UPDATE sync_peers SET lan_host=COALESCE(?,lan_host),lan_port=?,last_seen_at=?
            WHERE device_id=? AND revoked_at IS NULL;
            """, on: writeDB) { statement in
                bindOptionalText(statement, 1, host); sqlite3_bind_int64(statement, 2, Int64(port))
                bindText(statement, 3, Self.timestamp(Date())); bindText(statement, 4, deviceId); try requireDone(statement)
            }
        }
    }

    public func requeueInflightDeliveries(targetScope: String) throws {
        try writeQueue.sync {
            try withThrowingStatement("""
            UPDATE sync_outbox_deliveries SET state='pending',next_retry_at=NULL,last_error='route_generation_changed',updated_at=?
            WHERE target_scope=? AND state='in_flight';
            """, on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, targetScope); try requireDone(statement)
            }
        }
    }

    public func revokePeer(deviceId: String, revoked: Bool) throws {
        try writeQueue.sync {
            try withThrowingStatement("UPDATE sync_peers SET revoked_at=?,last_seen_at=NULL WHERE device_id=?;", on: writeDB) { statement in
                bindOptionalText(statement, 1, revoked ? Self.timestamp(Date()) : nil); bindText(statement, 2, deviceId); try requireDone(statement)
            }
        }
    }

    public func registerBlobTransfer(
        transferId: String, syncKey: String, blobId: String, plaintextSHA256: String,
        direction: String, sourceKind: String, snapshotFile: String?, plaintextBytes: Int64,
        ciphertextBytes: Int64, chunkCount: Int, isGeneratedZIP: Bool = false,
        sourceRevision explicitSourceRevision: String? = nil,
        leaseId: String? = nil
    ) throws -> Int {
        try writeQueue.sync {
            var generation = 1
            try requireActiveSpace { spaceId, epoch in
                try withThrowingStatement("""
                INSERT INTO sync_blob_transfers(transfer_id,space_id,key_epoch,sync_key,blob_id,plaintext_sha256,
                  direction,source_kind,snapshot_file,plaintext_bytes,ciphertext_bytes,chunk_size,chunk_count,state,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,'pending',?)
                ON CONFLICT(transfer_id) DO UPDATE SET attempt_generation=attempt_generation+1,state='pending',last_error=NULL,updated_at=excluded.updated_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, transferId); bindText(statement, 2, spaceId); sqlite3_bind_int64(statement, 3, Int64(epoch))
                    bindText(statement, 4, syncKey); bindText(statement, 5, blobId); bindText(statement, 6, plaintextSHA256)
                    bindText(statement, 7, direction); bindText(statement, 8, sourceKind); bindOptionalText(statement, 9, snapshotFile)
                    sqlite3_bind_int64(statement, 10, plaintextBytes); sqlite3_bind_int64(statement, 11, ciphertextBytes)
                    sqlite3_bind_int64(statement, 12, Int64(ProtocolV2.blobChunkBytes)); sqlite3_bind_int64(statement, 13, Int64(chunkCount))
                    bindText(statement, 14, Self.timestamp(Date())); try requireDone(statement)
                }
                try withThrowingStatement("SELECT attempt_generation FROM sync_blob_transfers WHERE transfer_id=?;", on: writeDB) { statement in
                    bindText(statement, 1, transferId)
                    if sqlite3_step(statement) == SQLITE_ROW { generation = Int(sqlite3_column_int64(statement, 0)) }
                }
                var sourceRevision = explicitSourceRevision ?? ""
                if explicitSourceRevision == nil {
                    try withThrowingStatement("SELECT source_revision FROM clipboard_items WHERE sync_key=?;", on: writeDB) { statement in
                        bindText(statement, 1, syncKey)
                        if sqlite3_step(statement) == SQLITE_ROW { sourceRevision = colText(statement, 0) }
                    }
                }
                try withThrowingStatement("""
                INSERT INTO macos_blob_transfer_kinds(transfer_id,is_generated_zip,source_revision,updated_at) VALUES(?,?,?,?)
                ON CONFLICT(transfer_id) DO UPDATE SET is_generated_zip=excluded.is_generated_zip,
                  source_revision=excluded.source_revision,updated_at=excluded.updated_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, transferId); sqlite3_bind_int(statement, 2, isGeneratedZIP ? 1 : 0)
                    bindText(statement, 3, sourceRevision); bindText(statement, 4, Self.timestamp(Date())); try requireDone(statement)
                }
                var persistedSnapshot: String?
                try withThrowingStatement(
                    "SELECT snapshot_file FROM sync_blob_transfers WHERE transfer_id=?;", on: writeDB
                ) { statement in
                    bindText(statement, 1, transferId)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        persistedSnapshot = colOptionalText(statement, 0)
                    }
                }
                if let persistedSnapshot, !sourceRevision.isEmpty {
                    let now = Self.timestamp(Date())
                    try withThrowingStatement("""
                    INSERT INTO macos_blob_version_bindings_v5(
                      space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id,snapshot_file,
                      is_generated_zip,created_at,updated_at
                    ) VALUES(?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id) DO UPDATE SET
                      snapshot_file=excluded.snapshot_file,is_generated_zip=excluded.is_generated_zip,
                      updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision)
                        bindText(statement, 5, blobId); bindText(statement, 6, transferId)
                        bindText(statement, 7, persistedSnapshot)
                        sqlite3_bind_int(statement, 8, isGeneratedZIP ? 1 : 0)
                        bindText(statement, 9, now); bindText(statement, 10, now); try requireDone(statement)
                    }
                }
                if let leaseId {
                    try withThrowingStatement("""
                    UPDATE macos_file_leases_v2 SET state='transferred',transfer_id=?,updated_at=?
                    WHERE lease_id=? AND space_id=? AND key_epoch=? AND source_revision=? AND state='creating';
                    """, on: writeDB) { statement in
                        bindText(statement, 1, transferId); bindText(statement, 2, Self.timestamp(Date()))
                        bindText(statement, 3, leaseId); bindText(statement, 4, spaceId)
                        sqlite3_bind_int64(statement, 5, Int64(epoch)); bindText(statement, 6, sourceRevision); try requireDone(statement)
                    }
                    guard sqlite3_changes(writeDB) == 1 else { throw DatabaseWriteError.invalidRemoteIdentity }
                }
            }
            return generation
        }
    }

    public func isCurrentContentVersion(syncKey: String, sourceRevision: String, blobId: String? = nil) -> Bool {
        readQueue.sync {
            var valid = false
            withStatement("SELECT source_revision,blob_id FROM clipboard_items WHERE sync_key=? AND deleted_at IS NULL;", on: readDB) {
                bindText($0, 1, syncKey)
                if sqlite3_step($0) == SQLITE_ROW {
                    valid = colText($0, 0) == sourceRevision && (blobId == nil || colOptionalText($0, 1) == blobId)
                }
            }
            return valid
        }
    }

    public func enqueueBlobRouteJob(
        syncKey: String, sourceRevision: String, blobId: String, targetScope: String,
        transferId: String, snapshotFile: String, isGeneratedZIP: Bool
    ) throws {
        try writeQueue.sync {
            try requireActiveSpace { spaceId, epoch in
                let now = Self.timestamp(Date())
                try withThrowingStatement("""
                INSERT INTO macos_blob_route_jobs_v3(
                  space_id,key_epoch,sync_key,source_revision,blob_id,target_scope,transfer_id,snapshot_file,
                  is_generated_zip,state,attempts,next_retry_at,last_error,created_at,updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,'pending',0,NULL,NULL,?,?)
                ON CONFLICT(space_id,key_epoch,sync_key,source_revision,blob_id,target_scope) DO UPDATE SET
                  transfer_id=excluded.transfer_id,snapshot_file=excluded.snapshot_file,is_generated_zip=excluded.is_generated_zip,
                  state=CASE WHEN macos_blob_route_jobs_v3.state='completed' THEN 'completed' ELSE 'pending' END,
                  next_retry_at=NULL,last_error=NULL,updated_at=excluded.updated_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                    bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision); bindText(statement, 5, blobId)
                    bindText(statement, 6, targetScope); bindText(statement, 7, transferId); bindText(statement, 8, snapshotFile)
                    sqlite3_bind_int(statement, 9, isGeneratedZIP ? 1 : 0)
                    bindText(statement, 10, now); bindText(statement, 11, now); try requireDone(statement)
                }
            }
        }
    }

    public func markBlobRouteJobRunning(
        syncKey: String, sourceRevision: String, blobId: String, targetScope: String
    ) throws {
        try updateBlobRouteJob(
            syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId,
            targetScope: targetScope, state: "running", error: nil, retryAfter: nil
        )
    }

    public func failBlobRouteJob(
        syncKey: String, sourceRevision: String, blobId: String, targetScope: String,
        error: String, retryAfter: Int
    ) {
        try? updateBlobRouteJob(
            syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId,
            targetScope: targetScope, state: "failed", error: error, retryAfter: retryAfter
        )
    }

    public func pendingBlobRouteJobs(limit: Int = 32) -> [BlobRouteJob] {
        readQueue.sync {
            var jobs: [BlobRouteJob] = []
            withStatement("""
            SELECT j.space_id,j.key_epoch,j.sync_key,j.source_revision,j.blob_id,j.target_scope,
              j.transfer_id,j.snapshot_file,j.is_generated_zip,j.attempts
            FROM macos_blob_route_jobs_v3 j JOIN sync_state s ON s.singleton_id=1
              AND s.space_id=j.space_id AND s.key_epoch=j.key_epoch
            WHERE j.state IN ('pending','failed') AND (j.next_retry_at IS NULL OR j.next_retry_at<=?)
              AND (EXISTS(SELECT 1 FROM clipboard_items i WHERE i.sync_key=j.sync_key
                    AND i.source_revision=j.source_revision AND (i.blob_id IS NULL OR i.blob_id=j.blob_id)
                    AND i.deleted_at IS NULL)
                OR EXISTS(SELECT 1 FROM macos_outbox_blob_events_v5 e JOIN sync_outbox o ON o.id=e.outbox_id
                    WHERE e.space_id=j.space_id AND e.key_epoch=j.key_epoch AND e.sync_key=j.sync_key
                      AND e.source_revision=j.source_revision AND e.blob_id=j.blob_id))
            ORDER BY j.updated_at LIMIT ?;
            """, on: readDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); sqlite3_bind_int64(statement, 2, Int64(max(1, min(limit, 100))))
                while sqlite3_step(statement) == SQLITE_ROW {
                    jobs.append(.init(
                        spaceId: colText(statement, 0), keyEpoch: Int(sqlite3_column_int64(statement, 1)),
                        syncKey: colText(statement, 2), sourceRevision: colText(statement, 3),
                        blobId: colText(statement, 4), targetScope: colText(statement, 5),
                        transferId: colText(statement, 6), snapshotFile: colText(statement, 7),
                        isGeneratedZIP: sqlite3_column_int(statement, 8) != 0,
                        attempts: Int(sqlite3_column_int64(statement, 9))
                    ))
                }
            }
            return jobs
        }
    }

    public func nextBlobRouteJobRetryDate() -> Date? {
        readQueue.sync {
            var value: Date?
            withStatement("""
            SELECT MIN(j.next_retry_at) FROM macos_blob_route_jobs_v3 j JOIN sync_state s ON s.singleton_id=1
              AND s.space_id=j.space_id AND s.key_epoch=j.key_epoch
            WHERE j.state='failed' AND j.next_retry_at IS NOT NULL;
            """, on: readDB) {
                if sqlite3_step($0) == SQLITE_ROW, let text = colOptionalText($0, 0) { value = Self.date(text) }
            }
            return value
        }
    }

    public func isDispatchableBlobVersion(
        syncKey: String, sourceRevision: String, blobId: String
    ) -> Bool {
        readQueue.sync {
            var valid = false
            withStatement("""
            SELECT 1
            FROM sync_state s
            WHERE s.singleton_id=1 AND (
              EXISTS(SELECT 1 FROM clipboard_items i WHERE i.sync_key=? AND i.source_revision=?
                AND (i.blob_id IS NULL OR i.blob_id=?) AND i.deleted_at IS NULL)
              OR EXISTS(SELECT 1 FROM macos_outbox_blob_events_v5 e
                WHERE e.space_id=s.space_id AND e.key_epoch=s.key_epoch
                  AND e.sync_key=? AND e.source_revision=? AND e.blob_id=?))
            LIMIT 1;
            """, on: readDB) { statement in
                bindText(statement, 1, syncKey); bindText(statement, 2, sourceRevision); bindText(statement, 3, blobId)
                bindText(statement, 4, syncKey); bindText(statement, 5, sourceRevision); bindText(statement, 6, blobId)
                valid = sqlite3_step(statement) == SQLITE_ROW
            }
            return valid
        }
    }

    public func cancelBlobRouteJobs(transferId: String) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_blob_route_jobs_v3 SET state='cancelled',next_retry_at=NULL,last_error='cancelled',updated_at=?
            WHERE transfer_id=? AND state IN ('pending','running','failed')
              AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) {
                bindText($0, 1, Self.timestamp(Date())); bindText($0, 2, transferId); sqlite3_step($0)
            }
        }
    }

    public func retryBlobRouteJobs(transferId: String) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_blob_route_jobs_v3 SET state='pending',next_retry_at=NULL,last_error=NULL,updated_at=?
            WHERE transfer_id=? AND state IN ('cancelled','failed')
              AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) {
                bindText($0, 1, Self.timestamp(Date())); bindText($0, 2, transferId); sqlite3_step($0)
            }
        }
    }

    public func requeueBlobRouteJobs(targetScope: String) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_blob_route_jobs_v3 SET state='pending',next_retry_at=NULL,
              last_error='route_generation_changed',updated_at=?
            WHERE target_scope=? AND state IN ('running','failed','cancelled')
              AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) {
                bindText($0, 1, Self.timestamp(Date())); bindText($0, 2, targetScope); sqlite3_step($0)
            }
        }
    }

    private func updateBlobRouteJob(
        syncKey: String, sourceRevision: String, blobId: String, targetScope: String,
        state: String, error: String?, retryAfter: Int?
    ) throws {
        try writeQueue.sync {
            let now = Date()
            try withThrowingStatement("""
            UPDATE macos_blob_route_jobs_v3 SET state=?,attempts=attempts+1,next_retry_at=?,last_error=?,updated_at=?
            WHERE sync_key=? AND source_revision=? AND blob_id=? AND target_scope=?
              AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) { statement in
                bindText(statement, 1, state)
                bindOptionalText(statement, 2, retryAfter.map { Self.timestamp(now.addingTimeInterval(TimeInterval($0))) })
                bindOptionalText(statement, 3, error); bindText(statement, 4, Self.timestamp(now))
                bindText(statement, 5, syncKey); bindText(statement, 6, sourceRevision)
                bindText(statement, 7, blobId); bindText(statement, 8, targetScope); try requireDone(statement)
            }
        }
    }

    public func createFileLease(
        path: String, syncKey: String, sourceRevision: String, purpose: String,
        reservedBytes: Int64,
        expiresAfter: TimeInterval = 3600
    ) throws -> String {
        guard reservedBytes >= 0 else { throw DatabaseWriteError.invalidRemoteIdentity }
        return try writeQueue.sync {
            let leaseId = SyncCrypto.uuidV7(); let now = Date()
            try transaction {
                try requireActiveSpace { spaceId, epoch in
                    try reserveFileLeaseUnlocked(
                        leaseId: leaseId, spaceId: spaceId, epoch: epoch, syncKey: syncKey,
                        sourceRevision: sourceRevision, path: path, purpose: purpose,
                        reservedBytes: reservedBytes, state: "creating", transferId: nil,
                        expiresAt: now.addingTimeInterval(expiresAfter), now: now
                    )
                }
            }
            return leaseId
        }
    }

    public func finishFileLease(_ leaseId: String, published: Bool) {
        writeQueue.sync {
            withStatement("UPDATE macos_file_leases_v2 SET state=?,updated_at=? WHERE lease_id=?;", on: writeDB) {
                _ = published
                bindText($0, 1, "released"); bindText($0, 2, Self.timestamp(Date()))
                bindText($0, 3, leaseId); sqlite3_step($0)
            }
        }
    }

    private func reserveFileLeaseUnlocked(
        leaseId: String, spaceId: String, epoch: Int, syncKey: String, sourceRevision: String,
        path: String, purpose: String, reservedBytes: Int64, state: String,
        transferId: String?, expiresAt: Date, now: Date
    ) throws {
        let nowText = Self.timestamp(now)
        try withThrowingStatement("""
        UPDATE macos_file_leases_v2 SET state='released',updated_at=?
        WHERE state IN ('creating','transferred','published') AND expires_at<=?;
        """, on: writeDB) { statement in
            bindText(statement, 1, nowText); bindText(statement, 2, nowText); try requireDone(statement)
        }
        var reservedRemaining: Int64 = 0
        try withThrowingStatement("""
        SELECT path,reserved_bytes FROM macos_file_leases_v2
        WHERE state IN ('creating','transferred') AND expires_at>?;
        """, on: writeDB) { statement in
            bindText(statement, 1, nowText)
            while sqlite3_step(statement) == SQLITE_ROW {
                let leasePath = colText(statement, 0)
                let reservation = max(0, sqlite3_column_int64(statement, 1))
                let materialized = Self.fileSize(URL(fileURLWithPath: leasePath))
                let remaining = max(0, reservation - materialized)
                guard reservedRemaining <= Int64.max - remaining else {
                    throw DatabaseWriteError.sqlite("file_lease_quota_overflow")
                }
                reservedRemaining += remaining
            }
        }
        let volumeAvailable = (try? dataDir.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage) ?? 0
        let safeAvailable = max(0, volumeAvailable - 64 * 1_024 * 1_024)
        let configuredLimit = Int64(max(0, loadSettings().maxStorageMB)) * 1_024 * 1_024
        let currentUsage = storageBreakdownUnlocked().totalBytes
        let diskBudget = safeAvailable - min(safeAvailable, reservedRemaining)
        let appBudget: Int64
        if configuredLimit == 0 {
            appBudget = Int64.max
        } else {
            let afterUsage = configuredLimit - min(configuredLimit, currentUsage)
            appBudget = afterUsage - min(afterUsage, reservedRemaining)
        }
        guard reservedBytes <= diskBudget, reservedBytes <= appBudget else {
            throw DatabaseWriteError.sqlite("file_lease_quota_exceeded")
        }
        try withThrowingStatement("""
        INSERT INTO macos_file_leases_v2(
          lease_id,space_id,key_epoch,sync_key,source_revision,path,purpose,reserved_bytes,state,transfer_id,
          expires_at,created_at,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?);
        """, on: writeDB) { statement in
            bindText(statement, 1, leaseId); bindText(statement, 2, spaceId); sqlite3_bind_int64(statement, 3, Int64(epoch))
            bindText(statement, 4, syncKey); bindText(statement, 5, sourceRevision); bindText(statement, 6, path)
            bindText(statement, 7, purpose); sqlite3_bind_int64(statement, 8, reservedBytes); bindText(statement, 9, state)
            bindOptionalText(statement, 10, transferId); bindText(statement, 11, Self.timestamp(expiresAt))
            bindText(statement, 12, nowText); bindText(statement, 13, nowText); try requireDone(statement)
        }
    }

    public func listTransferTasks(limit: Int = 100) -> [TransferTask] {
        readQueue.sync {
            var values: [TransferTask] = []
            withStatement("""
            SELECT t.transfer_id,t.sync_key,t.direction,t.source_kind,t.plaintext_bytes,t.verified_ranges,t.chunk_size,t.state,t.last_error
            FROM sync_blob_transfers t JOIN sync_state s ON s.singleton_id=1
              AND s.space_id=t.space_id AND s.key_epoch=t.key_epoch
            ORDER BY t.updated_at DESC LIMIT ?;
            """, on: readDB) { s in
                sqlite3_bind_int64(s, 1, Int64(limit))
                while sqlite3_step(s) == SQLITE_ROW {
                    let total = sqlite3_column_int64(s, 4); let count = BlobRangeCodec.decode(colText(s, 5)).count
                    let completed = min(total, Int64(count) * sqlite3_column_int64(s, 6))
                    values.append(.init(transferId: colText(s, 0), syncKey: colText(s, 1), title: colText(s, 1),
                                        direction: colText(s, 2), sourceKind: colText(s, 3), completedBytes: completed,
                                        totalBytes: total, state: colText(s, 7), lastError: colOptionalText(s, 8)))
                }
            }
            return values
        }
    }

    public func markBlobRouteReady(
        syncKey: String, sourceRevision: String, blobId: String, targetScope: String
    ) throws {
        try writeQueue.sync {
            try transaction {
                let now = Self.timestamp(Date())
                try requireActiveSpace { spaceId, epoch in
                    var currentBlobId: String?; var currentRevision = ""
                    try withThrowingStatement("SELECT blob_id,source_revision FROM clipboard_items WHERE sync_key=?;", on: writeDB) { statement in
                        bindText(statement, 1, syncKey)
                        if sqlite3_step(statement) == SQLITE_ROW {
                            currentBlobId = colOptionalText(statement, 0); currentRevision = colText(statement, 1)
                        }
                    }
                    let isCurrent = currentRevision == sourceRevision
                        && (currentBlobId == nil || currentBlobId == blobId)
                    var isRetainedEvent = false
                    try withThrowingStatement("""
                    SELECT 1 FROM macos_outbox_blob_events_v5
                    WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=? AND blob_id=? LIMIT 1;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision)
                        bindText(statement, 5, blobId); isRetainedEvent = sqlite3_step(statement) == SQLITE_ROW
                    }
                    var transferReady = false
                    try withThrowingStatement("""
                    SELECT 1 FROM sync_blob_transfers t JOIN macos_blob_transfer_kinds k ON k.transfer_id=t.transfer_id
                    WHERE t.space_id=? AND t.key_epoch=? AND t.sync_key=? AND t.blob_id=? AND t.state='completed'
                      AND (k.source_revision='' OR k.source_revision=?) LIMIT 1;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, blobId); bindText(statement, 5, sourceRevision)
                        transferReady = sqlite3_step(statement) == SQLITE_ROW
                    }
                    guard (isCurrent || isRetainedEvent), transferReady else {
                        throw DatabaseWriteError.invalidRemoteIdentity
                    }
                    try withThrowingStatement("""
                    INSERT INTO macos_blob_route_facts_v3(space_id,key_epoch,sync_key,source_revision,blob_id,target_scope,ready,updated_at)
                    VALUES(?,?,?,?,?,?,1,?) ON CONFLICT(space_id,key_epoch,sync_key,source_revision,blob_id,target_scope)
                    DO UPDATE SET ready=1,updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision)
                        bindText(statement, 5, blobId); bindText(statement, 6, targetScope)
                        bindText(statement, 7, now); try requireDone(statement)
                    }
                    try withThrowingStatement("""
                    UPDATE macos_blob_route_jobs_v3 SET state='completed',next_retry_at=NULL,last_error=NULL,updated_at=?
                    WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=? AND blob_id=? AND target_scope=?;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, now); bindText(statement, 2, spaceId); sqlite3_bind_int64(statement, 3, Int64(epoch))
                        bindText(statement, 4, syncKey); bindText(statement, 5, sourceRevision)
                        bindText(statement, 6, blobId); bindText(statement, 7, targetScope); try requireDone(statement)
                    }
                    if targetScope == "hub", isCurrent {
                        try setBlobVersionReadyUnlocked(
                            spaceId: spaceId, epoch: epoch, syncKey: syncKey,
                            sourceRevision: sourceRevision, blobId: blobId,
                            hubReady: true, now: now
                        )
                    }
                }
            }
        }
    }

    public func updateBlobTransfer(
        transferId: String, verifiedRanges: String, state: String, error: String? = nil, generation: Int
    ) throws -> Bool {
        try writeQueue.sync {
            var changed = false
            try withThrowingStatement("""
            UPDATE sync_blob_transfers SET verified_ranges=?,state=?,last_error=?,updated_at=?
            WHERE transfer_id=? AND attempt_generation=?
              AND (space_id,key_epoch)=(SELECT space_id,key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) { statement in
                bindText(statement, 1, verifiedRanges); bindText(statement, 2, state); bindOptionalText(statement, 3, error)
                bindText(statement, 4, Self.timestamp(Date())); bindText(statement, 5, transferId)
                sqlite3_bind_int64(statement, 6, Int64(generation)); try requireDone(statement)
                changed = sqlite3_changes(writeDB) == 1
            }
            return changed
        }
    }

    public func attachCompletedBlob(syncKey: String, sourceRevision: String, blobId: String) throws {
        try writeQueue.sync {
            try transaction {
                var current: (blobId: String?, revision: String)?
                try withThrowingStatement("SELECT blob_id,source_revision FROM clipboard_items WHERE sync_key=?;", on: writeDB) { statement in
                    bindText(statement, 1, syncKey)
                    if sqlite3_step(statement) == SQLITE_ROW { current = (colOptionalText(statement, 0), colText(statement, 1)) }
                }
                guard let current, current.revision == sourceRevision else { throw DatabaseWriteError.invalidRemoteIdentity }
                guard current.blobId != blobId else { return }
                guard try loadBlobVersionMaterialUnlocked(
                    syncKey: syncKey, sourceRevision: sourceRevision, blobId: blobId
                ) != nil else {
                    throw DatabaseWriteError.sqlite("Blob 尚未完成验证")
                }
                try withThrowingStatement("""
                UPDATE clipboard_items SET blob_id=?,remote_file_state=NULL WHERE sync_key=? AND source_revision=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, blobId); bindText(statement, 2, syncKey)
                    bindText(statement, 3, sourceRevision); try requireDone(statement)
                }
                guard sqlite3_changes(writeDB) == 1 else { throw DatabaseWriteError.invalidRemoteIdentity }
                guard let item = try loadItemUnlocked(itemId: syncKey) else { throw DatabaseWriteError.invalidLocalIdentity }
                try enqueueItemEventUnlocked(item, operation: .upsertItem, lane: .realtime)
                try requireActiveSpace { spaceId, epoch in
                    var hubReady = false
                    try withThrowingStatement("""
                    SELECT 1 FROM macos_blob_route_facts_v3
                    WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=?
                      AND blob_id=? AND target_scope='hub' AND ready=1 LIMIT 1;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision); bindText(statement, 5, blobId)
                        hubReady = sqlite3_step(statement) == SQLITE_ROW
                    }
                    try setBlobVersionReadyUnlocked(
                        spaceId: spaceId, epoch: epoch, syncKey: syncKey, sourceRevision: sourceRevision,
                        blobId: blobId, localReady: true, hubReady: hubReady, now: Self.timestamp(Date())
                    )
                }
            }
        }
    }

    public func queueSourceIconRoute(
        hash: String, localFile: String?, keyEpoch: Int,
        targetScope: String, direction: String
    ) throws {
        guard hash.count == 64, hash == hash.lowercased(), hash.utf8.allSatisfy({
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }), keyEpoch >= 1, !targetScope.isEmpty,
           direction == "upload" || direction == "download" else {
            throw DatabaseWriteError.invalidRemoteIdentity
        }
        try writeQueue.sync {
            try withThrowingStatement("""
            INSERT INTO macos_source_icon_routes_v2(
              icon_hash,key_epoch,target_scope,direction,local_file,state,last_error,updated_at
            ) VALUES(?,?,?,?,?,'pending',NULL,?)
            ON CONFLICT(icon_hash,key_epoch,target_scope) DO UPDATE SET
              direction=excluded.direction,local_file=COALESCE(excluded.local_file,local_file),
              state=CASE WHEN macos_source_icon_routes_v2.state='completed' THEN 'completed' ELSE 'pending' END,
              next_retry_at=NULL,last_error=NULL,updated_at=excluded.updated_at;
            """, on: writeDB) { statement in
                bindText(statement, 1, hash); sqlite3_bind_int64(statement, 2, Int64(keyEpoch))
                bindText(statement, 3, targetScope); bindText(statement, 4, direction)
                bindOptionalText(statement, 5, localFile)
                bindText(statement, 6, Self.timestamp(Date())); try requireDone(statement)
            }
        }
    }

    public func expandUnroutedSourceIcon(_ route: PendingSourceIconRoute, targetScopes: [String]) throws {
        guard route.targetScope == "unrouted", !targetScopes.isEmpty else { return }
        try writeQueue.sync {
            try transaction {
                for scope in Set(targetScopes) where !scope.isEmpty {
                    try withThrowingStatement("""
                    INSERT INTO macos_source_icon_routes_v2(
                      icon_hash,key_epoch,target_scope,direction,local_file,state,last_error,updated_at
                    ) VALUES(?,?,?,?,?,'pending',NULL,?)
                    ON CONFLICT(icon_hash,key_epoch,target_scope) DO UPDATE SET
                      local_file=COALESCE(excluded.local_file,local_file),
                      direction=excluded.direction,
                      state=CASE WHEN macos_source_icon_routes_v2.state='completed' THEN 'completed' ELSE 'pending' END,
                      next_retry_at=NULL,last_error=NULL,updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, route.iconHash); sqlite3_bind_int64(statement, 2, Int64(route.keyEpoch))
                        bindText(statement, 3, scope); bindText(statement, 4, route.direction)
                        bindOptionalText(statement, 5, route.localFile)
                        bindText(statement, 6, Self.timestamp(Date())); try requireDone(statement)
                    }
                }
                try withThrowingStatement("""
                UPDATE macos_source_icon_routes_v2 SET state='completed',last_error=NULL,next_retry_at=NULL,updated_at=?
                WHERE icon_hash=? AND key_epoch=? AND target_scope='unrouted';
                """, on: writeDB) { statement in
                    bindText(statement, 1, Self.timestamp(Date())); bindText(statement, 2, route.iconHash)
                    sqlite3_bind_int64(statement, 3, Int64(route.keyEpoch)); try requireDone(statement)
                }
            }
        }
    }

    /// 按缓存文件的真实摘要协调当前 epoch 路线：有效文件向目标上传，缺失/损坏文件只从可达来源下载。
    public func reconcileSourceIconRoutes(
        keyEpoch: Int, uploadTargetScopes: [String], downloadSourceScopes: [String]
    ) {
        guard keyEpoch >= 1 else { return }
        let icons: [(hash: String, relative: String, localValid: Bool)] = listApps().compactMap { app in
            guard let hash = app.iconHash, hash.count == 64, hash == hash.lowercased(),
                  hash.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
                return nil
            }
            let relative = "app-icons/\(hash).png"
            let url = dataDir.appendingPathComponent(relative)
            let valid = (try? Data(contentsOf: url)).map { SyncCrypto.sha256Hex($0) == hash } ?? false
            if !valid, FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            return (hash, relative, valid)
        }
        writeQueue.sync {
            for icon in icons {
                if icon.localValid {
                    for scope in Set(uploadTargetScopes) where !scope.isEmpty {
                        withStatement("""
                        INSERT INTO macos_source_icon_routes_v2(
                          icon_hash,key_epoch,target_scope,direction,local_file,state,last_error,updated_at
                        ) VALUES(?,?,?,'upload',?,'pending',NULL,?)
                        ON CONFLICT(icon_hash,key_epoch,target_scope) DO NOTHING;
                        """, on: writeDB) { statement in
                            bindText(statement, 1, icon.hash); sqlite3_bind_int64(statement, 2, Int64(keyEpoch))
                            bindText(statement, 3, scope); bindText(statement, 4, icon.relative)
                            bindText(statement, 5, Self.timestamp(Date())); sqlite3_step(statement)
                        }
                    }
                    continue
                }

                // 旧 epoch 路线保留审计事实；当前 epoch 必须重新下载，不能被旧失败路线饿死。
                withStatement("DELETE FROM macos_source_icon_routes_v2 WHERE icon_hash=? AND key_epoch=?;", on: writeDB) { statement in
                    bindText(statement, 1, icon.hash); sqlite3_bind_int64(statement, 2, Int64(keyEpoch)); sqlite3_step(statement)
                }
                let sources = Set(downloadSourceScopes).filter { !$0.isEmpty }
                let effectiveSources = sources.isEmpty ? ["unrouted"] : Array(sources)
                for scope in effectiveSources {
                    withStatement("""
                    INSERT INTO macos_source_icon_routes_v2(
                      icon_hash,key_epoch,target_scope,direction,local_file,state,last_error,updated_at
                    ) VALUES(?,?,?,'download',NULL,'pending',NULL,?);
                    """, on: writeDB) { statement in
                        bindText(statement, 1, icon.hash); sqlite3_bind_int64(statement, 2, Int64(keyEpoch))
                        bindText(statement, 3, scope); bindText(statement, 4, Self.timestamp(Date())); sqlite3_step(statement)
                    }
                }
            }
        }
    }

    public func pendingSourceIconRoutes(keyEpoch: Int, limit: Int = 32) -> [PendingSourceIconRoute] {
        readQueue.sync {
            var values: [PendingSourceIconRoute] = []
            withStatement("""
            SELECT icon_hash,key_epoch,target_scope,direction,local_file,state,attempts
            FROM macos_source_icon_routes_v2
            WHERE key_epoch=? AND state IN ('pending','failed')
              AND (next_retry_at IS NULL OR next_retry_at<=?)
            ORDER BY updated_at LIMIT ?;
            """, on: readDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(keyEpoch)); bindText(statement, 2, Self.timestamp(Date()))
                sqlite3_bind_int64(statement, 3, Int64(max(1, min(limit, 128))))
                while sqlite3_step(statement) == SQLITE_ROW {
                    values.append(.init(
                        iconHash: colText(statement, 0), keyEpoch: Int(sqlite3_column_int64(statement, 1)),
                        targetScope: colText(statement, 2), direction: colText(statement, 3),
                        localFile: colOptionalText(statement, 4), state: colText(statement, 5),
                        attempts: Int(sqlite3_column_int64(statement, 6))
                    ))
                }
            }
            return values
        }
    }

    public func updateSourceIconRoute(
        _ route: PendingSourceIconRoute, state: String,
        localFile: String? = nil, error: String? = nil, retryAfter: Int? = nil
    ) {
        guard ["pending", "completed", "failed"].contains(state) else { return }
        writeQueue.sync {
            withStatement("""
            UPDATE macos_source_icon_routes_v2 SET state=?,local_file=COALESCE(?,local_file),
              attempts=attempts+CASE WHEN ?='failed' THEN 1 ELSE 0 END,
              next_retry_at=?,last_error=?,updated_at=?
            WHERE icon_hash=? AND key_epoch=? AND target_scope=?;
            """, on: writeDB) { statement in
                bindText(statement, 1, state); bindOptionalText(statement, 2, localFile)
                bindText(statement, 3, state)
                bindOptionalText(statement, 4, retryAfter.map { Self.timestamp(Date().addingTimeInterval(TimeInterval($0))) })
                bindOptionalText(statement, 5, error); bindText(statement, 6, Self.timestamp(Date()))
                bindText(statement, 7, route.iconHash); sqlite3_bind_int64(statement, 8, Int64(route.keyEpoch))
                bindText(statement, 9, route.targetScope)
                sqlite3_step(statement)
            }
        }
    }

    public func completeSourceIconDownloads(hash: String, keyEpoch: Int, localFile: String) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_source_icon_routes_v2 SET state='completed',local_file=?,next_retry_at=NULL,
              last_error=NULL,updated_at=? WHERE icon_hash=? AND key_epoch=? AND direction='download';
            """, on: writeDB) { statement in
                bindText(statement, 1, localFile); bindText(statement, 2, Self.timestamp(Date()))
                bindText(statement, 3, hash); sqlite3_bind_int64(statement, 4, Int64(keyEpoch)); sqlite3_step(statement)
            }
        }
    }

    public func nextSourceIconRetryDate(keyEpoch: Int) -> Date? {
        readQueue.sync {
            var value: Date?
            withStatement("""
            SELECT MIN(next_retry_at) FROM macos_source_icon_routes_v2
            WHERE key_epoch=? AND state='failed' AND next_retry_at IS NOT NULL;
            """, on: readDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(keyEpoch))
                if sqlite3_step(statement) == SQLITE_ROW, let raw = colOptionalText(statement, 0) {
                    value = Self.parseTimestamp(raw)
                }
            }
            return value
        }
    }

    /// 对完全相同的 request_id + canonical body 返回已保存响应；冲突 body 永久拒绝。
    /// 新请求在同一事务执行 5 秒最小间隔与 120 秒/5 次源地址限流。
    public func admitPairingRequest(
        requestId: String, requestSHA256: String, sourceKey: String,
        peerDeviceId: String, peerDeviceName: String, peerPlatform: String, peerPin: String
    ) throws -> Data? {
        try writeQueue.sync {
            var saved: Data?
            try transaction {
                var existingHash: String?
                try withThrowingStatement("SELECT request_sha256,response_json FROM macos_pairing_request_state_v2 WHERE request_id=?;", on: writeDB) { statement in
                    bindText(statement, 1, requestId)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        existingHash = colText(statement, 0)
                        if let bytes = sqlite3_column_blob(statement, 1) {
                            saved = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                        }
                    }
                }
                if let existingHash {
                    guard existingHash == requestSHA256 else { throw PairingRequestConflictError() }
                    return
                }

                let now = Date(); let nowText = Self.timestamp(now)
                var windowStart = now; var attempts = 0; var lastAttempt: Date?; var blockedUntil: Date?
                try withThrowingStatement("""
                SELECT window_started_at,attempts,last_attempt_at,blocked_until
                FROM macos_pairing_rate_limits_v2 WHERE source_key=?;
                """, on: writeDB) { statement in
                    bindText(statement, 1, sourceKey)
                    if sqlite3_step(statement) == SQLITE_ROW {
                        windowStart = Self.date(colText(statement, 0)); attempts = Int(sqlite3_column_int64(statement, 1))
                        lastAttempt = colOptionalText(statement, 2).map(Self.date)
                        blockedUntil = colOptionalText(statement, 3).map(Self.date)
                    }
                }
                if now.timeIntervalSince(windowStart) > 120 { windowStart = now; attempts = 0; lastAttempt = nil }
                let retryAfter: Int
                if let blockedUntil, blockedUntil > now { retryAfter = max(1, Int(ceil(blockedUntil.timeIntervalSince(now)))) }
                else if attempts >= 5 { retryAfter = max(1, Int(ceil(120 - now.timeIntervalSince(windowStart)))) }
                else if let lastAttempt, now.timeIntervalSince(lastAttempt) < 5 { retryAfter = max(1, Int(ceil(5 - now.timeIntervalSince(lastAttempt)))) }
                else { retryAfter = 0 }
                guard retryAfter == 0 else { throw PairingRateLimitError(retryAfter: retryAfter) }
                attempts += 1
                try withThrowingStatement("""
                INSERT INTO macos_pairing_rate_limits_v2(source_key,window_started_at,attempts,last_attempt_at,blocked_until,updated_at)
                VALUES(?,?,?,?,NULL,?) ON CONFLICT(source_key) DO UPDATE SET
                  window_started_at=excluded.window_started_at,attempts=excluded.attempts,
                  last_attempt_at=excluded.last_attempt_at,blocked_until=NULL,updated_at=excluded.updated_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, sourceKey); bindText(statement, 2, Self.timestamp(windowStart))
                    sqlite3_bind_int64(statement, 3, Int64(attempts)); bindText(statement, 4, nowText)
                    bindText(statement, 5, nowText); try requireDone(statement)
                }
                try withThrowingStatement("""
                INSERT INTO macos_pairing_request_state_v2(
                  request_id,request_sha256,source_key,peer_device_id,peer_device_name,peer_platform,
                  peer_tls_spki_sha256,response_json,verification_failures,updated_at
                ) VALUES(?,?,?,?,?,?,?,NULL,0,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, requestId); bindText(statement, 2, requestSHA256); bindText(statement, 3, sourceKey)
                    bindText(statement, 4, peerDeviceId); bindText(statement, 5, peerDeviceName); bindText(statement, 6, peerPlatform)
                    bindText(statement, 7, peerPin); bindText(statement, 8, nowText); try requireDone(statement)
                }
            }
            return saved
        }
    }

    public func persistPairingRequestResponse(requestId: String, response: Data) throws {
        try writeQueue.sync {
            try withThrowingStatement("UPDATE macos_pairing_request_state_v2 SET response_json=?,updated_at=? WHERE request_id=?;", on: writeDB) { statement in
                _ = response.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                bindText(statement, 2, Self.timestamp(Date())); bindText(statement, 3, requestId); try requireDone(statement)
            }
        }
    }

    public func recordPairingVerificationFailure(requestId: String) {
        writeQueue.sync {
            try? transaction {
                var source: String?; var failures = 0
                try withThrowingStatement("SELECT source_key,verification_failures FROM macos_pairing_request_state_v2 WHERE request_id=?;", on: writeDB) { statement in
                    bindText(statement, 1, requestId)
                    if sqlite3_step(statement) == SQLITE_ROW { source = colText(statement, 0); failures = Int(sqlite3_column_int64(statement, 1)) + 1 }
                }
                guard let source else { return }
                let now = Date(); let blocked = failures >= 3 ? now.addingTimeInterval(120) : now.addingTimeInterval(TimeInterval(min(30, failures * 5)))
                try withThrowingStatement("UPDATE macos_pairing_request_state_v2 SET verification_failures=?,updated_at=? WHERE request_id=?;", on: writeDB) {
                    sqlite3_bind_int64($0, 1, Int64(failures)); bindText($0, 2, Self.timestamp(now)); bindText($0, 3, requestId); try requireDone($0)
                }
                try withThrowingStatement("UPDATE macos_pairing_rate_limits_v2 SET blocked_until=?,updated_at=? WHERE source_key=?;", on: writeDB) {
                    bindText($0, 1, Self.timestamp(blocked)); bindText($0, 2, Self.timestamp(now)); bindText($0, 3, source); try requireDone($0)
                }
            }
        }
    }

    public func pairingPeer(requestId: String, authenticatedEpoch: Int) -> StoredSyncPeer? {
        readQueue.sync {
            var peer: StoredSyncPeer?
            withStatement("""
            SELECT peer_device_id,peer_device_name,peer_platform,peer_tls_spki_sha256
            FROM macos_pairing_request_state_v2 WHERE request_id=?;
            """, on: readDB) { statement in
                bindText(statement, 1, requestId)
                if sqlite3_step(statement) == SQLITE_ROW {
                    peer = .init(
                        deviceId: colText(statement, 0), deviceName: colText(statement, 1), platform: colText(statement, 2),
                        tlsSPKISHA256: colText(statement, 3), authenticatedEpoch: authenticatedEpoch,
                        lanHost: nil, lanPort: nil, lastSeenAt: Date(), revokedAt: nil
                    )
                }
            }
            return peer
        }
    }

    public func persistApplicantConfirmation(
        requestId: String, targetDeviceId: String, targetPin: String, body: PairConfirmBody
    ) throws {
        try writeQueue.sync {
            try persistApplicantConfirmationUnlocked(
                requestId: requestId, targetDeviceId: targetDeviceId, targetPin: targetPin,
                body: body, targetHost: nil, targetPort: nil
            )
        }
    }

    private func persistApplicantConfirmationUnlocked(
        requestId: String, targetDeviceId: String, targetPin: String, body: PairConfirmBody,
        targetHost: String?, targetPort: Int?
    ) throws {
        let encoded = try JSONEncoder.protocolV2.encode(body)
        try withThrowingStatement("""
        INSERT INTO macos_pairing_applicant_confirms_v2(
          request_id,target_device_id,target_tls_spki_sha256,confirm_body,state,attempts,next_retry_at,
          target_host,target_port,updated_at
        ) VALUES(?,?,?,?,'pending',0,NULL,?,?,?) ON CONFLICT(request_id) DO UPDATE SET
          target_device_id=excluded.target_device_id,target_tls_spki_sha256=excluded.target_tls_spki_sha256,
          confirm_body=excluded.confirm_body,state='pending',attempts=0,next_retry_at=NULL,
          target_host=COALESCE(excluded.target_host,target_host),
          target_port=COALESCE(excluded.target_port,target_port),updated_at=excluded.updated_at;
        """, on: writeDB) { statement in
            bindText(statement, 1, requestId); bindText(statement, 2, targetDeviceId); bindText(statement, 3, targetPin)
            _ = encoded.withUnsafeBytes {
                sqlite3_bind_blob(
                    statement, 4, $0.baseAddress, Int32($0.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            }
            bindOptionalText(statement, 5, targetHost); bindOptionalInt(statement, 6, targetPort)
            bindText(statement, 7, Self.timestamp(Date())); try requireDone(statement)
        }
    }

    public func pendingApplicantConfirmations() -> [PendingPairingConfirmation] {
        readQueue.sync {
            var values: [PendingPairingConfirmation] = []
            withStatement("""
            SELECT request_id,target_device_id,target_tls_spki_sha256,confirm_body,attempts,target_host,target_port
            FROM macos_pairing_applicant_confirms_v2 WHERE state='pending'
              AND (next_retry_at IS NULL OR next_retry_at<=?) ORDER BY updated_at;
            """, on: readDB) { statement in
                bindText(statement, 1, Self.timestamp(Date()))
                while sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 3) {
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3)))
                    if let body = try? JSONDecoder.protocolV2.decode(PairConfirmBody.self, from: data) {
                        values.append(.init(
                            requestId: colText(statement, 0), targetDeviceId: colText(statement, 1),
                            targetTLSSPKISHA256: colText(statement, 2), body: body,
                            attempts: Int(sqlite3_column_int64(statement, 4)),
                            targetHost: colOptionalText(statement, 5), targetPort: colOptionalInt(statement, 6)
                        ))
                    }
                }
            }
            return values
        }
    }

    public func bindApplicantConfirmationEndpoint(requestId: String, host: String, port: Int) {
        guard !host.isEmpty, (1...65535).contains(port) else { return }
        writeQueue.sync {
            withStatement("""
            UPDATE macos_pairing_applicant_confirms_v2 SET target_host=?,target_port=?,updated_at=? WHERE request_id=?;
            """, on: writeDB) {
                bindText($0, 1, host); sqlite3_bind_int64($0, 2, Int64(port)); bindText($0, 3, Self.timestamp(Date()))
                bindText($0, 4, requestId); sqlite3_step($0)
            }
        }
    }

    public func nextApplicantConfirmationRetryDate() -> Date? {
        readQueue.sync {
            var value: Date?
            withStatement("""
            SELECT MIN(COALESCE(next_retry_at,updated_at)) FROM macos_pairing_applicant_confirms_v2 WHERE state='pending';
            """, on: readDB) {
                if sqlite3_step($0) == SQLITE_ROW, let text = colOptionalText($0, 0) { value = Self.date(text) }
            }
            return value
        }
    }

    public func finishApplicantConfirmation(requestId: String, committed: Bool) {
        writeQueue.sync {
            withStatement("UPDATE macos_pairing_applicant_confirms_v2 SET state=?,next_retry_at=NULL,updated_at=? WHERE request_id=?;", on: writeDB) {
                bindText($0, 1, committed ? "committed" : "aborted"); bindText($0, 2, Self.timestamp(Date()))
                bindText($0, 3, requestId); sqlite3_step($0)
            }
        }
    }

    public func deferApplicantConfirmation(requestId: String, seconds: Int) {
        writeQueue.sync {
            withStatement("""
            UPDATE macos_pairing_applicant_confirms_v2 SET attempts=attempts+1,next_retry_at=?,updated_at=? WHERE request_id=?;
            """, on: writeDB) {
                let now = Date(); bindText($0, 1, Self.timestamp(now.addingTimeInterval(TimeInterval(seconds))))
                bindText($0, 2, Self.timestamp(now)); bindText($0, 3, requestId); sqlite3_step($0)
            }
        }
    }

    public func persistPairingCommit(
        requestId: String, peerDeviceId: String, peerPin: String, transcriptHash: String,
        encryptedBootstrap: Data, confirmTrueHash: String, confirmFalseHash: String,
        expiresAt: Date
    ) throws {
        try writeQueue.sync {
            let now = Self.timestamp(Date())
            try withThrowingStatement("""
            INSERT INTO macos_pairing_commits(request_id,peer_device_id,peer_tls_spki_sha256,transcript_hash,
              encrypted_bootstrap,bootstrap_sha256,confirm_true_sha256,confirm_false_sha256,state,
              verification_failures,expires_at,commit_expires_at,updated_at)
            VALUES(?,?,?,?,?,?,?,?, 'pending',0,?,?,?) ON CONFLICT(request_id) DO UPDATE SET
              encrypted_bootstrap=excluded.encrypted_bootstrap,bootstrap_sha256=excluded.bootstrap_sha256,
              confirm_true_sha256=excluded.confirm_true_sha256,confirm_false_sha256=excluded.confirm_false_sha256,
              commit_expires_at=excluded.commit_expires_at,updated_at=excluded.updated_at;
            """, on: writeDB) { statement in
                bindText(statement, 1, requestId); bindText(statement, 2, peerDeviceId); bindText(statement, 3, peerPin)
                bindText(statement, 4, transcriptHash)
                _ = encryptedBootstrap.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, 5, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                bindText(statement, 6, SyncCrypto.sha256Hex(encryptedBootstrap)); bindText(statement, 7, confirmTrueHash)
                bindText(statement, 8, confirmFalseHash); bindText(statement, 9, Self.timestamp(Date().addingTimeInterval(60)))
                bindText(statement, 10, Self.timestamp(expiresAt)); bindText(statement, 11, now); try requireDone(statement)
            }
        }
    }

    public func loadPendingPairingApproval(requestId: String) -> (transcript: String, encrypted: Data, expiresAt: String)? {
        readQueue.sync {
            var value: (String, Data, String)?
            withStatement("""
            SELECT transcript_hash,encrypted_bootstrap,commit_expires_at FROM macos_pairing_commits
            WHERE request_id=? AND state='pending' AND commit_expires_at>?;
            """, on: readDB) { statement in
                bindText(statement, 1, requestId); bindText(statement, 2, Self.timestamp(Date()))
                if sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 1),
                   let transcript = colOptionalText(statement, 0), let expiry = colOptionalText(statement, 2) {
                    value = (transcript, Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1))), expiry)
                }
            }
            return value
        }
    }

    public func confirmPairingCommit(requestId: String, accepted: Bool, proof: Data, peer: StoredSyncPeer) throws -> Bool {
        try writeQueue.sync {
            var committed = false
            try transaction {
                var state = ""; var expected = ""; var expiry = Date.distantPast
                try withThrowingStatement("""
                SELECT state,CASE WHEN ? THEN confirm_true_sha256 ELSE confirm_false_sha256 END,commit_expires_at
                FROM macos_pairing_commits WHERE request_id=?;
                """, on: writeDB) { statement in
                    sqlite3_bind_int(statement, 1, accepted ? 1 : 0); bindText(statement, 2, requestId)
                    guard sqlite3_step(statement) == SQLITE_ROW else { throw DatabaseWriteError.sqlite("pair_request_not_found") }
                    state = colText(statement, 0); expected = colText(statement, 1); expiry = Self.date(colText(statement, 2))
                }
                let targetState = accepted ? "committed" : "aborted"
                if state == targetState { committed = true; return }
                guard state == "pending", expiry >= Date(), SyncCrypto.sha256Hex(proof) == expected else {
                    throw DatabaseWriteError.sqlite("invalid_or_expired_confirm")
                }
                if accepted {
                    try upsertSyncPeerUnlocked(.init(
                        deviceId: peer.deviceId, deviceName: peer.deviceName, platform: peer.platform,
                        tlsSPKISHA256: peer.tlsSPKISHA256, authenticatedEpoch: peer.authenticatedEpoch,
                        lanHost: peer.lanHost, lanPort: peer.lanPort, lastSeenAt: Date(), revokedAt: nil
                    ))
                }
                try withThrowingStatement("UPDATE macos_pairing_commits SET state=?,final_peer_id=?,updated_at=? WHERE request_id=?;", on: writeDB) { statement in
                    bindText(statement, 1, targetState); bindOptionalText(statement, 2, accepted ? peer.deviceId : nil)
                    bindText(statement, 3, Self.timestamp(Date())); bindText(statement, 4, requestId); try requireDone(statement)
                }
                committed = true
            }
            return committed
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

    /// 仅清理可再生成或可重新下载的缩略图与来源应用图标；不触碰数据库、原图及文件内容。
    public func clearRegenerableCaches() -> StorageBreakdown {
        writeQueue.sync {
            for name in ["thumbnails", "app-icons"] {
                let directory = dataDir.appendingPathComponent(name, isDirectory: true)
                if let children = try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil
                ) {
                    for child in children { try? FileManager.default.removeItem(at: child) }
                }
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            withStatement("UPDATE clipboard_items SET thumbnail_file=NULL WHERE thumbnail_file IS NOT NULL;", on: writeDB) {
                sqlite3_step($0)
            }
            withStatement("""
            UPDATE macos_source_icon_routes_v2
            SET direction='download',local_file=NULL,state='pending',attempts=0,
              next_retry_at=NULL,last_error=NULL,updated_at=?
            WHERE key_epoch=(SELECT key_epoch FROM sync_state WHERE singleton_id=1);
            """, on: writeDB) { statement in
                bindText(statement, 1, Self.timestamp(Date())); sqlite3_step(statement)
            }
            return storageBreakdownUnlocked()
        }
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
        let now = Self.timestamp(Date())
        withStatement("""
        UPDATE macos_file_leases_v2 SET state='released',updated_at=?
        WHERE state IN ('creating','transferred','published') AND expires_at<=?;
        """, on: writeDB) {
            bindText($0, 1, now); bindText($0, 2, now); sqlite3_step($0)
        }
        let images = stringSet("SELECT content FROM clipboard_items WHERE kind='image' AND deleted_at IS NULL;")
        let thumbnails = stringSet("SELECT thumbnail_file FROM clipboard_items WHERE thumbnail_file IS NOT NULL AND deleted_at IS NULL;")
        let iconHashes = stringSet("SELECT icon_hash FROM clipboard_apps WHERE icon_hash IS NOT NULL;")
            .map { "app-icons/\($0).png" }
        var files = stringSet("SELECT snapshot_file FROM sync_blob_transfers WHERE snapshot_file IS NOT NULL;")
        files.formUnion(stringSet("SELECT path FROM macos_file_leases_v2 WHERE state IN ('creating','transferred') AND expires_at>'\(now)';"))
        files.formUnion(stringSet("SELECT snapshot_file FROM macos_blob_route_jobs_v3 WHERE state IN ('pending','running','completed','failed');"))
        let publishedContents = stringSet("SELECT content FROM clipboard_items WHERE kind='files' AND deleted_at IS NULL;")
        for content in publishedContents {
            if let data = content.data(using: .utf8), let paths = try? JSONDecoder().decode([String].self, from: data) {
                files.formUnion(paths)
            } else if !content.isEmpty { files.insert(content) }
        }
        // Lane 3 的密文断点缓存由其 manifest/数据库事实自行管理，不按普通快照孤儿清理。
        files.insert("files/lan-blobs")
        files.insert("files/received")
        removeOrphans(in: "images", referenced: images)
        removeOrphans(in: "thumbnails", referenced: thumbnails)
        removeOrphans(in: "app-icons", referenced: Set(iconHashes))
        removeOrphans(in: "files", referenced: files)
    }

    private func removeOrphans(in subdirectory: String, referenced: Set<String>) {
        let directory = dataDir.appendingPathComponent(subdirectory)
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return }
        for case let url as URL in enumerator {
            // 受管目录（尤其 files/received 与已发布解包目录）绝不能作为一个“孤儿文件”递归删除。
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            let relative = url.path.hasPrefix(dataDir.path + "/")
                ? String(url.path.dropFirst(dataDir.path.count + 1))
                : "\(subdirectory)/\(url.lastPathComponent)"
            let protected = referenced.contains { reference in
                let absoluteReference = reference.hasPrefix("/")
                    ? reference
                    : dataDir.appendingPathComponent(reference).path
                return reference == relative || absoluteReference == url.path
                    || absoluteReference.hasPrefix(url.path + "/") || url.path.hasPrefix(absoluteReference + "/")
            }
            if !protected { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: - SQL helpers

    private func enqueueItemEventUnlocked(
        _ item: ClipboardItem,
        operation: SyncOperation,
        lane: SyncLane,
        metadataChanges: SyncMetadataChanges? = nil
    ) throws {
        guard syncOutboxEnabled, !item.isSensitive || syncSensitiveEnabled else { return }
        let plaintext: Data
        var blobLocalReady = item.blobId == nil
        let payloadFields = [item.content, item.searchText ?? "", item.richContent ?? "", item.note ?? ""]
        guard payloadFields.allSatisfy({ $0.lengthOfBytes(using: .utf8) <= ProtocolV2.inlineBlobLimit }),
              payloadFields.reduce(0, { $0 + $1.lengthOfBytes(using: .utf8) }) <= ProtocolV2.eventPlaintextLimit else {
            try markItemSyncErrorUnlocked(
                syncKey: item.syncKey, blobLocalReady: blobLocalReady, error: "event_field_too_large"
            )
            return
        }
        switch operation {
        case .upsertItem:
            var inlineContent: String?
            var blobReference: ClipboardItemWire.BlobReference?
            var blobMaterial: BlobVersionMaterial?
            if item.kind == .image, item.blobId == nil {
                let url = dataDir.appendingPathComponent(item.content)
                guard let data = try? Data(contentsOf: url), data.count <= ProtocolV2.inlineBlobLimit else {
                    try markItemSyncErrorUnlocked(syncKey: item.syncKey, blobLocalReady: true, error: "blob_pending")
                    return
                }
                inlineContent = SyncCrypto.base64UrlEncode(data)
            } else if item.kind == .files || item.blobId != nil {
                guard let material = try loadBlobVersionMaterialUnlocked(
                    syncKey: item.syncKey, sourceRevision: item.sourceRevision, blobId: item.blobId
                ) else {
                    try markItemSyncErrorUnlocked(syncKey: item.syncKey, blobLocalReady: item.blobId != nil, error: "blob_pending")
                    return
                }
                blobMaterial = material
                blobReference = material.wireReference
                blobLocalReady = true
                if item.kind == .files {
                    let displayNames = item.fileEntries.map(\.name)
                    if let data = try? JSONEncoder().encode(displayNames) { inlineContent = String(data: data, encoding: .utf8) }
                }
            }
            plaintext = try JSONEncoder.protocolV2.encode(
                SyncItemPayload(
                    payloadVersion: 2,
                    item: ClipboardItemWire(item, blob: blobReference, contentOverride: inlineContent)
                )
            )
            guard plaintext.count <= ProtocolV2.eventPlaintextLimit else {
                try markItemSyncErrorUnlocked(
                    syncKey: item.syncKey, blobLocalReady: item.blobId == nil,
                    error: "event_plaintext_too_large"
                )
                return
            }
            let shouldCompress = item.kind == .text && plaintext.count > 1_024
            try enqueuePayloadUnlocked(
                plaintext, syncKey: item.syncKey, sourceRevision: item.sourceRevision,
                operation: operation, lane: lane, compress: shouldCompress,
                blobMaterial: blobMaterial
            )
        case .updateMeta:
            guard let metadataChanges, !metadataChanges.isEmpty else {
                throw ProtocolV2Error.invalidRecord("update_meta_changes")
            }
            plaintext = try JSONEncoder.protocolV2.encode(SyncMetadataPayload(
                payloadVersion: 2, updatedByDeviceId: item.updatedByDeviceId,
                metaUpdatedAt: Self.timestamp(item.metaUpdatedAt),
                changes: metadataChanges
            ))
        case .deleteItem:
            let deleted = item.deletedAt.map(Self.timestamp) ?? Self.timestamp(item.metaUpdatedAt)
            plaintext = try JSONEncoder.protocolV2.encode(SyncDeletePayload(
                payloadVersion: 2, updatedByDeviceId: item.updatedByDeviceId,
                metaUpdatedAt: Self.timestamp(item.metaUpdatedAt), deletedAt: deleted
            ))
        case .upsertGroup, .deleteGroup:
            throw ProtocolV2Error.invalidRecord("item_operation")
        }
        guard operation != .upsertItem else {
            try updateBlobFactsAfterEnqueueUnlocked(
                item: item, blobLocalReady: blobLocalReady, resetBlobVersion: true
            )
            return
        }
        guard plaintext.count <= ProtocolV2.eventPlaintextLimit else {
            try markItemSyncErrorUnlocked(syncKey: item.syncKey, blobLocalReady: item.blobId == nil, error: "event_plaintext_too_large")
            return
        }
        let shouldCompress = item.kind == .text && plaintext.count > 1_024
        try enqueuePayloadUnlocked(
            plaintext, syncKey: item.syncKey, sourceRevision: item.sourceRevision,
            operation: operation, lane: lane, compress: shouldCompress
        )
        try updateBlobFactsAfterEnqueueUnlocked(
            item: item, blobLocalReady: blobLocalReady, resetBlobVersion: false
        )
    }

    private func updateBlobFactsAfterEnqueueUnlocked(
        item: ClipboardItem, blobLocalReady: Bool, resetBlobVersion: Bool
    ) throws {
        try requireActiveSpace { spaceId, epoch in
            try ensureItemFactsUnlocked(
                spaceId: spaceId, epoch: epoch, syncKey: item.syncKey,
                blobLocalReady: blobLocalReady, now: Self.timestamp(Date())
            )
            if resetBlobVersion {
                try resetBlobVersionFactsUnlocked(
                    spaceId: spaceId, epoch: epoch, syncKey: item.syncKey,
                    sourceRevision: item.sourceRevision, blobId: item.blobId,
                    localReady: item.blobId == nil || blobLocalReady, now: Self.timestamp(Date())
                )
                if let blobId = item.blobId {
                    var hubReady = false
                    try withThrowingStatement("""
                    SELECT 1 FROM macos_blob_route_facts_v3
                    WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=?
                      AND blob_id=? AND target_scope='hub' AND ready=1 LIMIT 1;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, item.syncKey); bindText(statement, 4, item.sourceRevision)
                        bindText(statement, 5, blobId); hubReady = sqlite3_step(statement) == SQLITE_ROW
                    }
                    if hubReady {
                        try setBlobVersionReadyUnlocked(
                            spaceId: spaceId, epoch: epoch, syncKey: item.syncKey,
                            sourceRevision: item.sourceRevision, blobId: blobId,
                            hubReady: true, now: Self.timestamp(Date())
                        )
                    }
                }
            }
        }
    }

    private func loadBlobVersionMaterialUnlocked(
        syncKey: String, sourceRevision: String, blobId: String?
    ) throws -> BlobVersionMaterial? {
        var material: BlobVersionMaterial?
        let sql = """
        SELECT v.blob_id,t.plaintext_sha256,t.plaintext_bytes,t.chunk_size,t.chunk_count,
          v.transfer_id,v.snapshot_file,v.is_generated_zip
        FROM macos_blob_version_bindings_v5 v
        JOIN sync_blob_transfers t ON t.transfer_id=v.transfer_id AND t.space_id=v.space_id
          AND t.key_epoch=v.key_epoch AND t.sync_key=v.sync_key AND t.blob_id=v.blob_id
        JOIN sync_state s ON s.singleton_id=1 AND s.space_id=t.space_id AND s.key_epoch=t.key_epoch
        WHERE v.sync_key=? AND v.source_revision=? AND t.state='completed'
          AND (? IS NULL OR v.blob_id=?) ORDER BY t.updated_at DESC LIMIT 1;
        """
        try withThrowingStatement(sql, on: writeDB) { statement in
            bindText(statement, 1, syncKey); bindText(statement, 2, sourceRevision)
            bindOptionalText(statement, 3, blobId); bindOptionalText(statement, 4, blobId)
            if sqlite3_step(statement) == SQLITE_ROW {
                material = .init(
                    blobId: colText(statement, 0), plaintextSHA256: colText(statement, 1),
                    plaintextBytes: sqlite3_column_int64(statement, 2),
                    chunkSize: Int(sqlite3_column_int64(statement, 3)),
                    chunkCount: Int(sqlite3_column_int64(statement, 4)),
                    transferId: colText(statement, 5), snapshotFile: colText(statement, 6),
                    isGeneratedZIP: sqlite3_column_int(statement, 7) != 0
                )
            }
        }
        return material
    }

    private func rebindBlobVersionUnlocked(
        syncKey: String, from oldRevision: String, to newRevision: String, blobId: String
    ) throws {
        guard oldRevision != newRevision else { return }
        var materials: [BlobVersionMaterial] = []
        try withThrowingStatement("""
        SELECT v.blob_id,t.plaintext_sha256,t.plaintext_bytes,t.chunk_size,t.chunk_count,
          v.transfer_id,v.snapshot_file,v.is_generated_zip
        FROM macos_blob_version_bindings_v5 v
        JOIN sync_blob_transfers t ON t.transfer_id=v.transfer_id AND t.space_id=v.space_id
          AND t.key_epoch=v.key_epoch AND t.sync_key=v.sync_key AND t.blob_id=v.blob_id
        JOIN sync_state s ON s.singleton_id=1 AND s.space_id=v.space_id AND s.key_epoch=v.key_epoch
        WHERE v.sync_key=? AND v.source_revision=? AND v.blob_id=? AND t.state='completed'
        ORDER BY t.updated_at DESC;
        """, on: writeDB) { statement in
            bindText(statement, 1, syncKey); bindText(statement, 2, oldRevision); bindText(statement, 3, blobId)
            while sqlite3_step(statement) == SQLITE_ROW {
                materials.append(.init(
                    blobId: colText(statement, 0), plaintextSHA256: colText(statement, 1),
                    plaintextBytes: sqlite3_column_int64(statement, 2),
                    chunkSize: Int(sqlite3_column_int64(statement, 3)),
                    chunkCount: Int(sqlite3_column_int64(statement, 4)),
                    transferId: colText(statement, 5), snapshotFile: colText(statement, 6),
                    isGeneratedZIP: sqlite3_column_int(statement, 7) != 0
                ))
            }
        }
        guard let primary = materials.first else {
            throw DatabaseWriteError.sqlite("blob_version_binding_missing")
        }
        let now = Self.timestamp(Date())
        try requireActiveSpace { spaceId, epoch in
            for material in materials {
                try withThrowingStatement("""
                INSERT OR IGNORE INTO macos_blob_version_bindings_v5(
                  space_id,key_epoch,sync_key,source_revision,blob_id,transfer_id,snapshot_file,
                  is_generated_zip,created_at,updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?);
                """, on: writeDB) { statement in
                    bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                    bindText(statement, 3, syncKey); bindText(statement, 4, newRevision)
                    bindText(statement, 5, blobId); bindText(statement, 6, material.transferId)
                    bindText(statement, 7, material.snapshotFile)
                    sqlite3_bind_int(statement, 8, material.isGeneratedZIP ? 1 : 0)
                    bindText(statement, 9, now); bindText(statement, 10, now); try requireDone(statement)
                }
            }
            try withThrowingStatement("""
            INSERT OR REPLACE INTO macos_blob_route_facts_v3(
              space_id,key_epoch,sync_key,source_revision,blob_id,target_scope,ready,updated_at
            )
            SELECT space_id,key_epoch,sync_key,?,blob_id,target_scope,ready,?
            FROM macos_blob_route_facts_v3
            WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=? AND blob_id=? AND ready=1;
            """, on: writeDB) { statement in
                bindText(statement, 1, newRevision); bindText(statement, 2, now); bindText(statement, 3, spaceId)
                sqlite3_bind_int64(statement, 4, Int64(epoch)); bindText(statement, 5, syncKey)
                bindText(statement, 6, oldRevision); bindText(statement, 7, blobId); try requireDone(statement)
            }
            var routes = ["hub"]
            try withThrowingStatement(
                "SELECT device_id FROM sync_peers WHERE revoked_at IS NULL AND authenticated_epoch=?;", on: writeDB
            ) { statement in
                sqlite3_bind_int64(statement, 1, Int64(epoch))
                while sqlite3_step(statement) == SQLITE_ROW {
                    routes.append("peer:\(colText(statement, 0))")
                }
            }
            for route in Set(routes) {
                var ready = false
                try withThrowingStatement("""
                SELECT 1 FROM macos_blob_route_facts_v3
                WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=?
                  AND blob_id=? AND target_scope=? AND ready=1 LIMIT 1;
                """, on: writeDB) { statement in
                    bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                    bindText(statement, 3, syncKey); bindText(statement, 4, newRevision)
                    bindText(statement, 5, blobId); bindText(statement, 6, route)
                    ready = sqlite3_step(statement) == SQLITE_ROW
                }
                try withThrowingStatement("""
                INSERT INTO macos_blob_route_jobs_v3(
                  space_id,key_epoch,sync_key,source_revision,blob_id,target_scope,transfer_id,
                  snapshot_file,is_generated_zip,state,attempts,next_retry_at,last_error,created_at,updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,0,NULL,NULL,?,?)
                ON CONFLICT(space_id,key_epoch,sync_key,source_revision,blob_id,target_scope) DO NOTHING;
                """, on: writeDB) { statement in
                    bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                    bindText(statement, 3, syncKey); bindText(statement, 4, newRevision)
                    bindText(statement, 5, blobId); bindText(statement, 6, route)
                    bindText(statement, 7, SyncCrypto.uuidV7()); bindText(statement, 8, primary.snapshotFile)
                    sqlite3_bind_int(statement, 9, primary.isGeneratedZIP ? 1 : 0)
                    bindText(statement, 10, ready ? "completed" : "pending")
                    bindText(statement, 11, now); bindText(statement, 12, now); try requireDone(statement)
                }
            }
        }
    }

    private func markItemSyncErrorUnlocked(syncKey: String, blobLocalReady: Bool, error: String) throws {
        try requireActiveSpace { spaceId, epoch in
            let now = Self.timestamp(Date())
            try ensureItemFactsUnlocked(
                spaceId: spaceId, epoch: epoch, syncKey: syncKey,
                blobLocalReady: blobLocalReady, now: now
            )
            try withThrowingStatement("""
            UPDATE sync_item_facts SET last_error=?,updated_at=?
            WHERE space_id=? AND key_epoch=? AND sync_key=?;
            """, on: writeDB) { statement in
                bindText(statement, 1, error); bindText(statement, 2, now); bindText(statement, 3, spaceId)
                sqlite3_bind_int64(statement, 4, Int64(epoch)); bindText(statement, 5, syncKey); try requireDone(statement)
            }
        }
    }

    private func enqueuePayloadUnlocked(
        _ plaintext: Data,
        syncKey: String,
        sourceRevision: String,
        operation: SyncOperation,
        lane: SyncLane,
        compress: Bool,
        blobMaterial: BlobVersionMaterial? = nil
    ) throws {
        guard let deviceId = syncDeviceId, syncOutboxEnabled else { return }
        guard plaintext.count <= ProtocolV2.eventPlaintextLimit else { throw ProtocolV2Error.eventTooLarge }
        try requireActiveSpace { spaceId, epoch in
            guard let groupKey = SyncCrypto.loadGroupKey(spaceId: spaceId, keyEpoch: epoch) else {
                throw DatabaseWriteError.sqlite("活动空间密钥不存在")
            }
            let keys = try SyncCrypto.deriveKeys(groupKey: groupKey, spaceId: spaceId, keyEpoch: epoch)
            var senderSeq: Int64 = 0
            try withThrowingStatement("SELECT sender_seq_high_water FROM sync_state WHERE singleton_id=1;", on: writeDB) { statement in
                guard sqlite3_step(statement) == SQLITE_ROW else { throw DatabaseWriteError.sqlite("sync_state 单例行缺失") }
                senderSeq = sqlite3_column_int64(statement, 0) + 1
            }
            let eventId = SyncCrypto.uuidV7()
            let createdAt = Self.timestamp(Date())
            let flags: UInt8 = compress ? 1 : 0
            let aad = ProtocolV2.eventAAD(
                spaceId: spaceId, keyEpoch: epoch, eventId: eventId, syncKey: syncKey,
                opType: operation, senderDeviceId: deviceId, senderSeq: senderSeq,
                sourceRevision: sourceRevision, createdAt: createdAt, flags: flags
            )
            let envelope = try SyncCrypto.sealEnvelope(
                plaintext: plaintext, encKey: keys.encKey, aad: aad, flags: flags
            )
            let digest = SyncCrypto.sha256Hex(envelope)
            let record = EventRecord(
                protocolVersion: 2, cryptoProfile: 1, eventId: eventId, spaceId: spaceId,
                keyEpoch: epoch, senderDeviceId: deviceId, senderSeq: senderSeq, syncKey: syncKey,
                opType: operation, sourceRevision: sourceRevision, createdAt: createdAt,
                envelope: SyncCrypto.base64UrlEncode(envelope), envelopeSHA256: digest
            )
            guard try JSONEncoder.protocolV2.encode(record).count <= ProtocolV2.eventRecordLimit else {
                throw ProtocolV2Error.eventTooLarge
            }
            try withThrowingStatement("UPDATE sync_state SET sender_seq_high_water=?,updated_at=? WHERE singleton_id=1;", on: writeDB) { statement in
                sqlite3_bind_int64(statement, 1, senderSeq); bindText(statement, 2, createdAt); try requireDone(statement)
            }
            try withThrowingStatement("""
            INSERT INTO sync_outbox(event_id,space_id,key_epoch,sender_seq,sync_key,lane,op_type,envelope,envelope_sha256,source_revision,created_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?);
            """, on: writeDB) { statement in
                bindText(statement, 1, eventId); bindText(statement, 2, spaceId); sqlite3_bind_int64(statement, 3, Int64(epoch))
                sqlite3_bind_int64(statement, 4, senderSeq); bindText(statement, 5, syncKey); bindText(statement, 6, lane.rawValue)
                bindText(statement, 7, operation.rawValue)
                _ = envelope.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(statement, 8, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                bindText(statement, 9, digest); bindText(statement, 10, sourceRevision); bindText(statement, 11, createdAt)
                try requireDone(statement)
            }
            let outboxId = sqlite3_last_insert_rowid(writeDB)
            if operation == .upsertItem {
                try withThrowingStatement("""
                INSERT INTO macos_outbox_event_blob_kinds_v5(outbox_id,has_blob) VALUES(?,?);
                """, on: writeDB) { statement in
                    sqlite3_bind_int64(statement, 1, outboxId)
                    sqlite3_bind_int(statement, 2, blobMaterial == nil ? 0 : 1)
                    try requireDone(statement)
                }
            }
            if let blobMaterial {
                guard operation == .upsertItem else {
                    throw DatabaseWriteError.invalidRemoteIdentity
                }
                try withThrowingStatement("""
                INSERT INTO macos_outbox_blob_events_v5(
                  outbox_id,event_id,space_id,key_epoch,sync_key,source_revision,blob_id,
                  transfer_id,snapshot_file,is_generated_zip,created_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?);
                """, on: writeDB) { statement in
                    sqlite3_bind_int64(statement, 1, outboxId); bindText(statement, 2, eventId)
                    bindText(statement, 3, spaceId); sqlite3_bind_int64(statement, 4, Int64(epoch))
                    bindText(statement, 5, syncKey); bindText(statement, 6, sourceRevision)
                    bindText(statement, 7, blobMaterial.blobId); bindText(statement, 8, blobMaterial.transferId)
                    bindText(statement, 9, blobMaterial.snapshotFile)
                    sqlite3_bind_int(statement, 10, blobMaterial.isGeneratedZIP ? 1 : 0)
                    bindText(statement, 11, createdAt); try requireDone(statement)
                }
            }
            var routes = ["hub"]
            try withThrowingStatement("SELECT device_id FROM sync_peers WHERE revoked_at IS NULL AND authenticated_epoch=?;", on: writeDB) { statement in
                sqlite3_bind_int64(statement, 1, Int64(epoch))
                while sqlite3_step(statement) == SQLITE_ROW { routes.append("peer:\(colText(statement, 0))") }
            }
            for route in routes {
                try withThrowingStatement("""
                INSERT INTO sync_outbox_deliveries(outbox_id,target_scope,state,attempts,created_at,updated_at)
                VALUES(?,?,'pending',0,?,?);
                """, on: writeDB) { statement in
                    sqlite3_bind_int64(statement, 1, outboxId); bindText(statement, 2, route)
                    bindText(statement, 3, createdAt); bindText(statement, 4, createdAt); try requireDone(statement)
                }
                if let blobMaterial {
                    var ready = false
                    try withThrowingStatement("""
                    SELECT 1 FROM macos_blob_route_facts_v3
                    WHERE space_id=? AND key_epoch=? AND sync_key=? AND source_revision=?
                      AND blob_id=? AND target_scope=? AND ready=1 LIMIT 1;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision)
                        bindText(statement, 5, blobMaterial.blobId); bindText(statement, 6, route)
                        ready = sqlite3_step(statement) == SQLITE_ROW
                    }
                    try withThrowingStatement("""
                    INSERT OR IGNORE INTO macos_blob_route_jobs_v3(
                      space_id,key_epoch,sync_key,source_revision,blob_id,target_scope,transfer_id,
                      snapshot_file,is_generated_zip,state,attempts,next_retry_at,last_error,created_at,updated_at
                    ) VALUES(?,?,?,?,?,?,?,?,?,?,0,NULL,NULL,?,?);
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, syncKey); bindText(statement, 4, sourceRevision)
                        bindText(statement, 5, blobMaterial.blobId); bindText(statement, 6, route)
                        bindText(statement, 7, SyncCrypto.uuidV7()); bindText(statement, 8, blobMaterial.snapshotFile)
                        sqlite3_bind_int(statement, 9, blobMaterial.isGeneratedZIP ? 1 : 0)
                        bindText(statement, 10, ready ? "completed" : "pending")
                        bindText(statement, 11, createdAt); bindText(statement, 12, createdAt); try requireDone(statement)
                    }
                }
            }
        }
    }

    private func metadataItemUpdate(
        itemId: String,
        operation: SyncOperation,
        changes: ((ClipboardItem) -> SyncMetadataChanges)? = nil,
        sql: String,
        bindings: (OpaquePointer?, String) -> Void
    ) {
        writeQueue.sync {
            try? transaction {
                let now = Self.timestamp(Date())
                try withThrowingStatement(sql, on: writeDB) { statement in
                    bindings(statement, now); try requireDone(statement)
                }
                if let item = try loadItemUnlocked(itemId: itemId) {
                    try enqueueItemEventUnlocked(
                        item, operation: operation, lane: .meta,
                        metadataChanges: changes?(item)
                    )
                }
            }
        }
    }

    private func loadItemUnlocked(itemId: String) throws -> ClipboardItem? {
        var item: ClipboardItem?
        try withThrowingStatement("""
        SELECT i.id,i.sync_key,i.kind,i.sub_kind,i.group_id,i.source_app_id,a.name,a.icon_hash,
          COALESCE(a.accent_start,'#2563EB'),COALESCE(a.accent_end,'#3B82F6'),i.source_revision,
          i.content_device_id,i.content_device_name,i.updated_by_device_id,i.content,i.rich_content,
          i.content_hash,i.perceptual_hash,COALESCE(i.summary,''),COALESCE(i.text_char_count,0),i.search_text,
          i.file_types,COALESCE(i.size_bytes,0),i.width,i.height,i.thumbnail_file,i.use_count,
          i.is_favorite,i.is_pinned,i.is_sensitive,i.note,i.blob_id,i.remote_file_state,i.platform,
          i.created_at,i.updated_at,i.meta_updated_at,i.deleted_at
        FROM clipboard_items i LEFT JOIN clipboard_apps a ON a.id=i.source_app_id WHERE i.id=? LIMIT 1;
        """, on: writeDB) { statement in
            bindText(statement, 1, itemId)
            if sqlite3_step(statement) == SQLITE_ROW {
                item = ClipboardItem(
                    id: colText(statement, 0), syncKey: colText(statement, 1),
                    kind: ClipboardKind(rawValue: colText(statement, 2)) ?? .text,
                    subKind: colOptionalText(statement, 3).flatMap(ClipboardSubKind.init(rawValue:)),
                    groupId: colOptionalText(statement, 4), sourceAppId: colOptionalText(statement, 5),
                    sourceAppName: colOptionalText(statement, 6), sourceAppIconHash: colOptionalText(statement, 7),
                    sourceAppAccentStart: colText(statement, 8), sourceAppAccentEnd: colText(statement, 9),
                    sourceRevision: colText(statement, 10), contentDeviceId: colText(statement, 11),
                    contentDeviceName: colText(statement, 12), updatedByDeviceId: colText(statement, 13),
                    content: colText(statement, 14), richContent: colOptionalText(statement, 15),
                    contentHash: colText(statement, 16), perceptualHash: colOptionalText(statement, 17),
                    summary: colText(statement, 18), textCharCount: Int(sqlite3_column_int64(statement, 19)),
                    searchText: colOptionalText(statement, 20), fileTypes: colOptionalText(statement, 21),
                    sizeBytes: sqlite3_column_int64(statement, 22), width: colOptionalInt(statement, 23),
                    height: colOptionalInt(statement, 24), thumbnailFile: colOptionalText(statement, 25),
                    useCount: Int(sqlite3_column_int64(statement, 26)), isFavorite: sqlite3_column_int(statement, 27) != 0,
                    isPinned: sqlite3_column_int(statement, 28) != 0, isSensitive: sqlite3_column_int(statement, 29) != 0,
                    note: colOptionalText(statement, 30), blobId: colOptionalText(statement, 31),
                    remoteFileState: colOptionalText(statement, 32), platform: colText(statement, 33),
                    createdAt: Self.date(colText(statement, 34)), updatedAt: Self.date(colText(statement, 35)),
                    metaUpdatedAt: Self.date(colText(statement, 36)), deletedAt: colOptionalText(statement, 37).map(Self.date),
                    syncFacts: .empty
                )
            }
        }
        return item
    }

    private func applyRemoteItemUnlocked(_ item: ClipboardItem) throws -> Bool {
        try upsertRemoteSourceAppIfNeeded(item)
        var existing: (sourceRevision: String, metaUpdatedAt: String, deviceId: String, deleted: Bool)?
        try withThrowingStatement(
            "SELECT source_revision,meta_updated_at,updated_by_device_id,deleted_at IS NOT NULL FROM clipboard_items WHERE sync_key=? LIMIT 1;",
            on: writeDB
        ) { statement in
            bindText(statement, 1, item.syncKey)
            if sqlite3_step(statement) == SQLITE_ROW {
                existing = (colText(statement, 0), colText(statement, 1), colText(statement, 2), sqlite3_column_int(statement, 3) != 0)
            }
        }
        guard let existing else { try insertItem(item); return true }
        var changed = false
        if item.sourceRevision > existing.sourceRevision {
            try withThrowingStatement("""
            UPDATE clipboard_items SET kind=?,sub_kind=?,source_app_id=?,source_revision=?,
              content=?,rich_content=?,content_hash=?,perceptual_hash=?,summary=?,text_char_count=?,
              search_text=?,file_types=?,size_bytes=?,width=?,height=?,thumbnail_file=?,blob_id=?,remote_file_state=?,
              platform=?,created_at=?,updated_at=? WHERE sync_key=?;
            """, on: writeDB) { statement in
                bindText(statement, 1, item.kind.rawValue); bindOptionalText(statement, 2, item.subKind?.rawValue)
                bindOptionalText(statement, 3, item.sourceAppId); bindText(statement, 4, item.sourceRevision)
                bindText(statement, 5, item.content); bindOptionalText(statement, 6, item.richContent)
                bindText(statement, 7, item.contentHash); bindOptionalText(statement, 8, item.perceptualHash)
                bindText(statement, 9, item.summary); sqlite3_bind_int64(statement, 10, Int64(item.textCharCount))
                bindOptionalText(statement, 11, item.searchText); bindOptionalText(statement, 12, item.fileTypes)
                sqlite3_bind_int64(statement, 13, item.sizeBytes); bindOptionalInt(statement, 14, item.width)
                bindOptionalInt(statement, 15, item.height); bindOptionalText(statement, 16, item.thumbnailFile)
                bindOptionalText(statement, 17, item.blobId); bindOptionalText(statement, 18, item.remoteFileState)
                bindText(statement, 19, item.platform); bindText(statement, 20, Self.timestamp(item.createdAt))
                bindText(statement, 21, Self.timestamp(item.updatedAt)); bindText(statement, 22, item.syncKey); try requireDone(statement)
            }
            changed = true
        }
        let incomingMeta = Self.timestamp(item.metaUpdatedAt)
        let metadataWins = incomingMeta > existing.metaUpdatedAt
            || (incomingMeta == existing.metaUpdatedAt && item.updatedByDeviceId > existing.deviceId)
            || (incomingMeta == existing.metaUpdatedAt && item.updatedByDeviceId == existing.deviceId && item.deletedAt != nil && !existing.deleted)
        if metadataWins {
            try withThrowingStatement("""
            UPDATE clipboard_items SET group_id=?,updated_by_device_id=?,use_count=?,is_favorite=?,is_pinned=?,
              is_sensitive=?,note=?,meta_updated_at=?,deleted_at=? WHERE sync_key=?;
            """, on: writeDB) { statement in
                bindOptionalText(statement, 1, item.groupId); bindText(statement, 2, item.updatedByDeviceId)
                sqlite3_bind_int64(statement, 3, Int64(item.useCount)); sqlite3_bind_int(statement, 4, item.isFavorite ? 1 : 0)
                sqlite3_bind_int(statement, 5, item.isPinned ? 1 : 0); sqlite3_bind_int(statement, 6, item.isSensitive ? 1 : 0)
                bindOptionalText(statement, 7, item.note); bindText(statement, 8, incomingMeta)
                bindOptionalText(statement, 9, item.deletedAt.map(Self.timestamp)); bindText(statement, 10, item.syncKey); try requireDone(statement)
            }
            changed = true
        }
        return changed
    }

    private func ensureItemFactsUnlocked(spaceId: String, epoch: Int, syncKey: String, blobLocalReady: Bool, now: String) throws {
        try withThrowingStatement("""
        INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,blob_local_ready,updated_at)
        VALUES(?,?,?,?,?) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET
          updated_at=excluded.updated_at;
        """, on: writeDB) { statement in
            bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch)); bindText(statement, 3, syncKey)
            sqlite3_bind_int(statement, 4, blobLocalReady ? 1 : 0); bindText(statement, 5, now); try requireDone(statement)
        }
    }

    private func resetBlobVersionFactsUnlocked(
        spaceId: String, epoch: Int, syncKey: String, sourceRevision: String,
        blobId: String?, localReady: Bool, now: String
    ) throws {
        try withThrowingStatement("""
        INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,blob_local_ready,blob_hub_ready,updated_at)
        VALUES(?,?,?,?,0,?) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET
          blob_local_ready=excluded.blob_local_ready,blob_hub_ready=0,updated_at=excluded.updated_at;
        """, on: writeDB) { statement in
            bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch)); bindText(statement, 3, syncKey)
            sqlite3_bind_int(statement, 4, localReady ? 1 : 0); bindText(statement, 5, now); try requireDone(statement)
        }
        guard let blobId else { return }
        try withThrowingStatement("""
        INSERT INTO macos_blob_item_facts_v4(
          space_id,key_epoch,sync_key,source_revision,blob_id,blob_local_ready,blob_hub_ready,updated_at
        ) VALUES(?,?,?,?,?,?,0,?) ON CONFLICT(space_id,key_epoch,sync_key,source_revision,blob_id) DO UPDATE SET
          blob_local_ready=excluded.blob_local_ready,blob_hub_ready=0,updated_at=excluded.updated_at;
        """, on: writeDB) { statement in
            bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch)); bindText(statement, 3, syncKey)
            bindText(statement, 4, sourceRevision); bindText(statement, 5, blobId)
            sqlite3_bind_int(statement, 6, localReady ? 1 : 0); bindText(statement, 7, now); try requireDone(statement)
        }
    }

    private func setBlobVersionReadyUnlocked(
        spaceId: String, epoch: Int, syncKey: String, sourceRevision: String, blobId: String,
        localReady: Bool? = nil, hubReady: Bool? = nil, now: String
    ) throws {
        try withThrowingStatement("""
        INSERT INTO macos_blob_item_facts_v4(
          space_id,key_epoch,sync_key,source_revision,blob_id,blob_local_ready,blob_hub_ready,updated_at
        ) VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(space_id,key_epoch,sync_key,source_revision,blob_id) DO UPDATE SET
          blob_local_ready=CASE WHEN ? IS NULL THEN blob_local_ready ELSE excluded.blob_local_ready END,
          blob_hub_ready=CASE WHEN ? IS NULL THEN blob_hub_ready ELSE excluded.blob_hub_ready END,
          updated_at=excluded.updated_at;
        """, on: writeDB) { statement in
            bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch)); bindText(statement, 3, syncKey)
            bindText(statement, 4, sourceRevision); bindText(statement, 5, blobId)
            sqlite3_bind_int(statement, 6, localReady == true ? 1 : 0); sqlite3_bind_int(statement, 7, hubReady == true ? 1 : 0)
            bindText(statement, 8, now)
            if localReady == nil { sqlite3_bind_null(statement, 9) } else { sqlite3_bind_int(statement, 9, localReady! ? 1 : 0) }
            if hubReady == nil { sqlite3_bind_null(statement, 10) } else { sqlite3_bind_int(statement, 10, hubReady! ? 1 : 0) }
            try requireDone(statement)
        }
        let localAssignment = localReady.map { $0 ? 1 : 0 }
        let hubAssignment = hubReady.map { $0 ? 1 : 0 }
        try withThrowingStatement("""
        UPDATE sync_item_facts SET
          blob_local_ready=COALESCE(?,blob_local_ready),blob_hub_ready=COALESCE(?,blob_hub_ready),updated_at=?
        WHERE space_id=? AND key_epoch=? AND sync_key=?;
        """, on: writeDB) { statement in
            bindOptionalInt(statement, 1, localAssignment); bindOptionalInt(statement, 2, hubAssignment)
            bindText(statement, 3, now); bindText(statement, 4, spaceId); sqlite3_bind_int64(statement, 5, Int64(epoch))
            bindText(statement, 6, syncKey); try requireDone(statement)
        }
    }

    private func updateDelivery(
        outboxId: Int64, targetScope: String, state: String, error: String?, retryAt: String?, ack: String?
    ) throws {
        try writeQueue.sync {
            try updateDeliveryUnlocked(
                outboxId: outboxId, targetScope: targetScope, state: state, error: error,
                retryAt: retryAt, ack: ack, now: Self.timestamp(Date())
            )
        }
    }

    private func markDeliveryAckedUnlocked(outboxId: Int64, targetScope: String, ack: EventAck) throws {
        let now = Self.timestamp(Date())
        try transaction {
            try updateDeliveryUnlocked(
                outboxId: outboxId, targetScope: targetScope, state: "acked", error: nil,
                retryAt: nil, ack: ack.hubSeq.map(String.init) ?? ack.eventId, now: now
            )
            if targetScope == "hub", let hubSeq = ack.hubSeq {
                let spaceId = try ackSpaceId(outboxId: outboxId)
                let epoch = try ackKeyEpoch(outboxId: outboxId)
                try withThrowingStatement("""
                INSERT INTO sync_item_facts(space_id,key_epoch,sync_key,hub_acked_seq,blob_local_ready,updated_at)
                VALUES(?,?,?,?,0,?) ON CONFLICT(space_id,key_epoch,sync_key) DO UPDATE SET
                  hub_acked_seq=MAX(COALESCE(hub_acked_seq,0),excluded.hub_acked_seq),updated_at=excluded.updated_at;
                """, on: writeDB) { statement in
                    bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                    bindText(statement, 3, ack.syncKey); sqlite3_bind_int64(statement, 4, hubSeq); bindText(statement, 5, now)
                    try requireDone(statement)
                }
            } else if targetScope.hasPrefix("peer:") {
                let peerId = String(targetScope.dropFirst(5))
                try requireActiveSpace { spaceId, epoch in
                    try ensureItemFactsUnlocked(spaceId: spaceId, epoch: epoch, syncKey: ack.syncKey, blobLocalReady: false, now: now)
                    try withThrowingStatement("""
                    INSERT INTO sync_item_peer_facts(space_id,key_epoch,sync_key,peer_device_id,lan_acked_sender_seq,updated_at)
                    VALUES(?,?,?,?,?,?) ON CONFLICT(space_id,key_epoch,sync_key,peer_device_id) DO UPDATE SET
                      lan_acked_sender_seq=MAX(COALESCE(lan_acked_sender_seq,0),excluded.lan_acked_sender_seq),updated_at=excluded.updated_at;
                    """, on: writeDB) { statement in
                        bindText(statement, 1, spaceId); sqlite3_bind_int64(statement, 2, Int64(epoch))
                        bindText(statement, 3, ack.syncKey); bindText(statement, 4, peerId)
                        sqlite3_bind_int64(statement, 5, ack.senderSeq); bindText(statement, 6, now); try requireDone(statement)
                    }
                }
            }
        }
    }

    private func updateDeliveryUnlocked(
        outboxId: Int64, targetScope: String, state: String, error: String?, retryAt: String?, ack: String?, now: String
    ) throws {
        try withThrowingStatement("""
        UPDATE sync_outbox_deliveries SET state=?,attempts=attempts+CASE WHEN ?='in_flight' THEN 1 ELSE 0 END,
          next_retry_at=?,last_attempt_at=?,
          ack_reference=?,acked_at=CASE WHEN ?='acked' THEN ? ELSE NULL END,last_error=?,updated_at=?
        WHERE outbox_id=? AND target_scope=?
          AND (? NOT IN ('pending','permanent_failure') OR state NOT IN ('acked','permanent_failure'));
        """, on: writeDB) { statement in
            bindText(statement, 1, state); bindText(statement, 2, state); bindOptionalText(statement, 3, retryAt)
            bindText(statement, 4, now); bindOptionalText(statement, 5, ack); bindText(statement, 6, state)
            bindText(statement, 7, now); bindOptionalText(statement, 8, error); bindText(statement, 9, now)
            sqlite3_bind_int64(statement, 10, outboxId); bindText(statement, 11, targetScope)
            bindText(statement, 12, state); try requireDone(statement)
        }
    }

    private func ackSpaceId(outboxId: Int64) throws -> String {
        var value = ""
        try withThrowingStatement("SELECT space_id FROM sync_outbox WHERE id=?;", on: writeDB) { statement in
            sqlite3_bind_int64(statement, 1, outboxId); if sqlite3_step(statement) == SQLITE_ROW { value = colText(statement, 0) }
        }
        return value
    }

    private func ackKeyEpoch(outboxId: Int64) throws -> Int {
        var value = 0
        try withThrowingStatement("SELECT key_epoch FROM sync_outbox WHERE id=?;", on: writeDB) { statement in
            sqlite3_bind_int64(statement, 1, outboxId); if sqlite3_step(statement) == SQLITE_ROW { value = Int(sqlite3_column_int64(statement, 0)) }
        }
        return value
    }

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
        if let hash = item.sourceAppIconHash, hash.count == 64 {
            let relative = "app-icons/\(hash).png"
            let exists = FileManager.default.fileExists(atPath: dataDir.appendingPathComponent(relative).path)
            try withThrowingStatement("""
            INSERT INTO macos_source_icon_routes_v2(
              icon_hash,key_epoch,target_scope,direction,local_file,state,last_error,updated_at
            )
            SELECT ?,s.key_epoch,'unrouted','download',?,?,NULL,? FROM sync_state s WHERE s.singleton_id=1
            ON CONFLICT(icon_hash,key_epoch,target_scope) DO UPDATE SET
              direction=excluded.direction,
              state=CASE WHEN macos_source_icon_routes_v2.state='completed' THEN 'completed' ELSE excluded.state END,
              local_file=COALESCE(macos_source_icon_routes_v2.local_file,excluded.local_file),
              next_retry_at=NULL,last_error=NULL,updated_at=excluded.updated_at;
            """, on: writeDB) { statement in
                bindText(statement, 1, hash); bindOptionalText(statement, 2, exists ? relative : nil)
                bindText(statement, 3, exists ? "completed" : "pending")
                bindText(statement, 4, Self.timestamp(Date())); try requireDone(statement)
            }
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
