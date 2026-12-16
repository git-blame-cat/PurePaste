import Foundation
import SQLite3

struct StorageBreakdown: Sendable, Equatable {
    var databaseBytes: Int64
    var imageBytes: Int64
    var thumbnailBytes: Int64
    var fileCacheBytes: Int64
    var appIconBytes: Int64

    var totalBytes: Int64 {
        databaseBytes + imageBytes + thumbnailBytes + fileCacheBytes + appIconBytes
    }
}

struct StoredTextPayload: Sendable {
    let plainText: String
    let richContent: String?
    let subKind: ClipboardSubKind?
}

struct ActiveSyncState: Sendable, Equatable {
    let spaceId: String
    let spaceName: String
    let keyEpoch: Int
    let lamportHighWater: Int64
    let localSeqHighWater: Int64
    let spaceResetGeneration: Int64
    let storageGeneration: Int64
    let admissionTicket: String?
}

struct StoredSyncPeer: Sendable, Hashable, Identifiable {
    var id: String { deviceId }
    let deviceId: String
    let deviceName: String
    let platform: String
    let tlsSPKISHA256: String
    let authenticatedEpoch: Int
    let lanHost: String?
    let lanPort: Int?
    let lastSeenAt: Date?
    let revokedAtMs: Int64?
    let restoredAtMs: Int64?

    var isActivelyRevoked: Bool {
        guard let rem = revokedAtMs, rem > 0 else { return false }
        if let rest = restoredAtMs { return rem > rest }
        return true
    }
}

struct StoredSyncBlob: Sendable, Hashable {
    let syncKey: String
    let blobId: String
    let role: String // image | file | source_icon
    let optional: Bool
    let plaintextSHA256: String
    let chunkHashes: [String]
    let plaintextBytes: Int64
    let ciphertextBytes: Int64
    let chunkSize: Int
    let chunkCount: Int
    let isZip: Bool
    let fileName: String?
    let localPath: String?
    let cloudAvailable: Bool
    let localAvailable: Bool
}

struct PendingPushCandidate: Sendable {
    let syncKey: String
    let itemKey: String
    let entityKind: String
    let keyEpoch: Int
    let hubRev: Int64
    let localSeq: Int64
    let deleted: Bool
    let protected: Bool
    let envelope: Data
    let envelopeSHA256: String
    let blobIds: [String]
    let requiredBlobIds: [String]
    let availableBlobIds: [String]
    let inlineCandidates: [StoredSyncBlob]
}

struct PendingBlobWork: Sendable {
    let syncKey: String
    let itemKey: String?
    let origin: String
    let cloudBlobPolicy: String
    let localState: String
    let blob: StoredSyncBlob
}

struct StoredPairingCommit: Sendable {
    let requestId: String
    let peerDeviceId: String
    let peerDeviceName: String
    let peerPlatform: String
    let peerTLSSPKISHA256: String
    let transcriptHash: String
    let encryptedBootstrap: Data
    let confirmTrueSHA256: String
    let confirmFalseSHA256: String
    let applicantProofSHA256: String
    let state: String // pending | committed | aborted
    let commitExpiresAt: String
}

struct InboundSyncApplyOutcome: Sendable {
    var committedItems: [ClipboardItem]
    var acks: [LANAckEntry]
    var changedAny: Bool
    var needRepushAny: Bool = false
    var decryptionFailedAny: Bool = false
    var updatedSpaceName: String? = nil
    var peersChanged: Bool = false
}

enum DatabaseWriteError: Error {
    case invalidRichContent
    case sqlite(String)
}

/// Protocol Suite v3 本地存储核心（Per-Item State · 7 张同步事实表，业务查询/同步/清理分别拆至 Database+*.swift）。
final class Database: @unchecked Sendable {
    let writeQueue = DispatchQueue(label: "com.purepaste.db.write", qos: .userInitiated)
    let readQueue = DispatchQueue(label: "com.purepaste.db.read", qos: .userInitiated)
    let cleanupGate = DispatchQueue(label: "com.purepaste.db.cleanup-gate")
    private let settingsIOQueue = DispatchQueue(label: "com.purepaste.db.settings-io", qos: .utility)
    private var settingsSaveWorkItem: DispatchWorkItem?
    private var pendingSettingsToSave: AppSettings?
    var cleanupDebounceWorkItem: DispatchWorkItem?
    var cachedStorageBytes: Int64?
    var pendingAddedBytes: Int64 = 0
    var pendingForceMeasure: Bool = false
    var pendingCleanupSettings: AppSettings?
    var pendingCleanupOnEvicted: (@Sendable () -> Void)?
    var writeDB: OpaquePointer?
    var readDB: OpaquePointer?
    let databaseURL: URL
    let dataDir: URL

    var localDeviceId: String = ""
    var localIdentity: DeviceIdentity?
    var autoUploadThresholdBytes: Int64 = 10 * 1_024 * 1_024
    var syncSensitiveEnabled: Bool = false

    private static let isoLock = NSLock()
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    init(customDataDir: URL? = nil) throws {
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
        try executeScript("PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;", on: writeDB)
        try initializeSchema()

        guard sqlite3_open_v2(
            databaseURL.path,
            &readDB,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw databaseError("无法打开 SQLite 读连接", connection: readDB)
        }
        try executeScript("PRAGMA busy_timeout=5000; PRAGMA query_only=ON; PRAGMA foreign_keys=ON;", on: readDB)
    }

    deinit {
        if let readDB { sqlite3_close(readDB) }
        if let writeDB { sqlite3_close(writeDB) }
    }

    func configureSyncPolicy(deviceId: String, autoUploadMaxMB: Int, syncSensitive: Bool) {
        writeQueue.sync {
            self.localDeviceId = deviceId.lowercased()
            self.autoUploadThresholdBytes = autoUploadMaxMB <= 0 ? 0 : Int64(autoUploadMaxMB) * 1_024 * 1_024
            self.syncSensitiveEnabled = syncSensitive
        }
    }

    // MARK: - Protocol Suite v3 Schema 初始化

    private static func resolveSchemaURL() -> URL? {
        if let mainURL = Bundle.main.url(forResource: "schema", withExtension: "sql") {
            return mainURL
        }
        // 兼容 swift run / swift test 非打包直跑：从源码路径回溯仓库根目录 spec/schema.sql
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Storage
            .deletingLastPathComponent() // PurePaste
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // repo root
        let devURL = repoRoot.appendingPathComponent("spec/schema.sql")
        return FileManager.default.fileExists(atPath: devURL.path) ? devURL : nil
    }

    private func initializeSchema() throws {
        guard let schemaURL = Self.resolveSchemaURL(),
              let schema = try? String(contentsOf: schemaURL, encoding: .utf8) else {
            throw databaseError("缺少权威 schema.sql 资源", connection: writeDB)
        }
        let bodySchema = schema
            .replacingOccurrences(of: "PRAGMA foreign_keys = ON;", with: "")
            .replacingOccurrences(of: "PRAGMA journal_mode = WAL;", with: "")

        try executeScript("PRAGMA journal_mode=WAL;", on: writeDB)
        try executeScript(bodySchema, on: writeDB)
        try migrateMemberEntitySchemaUnlocked()

        let now = Self.timestamp(Date())
        try executeScript("""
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
    }

    // MARK: - 设置持久化

    func loadSettings() -> AppSettings {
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
        decoded.dockClearBlurRadius = max(0, min(40, decoded.dockClearBlurRadius))
        decoded.previewClearBlurRadius = max(0, min(40, decoded.previewClearBlurRadius))
        if decoded.retention.unit != .forever && decoded.retention.value <= 0 {
            decoded.retention.value = 30
        }
        return decoded
    }

    /// 后台串行队列 + 150ms 合并防抖写盘，避免滑块拖拽或连续输入在主线程高频同步原子写文件。
    func saveSettings(_ settings: AppSettings) {
        settingsIOQueue.async { [weak self] in
            guard let self else { return }
            self.pendingSettingsToSave = settings
            self.settingsSaveWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, let latest = self.pendingSettingsToSave else { return }
                self.pendingSettingsToSave = nil
                self.settingsSaveWorkItem = nil
                self.saveJSONFile(latest, name: "settings.json")
            }
            self.settingsSaveWorkItem = item
            self.settingsIOQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: item)
        }
    }

    /// 进程退出前同步刷盘待合并的设置快照，避免防抖窗口内退出丢失最新配置。
    func flushSettings() {
        settingsIOQueue.sync {
            settingsSaveWorkItem?.cancel()
            settingsSaveWorkItem = nil
            if let latest = pendingSettingsToSave {
                pendingSettingsToSave = nil
                saveJSONFile(latest, name: "settings.json")
            }
        }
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
        try exec("""
        INSERT INTO clipboard_items(
            id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
            content_device_id,content_device_name,updated_by_device_id,
            content,rich_content,content_hash,perceptual_hash,summary,text_char_count,
            search_text,file_types,size_bytes,width,height,thumbnail_file,use_count,
            is_favorite,is_pinned,is_sensitive,note,remote_file_state,platform,
            created_at,updated_at,meta_updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """, [
            .text(item.id), .text(item.syncKey), .text(item.kind.rawValue),
            .opt(item.subKind?.rawValue), .opt(item.groupId),
            .opt(item.sourceAppId), .text(item.sourceRevision),
            .text(item.contentDeviceId), .text(item.contentDeviceName),
            .text(item.updatedByDeviceId), .text(item.content),
            .opt(item.richContent), .text(item.contentHash),
            .opt(item.perceptualHash), .text(item.summary),
            .int(max(0, item.textCharCount)),
            .opt(item.searchText), .opt(item.fileTypes),
            .int64(max(0, item.sizeBytes)),
            .opt(item.width), .opt(item.height),
            .opt(item.thumbnailFile), .int(max(0, item.useCount)),
            .bool(item.isFavorite), .bool(item.isPinned), .bool(item.isSensitive),
            .opt(item.note), .opt(item.remoteFileState), .text(item.platform),
            .text(Self.timestamp(item.createdAt)), .text(Self.timestamp(item.updatedAt)),
            .text(Self.timestamp(item.metaUpdatedAt))
        ])
    }

    func loadItemBySyncKeyUnlocked(syncKey: String) -> ClipboardItem? {
        queryOne("""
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
        """, [.text(syncKey)], on: writeDB) { r in
            ClipboardItem(
                id: r.text(0), syncKey: r.text(1),
                kind: ClipboardKind(rawValue: r.text(2)) ?? .text,
                subKind: r.optText(3).flatMap(ClipboardSubKind.init(rawValue:)),
                groupId: r.optText(4), sourceAppId: r.optText(5),
                sourceAppName: r.optText(6), sourceAppIconHash: r.optText(7),
                sourceAppAccentStart: r.text(8), sourceAppAccentEnd: r.text(9),
                sourceRevision: r.text(10), contentDeviceId: r.text(11),
                contentDeviceName: r.text(12), updatedByDeviceId: r.text(13),
                content: r.text(14), richContent: r.optText(15),
                contentHash: r.text(16), perceptualHash: r.optText(17),
                summary: r.text(18), textCharCount: r.int(19),
                searchText: r.optText(20), fileTypes: r.optText(21),
                sizeBytes: r.int64(22), width: r.optInt(23),
                height: r.optInt(24), thumbnailFile: r.optText(25),
                useCount: r.int(26), isFavorite: r.bool(27),
                isPinned: r.bool(28), isSensitive: r.bool(29),
                note: r.optText(30), remoteFileState: r.optText(31), platform: r.text(32),
                createdAt: Self.date(r.text(33)), updatedAt: Self.date(r.text(34)),
                metaUpdatedAt: Self.date(r.text(35)), syncFacts: .empty
            )
        }
    }

    func loadSnapshotItemBodyUnlocked(syncKey: String) -> SnapshotItemBody? {
        guard let item = loadItemBySyncKeyUnlocked(syncKey: syncKey) else { return nil }
        let sourceApp: SnapshotSourceApp? = (item.sourceAppId != nil && item.sourceAppName != nil)
            ? SnapshotSourceApp(
                id: item.sourceAppId!, name: item.sourceAppName!, platform: item.platform,
                iconHash: item.sourceAppIconHash, accentStart: item.sourceAppAccentStart, accentEnd: item.sourceAppAccentEnd
            ) : nil
        return SnapshotItemBody(
            kind: item.kind.rawValue, subKind: item.subKind?.rawValue, groupId: item.groupId,
            sourceApp: sourceApp, contentDeviceId: item.contentDeviceId,
            contentDeviceName: item.contentDeviceName, updatedByDeviceId: item.updatedByDeviceId,
            content: item.kind == .text ? item.content : "", searchText: item.searchText, richContent: item.richContent,
            contentHash: item.contentHash, summary: item.summary, textCharCount: item.textCharCount,
            fileTypes: item.fileTypes, sizeBytes: item.sizeBytes, width: item.width, height: item.height,
            useCount: item.useCount, isFavorite: item.isFavorite, isPinned: item.isPinned,
            isSensitive: item.isSensitive, note: item.note, platform: item.platform,
            createdAt: Self.timestamp(item.createdAt), updatedAt: Self.timestamp(item.updatedAt),
            metaUpdatedAt: Self.timestamp(item.metaUpdatedAt)
        )
    }

    func loadGroupBodyUnlocked(groupId: String) -> SnapshotGroupBody? {
        queryOne(
            "SELECT id,name,icon,is_hidden,sort_order,created_at,updated_at FROM clipboard_groups WHERE id=? LIMIT 1;",
            [.text(groupId)], on: writeDB
        ) { r in
            SnapshotGroupBody(
                id: r.text(0), name: r.text(1), icon: r.text(2),
                isHidden: r.bool(3), sortOrder: r.int(4),
                createdAt: r.text(5), updatedAt: r.text(6)
            )
        }
    }

    func loadLocalItemSnapshotUnlocked(syncKey: String) -> ItemSnapshotPayload? {
        guard let row = queryOne("""
        SELECT is_present,
               content_ver_seq,content_ver_device,presence_ver_seq,presence_ver_device,
               favorite_ver_seq,favorite_ver_device,pinned_ver_seq,pinned_ver_device,
               note_ver_seq,note_ver_device,group_ref_ver_seq,group_ref_ver_device,
               sensitive_ver_seq,sensitive_ver_device
        FROM sync_items WHERE sync_key=? AND entity_kind='item' LIMIT 1;
        """, [.text(syncKey)], on: writeDB, { r in
            (
                r.bool(0),
                CRDTItemVersions(
                    content: .init(seq: r.int64(1), deviceId: r.text(2)),
                    presence: .init(seq: r.int64(3), deviceId: r.text(4)),
                    favorite: .init(seq: r.int64(5), deviceId: r.text(6)),
                    pinned: .init(seq: r.int64(7), deviceId: r.text(8)),
                    note: .init(seq: r.int64(9), deviceId: r.text(10)),
                    groupRef: .init(seq: r.int64(11), deviceId: r.text(12)),
                    sensitive: .init(seq: r.int64(13), deviceId: r.text(14))
                )
            )
        }) else { return nil }
        if !row.0 {
            return ItemSnapshotPayload(syncKey: syncKey, isPresent: false, versions: row.1, item: nil, blobs: [])
        }
        let body = loadSnapshotItemBodyUnlocked(syncKey: syncKey)
        let blobs = loadBlobsUnlocked(syncKey: syncKey, on: writeDB).map {
            SnapshotBlobDescriptor(
                blobId: $0.blobId, role: $0.role, optional: $0.optional,
                plaintextSHA256: $0.plaintextSHA256, plaintextBytes: $0.plaintextBytes,
                ciphertextBytes: $0.ciphertextBytes, chunkSize: $0.chunkSize,
                chunkCount: $0.chunkCount, isZip: $0.isZip, fileName: $0.fileName
            )
        }.sorted { $0.blobId < $1.blobId }
        return ItemSnapshotPayload(syncKey: syncKey, isPresent: body != nil, versions: row.1, item: body, blobs: blobs)
    }

    func loadSimpleEntityVersionsUnlocked(syncKey: String, entityKind: String) -> (isPresent: Bool, versions: CRDTGroupVersions, localSeq: Int64)? {
        queryOne("""
        SELECT is_present, content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device, local_seq
        FROM sync_items WHERE sync_key=? AND entity_kind=? LIMIT 1;
        """, [.text(syncKey), .text(entityKind)], on: writeDB) { r in
            (
                r.bool(0),
                CRDTGroupVersions(
                    content: .init(seq: r.int64(1), deviceId: r.text(2)),
                    presence: .init(seq: r.int64(3), deviceId: r.text(4))
                ),
                r.int64(5)
            )
        }
    }

    func loadSyncItemLocalSeqUnlocked(syncKey: String) -> Int64 {
        queryOne("SELECT local_seq FROM sync_items WHERE sync_key=?;", [.text(syncKey)], on: writeDB) { $0.int64(0) } ?? 0
    }

    /// 检查本机是否已持有可直接复用的就绪密文快照（prep_state='ready'、local_seq>0 且 epoch 匹配）。
    func hasReadyLocalPayloadUnlocked(syncKey: String, keyEpoch: Int) -> Bool {
        queryOne("""
        SELECT 1 FROM sync_items si
        JOIN sync_item_payloads p ON p.sync_key=si.sync_key
        WHERE si.sync_key=? AND si.prep_state='ready' AND si.local_seq>0 AND p.key_epoch=?
        LIMIT 1;
        """, [.text(syncKey), .int(keyEpoch)], on: writeDB) { _ in true } ?? false
    }

    func loadSyncItemSensitiveFlagsUnlocked(syncKey: String) -> (isPresent: Bool, isSensitive: Bool, syncEligible: Bool)? {
        queryOne(
            "SELECT is_present, is_sensitive, sync_eligible FROM sync_items WHERE sync_key=?;",
            [.text(syncKey)], on: writeDB
        ) { ($0.bool(0), $0.bool(1), $0.bool(2)) }
    }

    func findSyncKeyByItemKeyUnlocked(_ itemKey: String) -> String? {
        queryOne("SELECT sync_key FROM sync_items WHERE item_key=? LIMIT 1;", [.text(itemKey)], on: writeDB) { $0.text(0) }
    }

    func loadBlobsUnlocked(syncKey: String, on db: OpaquePointer?) -> [StoredSyncBlob] {
        query("""
        SELECT b.sync_key,b.blob_id,b.role,b.optional,sb.plaintext_sha256,sb.chunk_hashes_json,
               sb.plaintext_bytes,sb.ciphertext_bytes,sb.chunk_size,sb.chunk_count,b.is_zip,b.file_name,
               b.local_path,sb.cloud_available,b.local_available
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id=b.blob_id
        WHERE b.sync_key=?;
        """, [.text(syncKey)], on: db, readSyncBlobRow)
    }

    func readSyncBlobRow(_ r: SQLRow) -> StoredSyncBlob {
        let hashes = (try? JSONDecoder().decode([String].self, from: Data(r.text(5).utf8))) ?? []
        return StoredSyncBlob(
            syncKey: r.text(0), blobId: r.text(1), role: r.text(2),
            optional: r.bool(3), plaintextSHA256: r.text(4), chunkHashes: hashes,
            plaintextBytes: r.int64(6), ciphertextBytes: r.int64(7),
            chunkSize: r.int(8), chunkCount: r.int(9),
            isZip: r.bool(10), fileName: r.optText(11), localPath: r.optText(12),
            cloudAvailable: r.bool(13), localAvailable: r.bool(14)
        )
    }

    func readPendingBlobWorkRow(_ r: SQLRow) -> PendingBlobWork {
        let hashes = (try? JSONDecoder().decode([String].self, from: Data(r.text(9).utf8))) ?? []
        let blob = StoredSyncBlob(
            syncKey: r.text(0), blobId: r.text(5), role: r.text(6),
            optional: r.bool(7), plaintextSHA256: r.text(8), chunkHashes: hashes,
            plaintextBytes: r.int64(10), ciphertextBytes: r.int64(11),
            chunkSize: r.int(12), chunkCount: r.int(13), isZip: r.bool(14),
            fileName: r.optText(15), localPath: r.optText(16),
            cloudAvailable: r.bool(17), localAvailable: r.bool(18)
        )
        return PendingBlobWork(
            syncKey: r.text(0), itemKey: r.optText(1), origin: r.text(2),
            cloudBlobPolicy: r.text(3), localState: r.text(4), blob: blob
        )
    }

    func upsertSyncItemPayloadUnlocked(
        syncKey: String, keyEpoch: Int, deleted: Bool, protected: Bool,
        envelope: Data, envelopeSHA256: String, now: String
    ) throws {
        try exec("""
        INSERT INTO sync_item_payloads(sync_key,key_epoch,sealed_deleted,sealed_protected,envelope,envelope_sha256,updated_at)
        VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(sync_key) DO UPDATE SET
            key_epoch=excluded.key_epoch, sealed_deleted=excluded.sealed_deleted,
            sealed_protected=excluded.sealed_protected, envelope=excluded.envelope,
            envelope_sha256=excluded.envelope_sha256, updated_at=excluded.updated_at;
        """, [
            .text(syncKey), .int(keyEpoch), .bool(deleted), .bool(protected),
            .blob(envelope), .text(envelopeSHA256), .text(now)
        ])
    }

    /// 范式化写入：先 upsert 全局实体 sync_blobs（仅 Hub 权威来源覆写 cloud_available），再写卡片关联 sync_item_blobs。
    /// 若 Hub 权威来源将某 Blob 从云端可用(1)降级为不可用(0)（淘汰/过期），原子将引用条目的 cloud_blob_policy 降级为 defer 防止重传复活风暴。
    func upsertSyncBlobUnlocked(_ blob: StoredSyncBlob, syncKey: String, authoritativeCloud: Bool = false, now: String) throws {
        let wasCloudAvailable = (authoritativeCloud && !blob.cloudAvailable)
            && (queryOne("SELECT cloud_available FROM sync_blobs WHERE blob_id=?;", [.text(blob.blobId)], on: writeDB) { $0.bool(0) } ?? false)
        let hashesJSON = (try? String(data: JSONEncoder().encode(blob.chunkHashes), encoding: .utf8)) ?? "[]"
        try exec("""
        INSERT INTO sync_blobs(
            blob_id,plaintext_sha256,chunk_hashes_json,plaintext_bytes,ciphertext_bytes,
            chunk_size,chunk_count,cloud_available,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(blob_id) DO UPDATE SET
            chunk_hashes_json=CASE WHEN excluded.chunk_hashes_json<>'[]' THEN excluded.chunk_hashes_json ELSE sync_blobs.chunk_hashes_json END,
            ciphertext_bytes=MAX(sync_blobs.ciphertext_bytes,excluded.ciphertext_bytes),
            cloud_available=CASE WHEN ?=1 THEN excluded.cloud_available ELSE sync_blobs.cloud_available END,
            updated_at=excluded.updated_at;
        """, [
            .text(blob.blobId), .text(blob.plaintextSHA256), .text(hashesJSON),
            .int64(blob.plaintextBytes), .int64(blob.ciphertextBytes),
            .int(blob.chunkSize), .int(max(1, blob.chunkCount)),
            .bool(authoritativeCloud && blob.cloudAvailable),
            .text(now), .bool(authoritativeCloud)
        ])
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

        try exec("""
        INSERT INTO sync_item_blobs(
            sync_key,blob_id,role,optional,is_zip,file_name,local_path,local_available,updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?)
        ON CONFLICT(sync_key,blob_id) DO UPDATE SET
            is_zip=excluded.is_zip,
            file_name=COALESCE(excluded.file_name,sync_item_blobs.file_name),
            local_path=COALESCE(excluded.local_path,sync_item_blobs.local_path),
            local_available=MAX(sync_item_blobs.local_available,excluded.local_available),
            updated_at=excluded.updated_at;
        """, [
            .text(syncKey), .text(blob.blobId), .text(blob.role),
            .bool(blob.optional), .bool(blob.isZip),
            .opt(blob.fileName), .opt(effectiveLocalPath),
            .bool(effectiveLocalAvailable), .text(now)
        ])
    }

    func setBlobCloudAvailableUnlocked(blobId: String, available: Bool, now: String) throws {
        let wasCloudAvailable = !available
            && (queryOne("SELECT cloud_available FROM sync_blobs WHERE blob_id=?;", [.text(blobId)], on: writeDB) { $0.bool(0) } ?? false)
        try exec("UPDATE sync_blobs SET cloud_available=?, updated_at=? WHERE blob_id=?;", [.bool(available), .text(now), .text(blobId)])
        if wasCloudAvailable {
            try downgradeCloudEvictedBlobUnlocked(blobId: blobId, now: now)
        }
    }

    func downgradeCloudEvictedBlobUnlocked(blobId: String, now: String) throws {
        try exec("""
        UPDATE sync_items SET cloud_blob_policy='defer', updated_at=?
        WHERE cloud_blob_policy IN ('auto','requested')
          AND sync_key IN (SELECT sync_key FROM sync_item_blobs WHERE blob_id=? AND optional=0);
        """, [.text(now), .text(blobId)])
    }

    func pruneUnreferencedBlobsUnlocked() throws {
        try executeScript("DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id);", on: writeDB)
    }

    func upsertTargetFactUnlocked(
        syncKey: String, targetId: String, confirmedContent: String,
        pushedLocalSeq: Int64, remoteSeq: Int64, pendingCompleteAck: Bool,
        lastError: String?, now: String
    ) throws {
        try exec("""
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
        """, [
            .text(syncKey), .text(targetId), .text(confirmedContent),
            .int64(pushedLocalSeq), .int64(remoteSeq),
            .bool(pendingCompleteAck), .opt(lastError), .text(now)
        ])
    }

    func upsertTargetErrorUnlocked(syncKey: String, targetId: String, error: String, now: String) throws {
        let retry = Self.timestamp(Date().addingTimeInterval(15))
        try exec("""
        INSERT INTO sync_item_targets(sync_key,target_id,confirmed_content,pushed_local_seq,remote_seq,last_error,attempts,next_retry_at,updated_at)
        VALUES(?,?,'none',0,0,?,1,?,?)
        ON CONFLICT(sync_key,target_id) DO UPDATE SET
            last_error=excluded.last_error, attempts=sync_item_targets.attempts+1,
            next_retry_at=excluded.next_retry_at, updated_at=excluded.updated_at;
        """, [.text(syncKey), .text(targetId), .text(error), .text(retry), .text(now)])
    }

    func markPrepErrorUnlocked(syncKey: String, error: String, now: String) throws {
        let nonEmpty = error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "prep_failed" : String(error.prefix(200))
        try exec("UPDATE sync_items SET prep_state='failed', prep_error=?, updated_at=? WHERE sync_key=?;", [.text(nonEmpty), .text(now), .text(syncKey)])
    }

    func upsertSyncPeerUnlocked(_ peer: StoredSyncPeer) throws {
        try exec("""
        INSERT INTO sync_peers(device_id,device_name,platform,tls_spki_sha256,authenticated_epoch,lan_host,lan_port,last_seen_at)
        VALUES(?,?,?,?,?,?,?,?)
        ON CONFLICT(device_id) DO UPDATE SET
            device_name=excluded.device_name, platform=excluded.platform,
            tls_spki_sha256=excluded.tls_spki_sha256, authenticated_epoch=excluded.authenticated_epoch,
            lan_host=COALESCE(excluded.lan_host,sync_peers.lan_host),
            lan_port=COALESCE(excluded.lan_port,sync_peers.lan_port),
            last_seen_at=COALESCE(excluded.last_seen_at,sync_peers.last_seen_at);
        """, [
            .text(peer.deviceId.lowercased()), .text(peer.deviceName), .text(peer.platform),
            .text(peer.tlsSPKISHA256), .int(peer.authenticatedEpoch),
            .opt(peer.lanHost), .opt(peer.lanPort), .opt(peer.lastSeenAt.map(Self.timestamp))
        ])
    }

    func mergeRemovedDevicesUnlocked(_ incoming: [RemovedDeviceRecord], localDeviceId: String) throws -> Bool {
        let now = Self.timestamp(Date())
        let localLower = localDeviceId.lowercased()
        var localRevoked = false
        for rec in incoming where rec.removedAtMs > 0 {
            let dev = rec.deviceId.lowercased()
            try exec("""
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
            """, [.text(dev), .opt(rec.tlsSpkiSha256), .int64(rec.removedAtMs), .opt(rec.restoredAtMs), .text(now)])
            if dev == localLower,
               let (rem, rest) = queryOne("SELECT removed_at_ms,restored_at_ms FROM sync_removed_peers WHERE device_id=?;", [.text(dev)], on: writeDB, { ($0.int64(0), $0.optInt64(1)) }),
               rem > 0 && (rest == nil || rem > rest!) {
                localRevoked = true
            }
        }
        return localRevoked
    }

    private func migrateMemberEntitySchemaUnlocked() throws {
        let stateSql = queryOne(
            "SELECT COALESCE(sql, '') FROM sqlite_master WHERE type='table' AND name='sync_state';",
            on: writeDB
        ) { $0.text(0) } ?? ""
        if !stateSql.contains("admission_ticket") {
            _ = try? executeScript("ALTER TABLE sync_state ADD COLUMN admission_ticket TEXT;", on: writeDB)
        }

        let itemsSql = queryOne(
            "SELECT COALESCE(sql, '') FROM sqlite_master WHERE type='table' AND name='sync_items';",
            on: writeDB
        ) { $0.text(0) } ?? ""
        if !itemsSql.contains("'member'") {
            try executeScript("PRAGMA foreign_keys = OFF;", on: writeDB)
            defer { _ = try? executeScript("PRAGMA foreign_keys = ON;", on: writeDB) }
            try transaction {
                try executeScript("""
                CREATE TABLE sync_items_new (
                    sync_key               TEXT PRIMARY KEY,
                    entity_kind            TEXT NOT NULL CHECK (entity_kind IN ('item', 'group', 'space', 'member')),
                    item_id                TEXT,
                    item_key               TEXT UNIQUE,
                    origin                 TEXT NOT NULL CHECK (origin IN ('local', 'remote')),
                    is_present             INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
                    is_sensitive           INTEGER NOT NULL DEFAULT 0 CHECK (is_sensitive IN (0, 1)),
                    is_protected           INTEGER NOT NULL DEFAULT 0 CHECK (is_protected IN (0, 1)),
                    content_ver_seq        INTEGER NOT NULL DEFAULT 0 CHECK (content_ver_seq >= 0),
                    content_ver_device     TEXT NOT NULL DEFAULT '',
                    presence_ver_seq       INTEGER NOT NULL DEFAULT 0 CHECK (presence_ver_seq >= 0),
                    presence_ver_device    TEXT NOT NULL DEFAULT '',
                    favorite_ver_seq       INTEGER NOT NULL DEFAULT 0 CHECK (favorite_ver_seq >= 0),
                    favorite_ver_device    TEXT NOT NULL DEFAULT '',
                    pinned_ver_seq         INTEGER NOT NULL DEFAULT 0 CHECK (pinned_ver_seq >= 0),
                    pinned_ver_device      TEXT NOT NULL DEFAULT '',
                    note_ver_seq           INTEGER NOT NULL DEFAULT 0 CHECK (note_ver_seq >= 0),
                    note_ver_device        TEXT NOT NULL DEFAULT '',
                    group_ref_ver_seq      INTEGER NOT NULL DEFAULT 0 CHECK (group_ref_ver_seq >= 0),
                    group_ref_ver_device   TEXT NOT NULL DEFAULT '',
                    sensitive_ver_seq      INTEGER NOT NULL DEFAULT 0 CHECK (sensitive_ver_seq >= 0),
                    sensitive_ver_device   TEXT NOT NULL DEFAULT '',
                    local_seq              INTEGER NOT NULL DEFAULT 0 CHECK (local_seq >= 0),
                    hub_rev                INTEGER NOT NULL DEFAULT 0 CHECK (hub_rev >= 0),
                    payload_updated_at_ms  INTEGER NOT NULL DEFAULT 0 CHECK (payload_updated_at_ms >= 0),
                    prep_state             TEXT NOT NULL DEFAULT 'pending_state'
                                           CHECK (prep_state IN ('pending_content', 'pending_state', 'ready', 'failed')),
                    prep_error             TEXT,
                    history_backfill       INTEGER NOT NULL DEFAULT 0 CHECK (history_backfill IN (0, 1)),
                    sync_eligible          INTEGER NOT NULL DEFAULT 1 CHECK (sync_eligible IN (0, 1)),
                    cloud_blob_policy      TEXT NOT NULL DEFAULT 'auto'
                                           CHECK (cloud_blob_policy IN ('auto', 'defer', 'requested', 'canceled', 'blocked')),
                    local_state            TEXT NOT NULL DEFAULT 'managed'
                                           CHECK (local_state IN ('managed', 'metadata', 'external', 'external_missing')),
                    needs_blob_pull        INTEGER NOT NULL DEFAULT 0 CHECK (needs_blob_pull IN (0, 1)),
                    updated_at             TEXT NOT NULL,
                    CHECK (
                        (prep_state = 'failed' AND prep_error IS NOT NULL AND length(prep_error) > 0)
                        OR
                        (prep_state <> 'failed' AND prep_error IS NULL)
                    ),
                    CHECK (entity_kind = 'item' OR (is_protected = 1 AND history_backfill = 0)),
                    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
                );
                INSERT INTO sync_items_new SELECT * FROM sync_items;
                DROP TABLE sync_items;
                ALTER TABLE sync_items_new RENAME TO sync_items;
                CREATE INDEX IF NOT EXISTS idx_sync_items_local_seq ON sync_items (prep_state, history_backfill, local_seq);
                CREATE INDEX IF NOT EXISTS idx_sync_items_item_id ON sync_items (entity_kind, item_id);
                CREATE INDEX IF NOT EXISTS idx_sync_items_needs_blob_pull ON sync_items (updated_at) WHERE is_present = 1 AND needs_blob_pull = 1;
                """, on: writeDB)
            }
        }
    }

    func readSyncStateUnlocked() throws -> ActiveSyncState {
        guard let out = try queryOneThrowing("""
        SELECT space_id,space_name,key_epoch,lamport_high_water,local_seq_high_water,
               space_reset_generation,storage_generation,admission_ticket
        FROM sync_state WHERE singleton_id=1;
        """, on: writeDB, { r in
            ActiveSyncState(
                spaceId: r.text(0), spaceName: r.text(1), keyEpoch: r.int(2),
                lamportHighWater: r.int64(3), localSeqHighWater: r.int64(4),
                spaceResetGeneration: r.int64(5), storageGeneration: r.int64(6),
                admissionTicket: r.optText(7)
            )
        }) else {
            throw databaseError("sync_state 缺失", connection: writeDB)
        }
        return out
    }

    func nextLamportUnlocked() throws -> Int64 {
        try exec("UPDATE sync_state SET lamport_high_water=lamport_high_water+1,updated_at=? WHERE singleton_id=1;", [.text(Self.timestamp(Date()))])
        return try readSyncStateUnlocked().lamportHighWater
    }

    func observeLamportUnlocked(_ remoteSeq: Int64) throws {
        guard remoteSeq > 0 else { return }
        try exec("UPDATE sync_state SET lamport_high_water=MAX(lamport_high_water,?),updated_at=? WHERE singleton_id=1;", [.int64(remoteSeq), .text(Self.timestamp(Date()))])
    }

    func nextLocalSeqUnlocked() throws -> Int64 {
        try exec("UPDATE sync_state SET local_seq_high_water=local_seq_high_water+1,updated_at=? WHERE singleton_id=1;", [.text(Self.timestamp(Date()))])
        return try readSyncStateUnlocked().localSeqHighWater
    }

    func readTargetCursorUnlocked(targetId: String, on db: OpaquePointer?) -> SyncWindowCursor {
        queryOne(
            "SELECT synced_seq,window_high,catchup_before FROM sync_target_cursors WHERE target_id=?;",
            [.text(targetId)], on: db
        ) { r in
            SyncWindowCursor(syncedSeq: r.int64(0), windowHigh: r.int64(1), catchupBefore: r.optInt64(2))
        } ?? SyncWindowCursor()
    }

    func upsertTargetCursorUnlocked(targetId: String, cursor: SyncWindowCursor) throws {
        try exec("""
        INSERT INTO sync_target_cursors(target_id,synced_seq,window_high,catchup_before,updated_at)
        VALUES(?,?,?,?,?)
        ON CONFLICT(target_id) DO UPDATE SET
            synced_seq=excluded.synced_seq, window_high=excluded.window_high,
            catchup_before=excluded.catchup_before, updated_at=excluded.updated_at;
        """, [.text(targetId), .int64(cursor.syncedSeq), .int64(cursor.windowHigh), .opt(cursor.catchupBefore), .text(Self.timestamp(Date()))])
    }

    func validateRichContent(_ item: ClipboardItem) throws {
        let expectsRich = item.kind == .text && (item.subKind == .html || item.subKind == .rtf)
        if expectsRich {
            guard let rich = item.richContent, !rich.isEmpty else { throw DatabaseWriteError.invalidRichContent }
        } else if item.richContent != nil {
            throw DatabaseWriteError.invalidRichContent
        }
    }

    static func timestamp(_ date: Date) -> String {
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFormatter.string(from: date)
    }

    static func parseTimestamp(_ raw: String) -> Date? {
        guard raw.count == 24 else { return nil }
        isoLock.lock()
        defer { isoLock.unlock() }
        return isoFormatter.date(from: raw)
    }

    static func date(_ raw: String) -> Date {
        parseTimestamp(raw) ?? Date()
    }

    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }
}
