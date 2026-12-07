package com.purepaste.app.storage

import android.content.Context
import androidx.room.Dao
import androidx.room.Database
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.RawQuery
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.RoomRawQuery
import androidx.room.Upsert
import androidx.room.immediateTransaction
import androidx.room.migration.Migration
import androidx.room.useWriterConnection
import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow

internal const val LIST_COLUMNS = """
    i.id, i.sync_key, i.kind, i.sub_kind, i.group_id, i.source_revision,
    i.content_device_id, i.content_device_name, i.source_app_id, a.name AS source_app_name,
    i.summary, i.note, i.text_char_count, i.size_bytes, i.width, i.height,
    i.file_types, CASE WHEN i.kind = 'files' THEN i.content ELSE NULL END AS files_json,
    CASE WHEN i.kind = 'image' THEN i.content ELSE NULL END AS image_rel_path,
    (SELECT b.local_path FROM sync_item_blobs b WHERE b.sync_key = i.sync_key AND b.optional = 0 AND b.local_available = 1 LIMIT 1) AS primary_blob_local_path,
    i.remote_file_state, i.use_count, i.created_at, i.updated_at,
    i.is_favorite, i.is_pinned, i.is_sensitive, i.thumbnail_file,
    a.icon_hash, a.accent_start, a.accent_end,
    COALESCE(si.origin, 'local') AS sync_origin,
    COALESCE(si.sync_eligible, 1) AS sync_eligible,
    COALESCE(si.local_seq, 0) AS sync_local_seq,
    COALESCE(si.prep_state, 'ready') AS prep_state,
    si.prep_error AS prep_error,
    COALESCE(si.local_state, 'managed') AS local_state,
    COALESCE(si.cloud_blob_policy, 'auto') AS cloud_blob_policy,
    EXISTS(SELECT 1 FROM sync_item_blobs b WHERE b.sync_key = i.sync_key AND b.optional = 0) AS has_required_blob,
    COALESCE((SELECT MIN(b.local_available) FROM sync_item_blobs b WHERE b.sync_key = i.sync_key AND b.optional = 0), 1) AS blob_local_available,
    COALESCE((SELECT MIN(sb.cloud_available) FROM sync_item_blobs b JOIN sync_blobs sb ON sb.blob_id = b.blob_id WHERE b.sync_key = i.sync_key AND b.optional = 0), 0) AS blob_cloud_available,
    'none' AS lan_confirmed_content,
    0 AS lan_pushed_up_to_date,
    0 AS lan_all_complete,
    NULL AS lan_last_error,
    COALESCE((
      SELECT t.confirmed_content FROM sync_item_targets t
      WHERE t.sync_key = i.sync_key AND t.target_id = 'hub'
    ), 'none') AS hub_confirmed_content,
    COALESCE((
      SELECT CASE WHEN t.pushed_local_seq >= COALESCE(si.local_seq, 0) THEN 1 ELSE 0 END
      FROM sync_item_targets t
      WHERE t.sync_key = i.sync_key AND t.target_id = 'hub'
    ), 0) AS hub_pushed_up_to_date,
    (
      SELECT t.last_error FROM sync_item_targets t
      WHERE t.sync_key = i.sync_key AND t.target_id = 'hub'
    ) AS hub_last_error
"""

@Dao
interface ClipboardDao {
    @Query(
        "SELECT $LIST_COLUMNS FROM clipboard_items i " +
            "LEFT JOIN clipboard_apps a ON a.id = i.source_app_id " +
            "LEFT JOIN sync_items si ON si.sync_key = i.sync_key " +
            "ORDER BY i.is_pinned DESC, i.updated_at DESC, i.id DESC LIMIT :limit",
    )
    fun observeAll(limit: Int = 100): Flow<List<ClipboardListItem>>

    @RawQuery(
        observedEntities = [
            ClipboardItemEntity::class,
            ClipboardAppEntity::class,
            SyncItemEntity::class,
            SyncBlobEntity::class,
            SyncItemBlobEntity::class,
            SyncItemTargetEntity::class,
            SyncPeerEntity::class,
            SyncRemovedPeerEntity::class,
        ],
    )
    fun observeSearch(query: RoomRawQuery): Flow<List<ClipboardListItem>>

    @Query("SELECT * FROM clipboard_groups ORDER BY sort_order, id")
    fun observeGroups(): Flow<List<ClipboardGroupEntity>>

    @Query("SELECT * FROM clipboard_apps ORDER BY name, id")
    fun observeApps(): Flow<List<ClipboardAppEntity>>

    @Query("SELECT * FROM clipboard_items WHERE id = :id LIMIT 1")
    suspend fun get(id: String): ClipboardItemEntity?

    @Query("SELECT * FROM clipboard_items WHERE sync_key = :syncKey LIMIT 1")
    suspend fun getBySyncKey(syncKey: String): ClipboardItemEntity?

    @Query("SELECT * FROM clipboard_items ORDER BY updated_at DESC")
    suspend fun listAll(): List<ClipboardItemEntity>

    @Query("SELECT COUNT(*) FROM clipboard_items")
    suspend fun activeCount(): Int

    @Query("SELECT COALESCE(SUM(size_bytes), 0) FROM clipboard_items")
    suspend fun activeSizeBytes(): Long

    @Query("SELECT * FROM clipboard_apps WHERE id = :id LIMIT 1")
    suspend fun app(id: String): ClipboardAppEntity?

    @Upsert
    suspend fun upsertApp(app: ClipboardAppEntity)

    @Query("SELECT * FROM clipboard_groups WHERE id = :id LIMIT 1")
    suspend fun group(id: String): ClipboardGroupEntity?

    @Upsert
    suspend fun upsertGroup(group: ClipboardGroupEntity)

    @Query("DELETE FROM clipboard_groups WHERE id = :id")
    suspend fun deleteGroupById(id: String): Int

    @Query("SELECT * FROM clipboard_groups ORDER BY sort_order, id")
    suspend fun groups(): List<ClipboardGroupEntity>

    @Upsert
    suspend fun upsert(item: ClipboardItemEntity)

    @Query("DELETE FROM clipboard_items WHERE id = :id")
    suspend fun deleteById(id: String): Int

    @Query("DELETE FROM clipboard_items WHERE sync_key = :syncKey")
    suspend fun deleteBySyncKey(syncKey: String): Int

    @Query("DELETE FROM clipboard_items WHERE id IN (:ids)")
    suspend fun deleteByIds(ids: List<String>): Int

    @Query("UPDATE clipboard_items SET thumbnail_file = :relativeFile, width = :width, height = :height WHERE id = :id AND source_revision = :sourceRevision")
    suspend fun commitThumbnail(id: String, sourceRevision: String, relativeFile: String, width: Int, height: Int): Int

    @Query("UPDATE clipboard_items SET remote_file_state = :state WHERE sync_key = :syncKey")
    suspend fun updateRemoteFileState(syncKey: String, state: String?): Int

    @Query("SELECT COUNT(*) FROM clipboard_apps WHERE icon_hash = :iconHash")
    suspend fun countAppsUsingIcon(iconHash: String): Int

    @Query("UPDATE clipboard_items SET content = :content, file_types = COALESCE(:fileTypes, file_types), remote_file_state = NULL WHERE sync_key = :syncKey")
    suspend fun updateLocalContentReady(syncKey: String, content: String, fileTypes: String?): Int

    @Query("UPDATE clipboard_items SET use_count = use_count + 1 WHERE id = :id")
    suspend fun incrementUseCount(id: String): Int

    @Query("UPDATE clipboard_items SET use_count = use_count + 1, updated_at = :now WHERE id = :id")
    suspend fun incrementUseCountAndTime(id: String, now: String): Int

    @Query("SELECT * FROM clipboard_items WHERE is_favorite = 0 AND is_pinned = 0")
    suspend fun normalClearCandidates(): List<ClipboardItemEntity>

    @Query("SELECT * FROM clipboard_items WHERE is_favorite = 1 AND is_pinned = 0")
    suspend fun favoriteClearCandidates(): List<ClipboardItemEntity>

    @Query(
        """
        SELECT i.* FROM clipboard_items i
        LEFT JOIN sync_items si ON si.sync_key = i.sync_key
        WHERE i.is_pinned = 0 AND i.is_favorite = 0 AND i.updated_at < :cutoff
          AND (si.sync_key IS NULL OR si.prep_state = 'failed' OR i.updated_at < :graceCutoff OR EXISTS(
              SELECT 1 FROM sync_item_targets t WHERE t.sync_key = i.sync_key AND t.confirmed_content <> 'none'
          ))
        ORDER BY i.updated_at ASC LIMIT :limit
        """,
    )
    suspend fun evictionCandidates(cutoff: String, graceCutoff: String, limit: Int): List<ClipboardItemEntity>

    @Query(
        """
        SELECT i.* FROM clipboard_items i
        LEFT JOIN sync_items si ON si.sync_key = i.sync_key
        WHERE i.is_pinned = 0 AND i.is_favorite = 0
          AND (si.sync_key IS NULL OR si.prep_state = 'failed' OR i.updated_at < :graceCutoff OR EXISTS(
              SELECT 1 FROM sync_item_targets t WHERE t.sync_key = i.sync_key AND t.confirmed_content <> 'none'
          ))
        ORDER BY i.updated_at ASC LIMIT :limit
        """,
    )
    suspend fun quotaEvictionCandidates(graceCutoff: String, limit: Int): List<ClipboardItemEntity>
}

@Dao
interface SyncDao {
    // --- sync_state ---
    @Query("SELECT * FROM sync_state WHERE singleton_id = 1")
    suspend fun state(): SyncStateEntity?

    @Query("SELECT * FROM sync_state WHERE singleton_id = 1")
    fun observeState(): Flow<SyncStateEntity?>

    @Insert(onConflict = OnConflictStrategy.IGNORE)
    suspend fun initializeState(state: SyncStateEntity): Long

    @Query("UPDATE sync_state SET lamport_high_water = MAX(lamport_high_water, :value), updated_at = :now WHERE singleton_id = 1")
    suspend fun observeLamport(value: Long, now: String): Int

    @Query("UPDATE sync_state SET lamport_high_water = lamport_high_water + 1, updated_at = :now WHERE singleton_id = 1")
    suspend fun bumpLamport(now: String): Int

    @Query("UPDATE sync_state SET local_seq_high_water = local_seq_high_water + 1, updated_at = :now WHERE singleton_id = 1")
    suspend fun bumpLocalSeq(now: String): Int

    @Query("UPDATE sync_state SET space_id = :spaceId, space_name = :spaceName, key_epoch = :keyEpoch, space_reset_generation = 0, storage_generation = storage_generation + 1, updated_at = :now WHERE singleton_id = 1")
    suspend fun switchSpaceState(spaceId: String, spaceName: String, keyEpoch: Long, now: String): Int

    @Query("UPDATE sync_state SET space_name = :spaceName, updated_at = :now WHERE singleton_id = 1")
    suspend fun updateSpaceName(spaceName: String, now: String): Int

    @Query("UPDATE sync_state SET key_epoch = :toEpoch, storage_generation = storage_generation + 1, updated_at = :now WHERE singleton_id = 1 AND space_id = :spaceId AND key_epoch = :fromEpoch")
    suspend fun rotateKeyEpoch(spaceId: String, fromEpoch: Long, toEpoch: Long, now: String): Int

    @Query("UPDATE sync_state SET space_reset_generation = MAX(space_reset_generation, :gen), updated_at = :now WHERE singleton_id = 1")
    suspend fun setSpaceResetGeneration(gen: Long, now: String): Int

    // --- sync_peers & sync_removed_peers ---
    @Upsert
    suspend fun upsertPeer(peer: SyncPeerEntity)

    @Query("UPDATE sync_peers SET authenticated_epoch = :toEpoch WHERE authenticated_epoch = :fromEpoch")
    suspend fun rotatePeerEpochs(fromEpoch: Long, toEpoch: Long): Int

    @Query("UPDATE sync_peers SET lan_host = :host, lan_port = :port, last_seen_at = :now WHERE device_id = :deviceId")
    suspend fun refreshPeerRoute(deviceId: String, host: String, port: Int, now: String): Int

    @Query("UPDATE sync_peers SET device_name = :deviceName WHERE device_id = :deviceId AND device_name <> :deviceName")
    suspend fun updatePeerDeviceName(deviceId: String, deviceName: String): Int

    @Query("DELETE FROM sync_peers")
    suspend fun clearPeers()

    @Query(
        """
        SELECT p.* FROM sync_peers p
        LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
        WHERE r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms)
        ORDER BY p.device_name, p.device_id
        """,
    )
    suspend fun activePeers(): List<SyncPeerEntity>

    @Query(
        """
        SELECT p.* FROM sync_peers p
        LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
        WHERE r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms)
        ORDER BY p.device_name, p.device_id
        """,
    )
    fun observeActivePeers(): Flow<List<SyncPeerEntity>>

    @Query(
        """
        SELECT p.*, r.removed_at_ms, r.restored_at_ms FROM sync_peers p
        LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
        ORDER BY CASE WHEN r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms) THEN 0 ELSE 1 END,
                 p.device_name, p.device_id
        """,
    )
    fun observeAllPeersWithStatus(): Flow<List<PeerWithStatus>>

    @Query(
        """
        SELECT p.* FROM sync_peers p
        LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
        WHERE p.device_id = :deviceId
          AND (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
        LIMIT 1
        """,
    )
    suspend fun activePeer(deviceId: String): SyncPeerEntity?

    @Query("SELECT * FROM sync_peers WHERE device_id = :deviceId LIMIT 1")
    suspend fun peer(deviceId: String): SyncPeerEntity?

    @Upsert
    suspend fun upsertRemovedPeer(entry: SyncRemovedPeerEntity)

    @Query("SELECT * FROM sync_removed_peers WHERE device_id = :deviceId LIMIT 1")
    suspend fun removedPeer(deviceId: String): SyncRemovedPeerEntity?

    @Query("SELECT * FROM sync_removed_peers")
    suspend fun listRemovedPeers(): List<SyncRemovedPeerEntity>

    @Query("DELETE FROM sync_removed_peers")
    suspend fun clearRemovedPeers()

    @Query(
        """
        UPDATE sync_removed_peers
        SET restored_at_ms = MAX(COALESCE(restored_at_ms, 0), MAX(removed_at_ms + 1, :nowMs)), updated_at = :now
        WHERE device_id = :deviceId
        """,
    )
    suspend fun restoreRemovedPeer(deviceId: String, nowMs: Long, now: String): Int

    // --- sync_items ---
    @Upsert
    suspend fun upsertSyncItem(item: SyncItemEntity)

    @Query("SELECT * FROM sync_items WHERE sync_key = :syncKey LIMIT 1")
    suspend fun syncItem(syncKey: String): SyncItemEntity?

    @Query("SELECT * FROM sync_items WHERE item_key = :itemKey LIMIT 1")
    suspend fun syncItemByItemKey(itemKey: String): SyncItemEntity?

    @Query("SELECT * FROM sync_items WHERE is_present = 1")
    suspend fun listAllPresentSyncItems(): List<SyncItemEntity>

    @Query("DELETE FROM sync_items WHERE sync_key = :syncKey")
    suspend fun deleteSyncItem(syncKey: String): Int

    @Query("DELETE FROM sync_items WHERE is_present = 0")
    suspend fun deleteNonPresentSyncItems()

    @Query("DELETE FROM sync_items WHERE entity_kind = 'space'")
    suspend fun deleteSpaceSyncItems()

    @Query("SELECT * FROM sync_items WHERE prep_state = 'pending_state' ORDER BY local_seq ASC LIMIT :limit")
    suspend fun pendingStateItems(limit: Int = 64): List<SyncItemEntity>

    @Query(
        """
        SELECT si.* FROM sync_items si
        JOIN sync_item_payloads sp ON sp.sync_key = si.sync_key
        LEFT JOIN sync_item_targets t ON t.sync_key = si.sync_key AND t.target_id = :targetId
        WHERE si.prep_state = 'ready'
          AND sp.key_epoch = :keyEpoch
          AND (si.sync_eligible = 1 OR sp.sealed_deleted = 1)
          AND (:allowSensitive = 1 OR si.is_sensitive = 0 OR sp.sealed_deleted = 1)
          AND (t.pushed_local_seq IS NULL OR t.pushed_local_seq < si.local_seq)
          AND (t.next_retry_at IS NULL OR t.next_retry_at <= :now)
        ORDER BY si.history_backfill ASC, si.local_seq ASC
        LIMIT :limit
        """,
    )
    suspend fun itemsToPush(targetId: String, keyEpoch: Long, allowSensitive: Boolean, now: String, limit: Int = 100): List<SyncItemEntity>

    @Query(
        """
        SELECT si.* FROM sync_items si
        JOIN sync_item_payloads sp ON sp.sync_key = si.sync_key
        WHERE si.prep_state = 'ready'
          AND sp.key_epoch = :keyEpoch
          AND si.local_seq > :sinceSeq
          AND (:beforeSeq IS NULL OR si.local_seq < :beforeSeq)
          AND (si.sync_eligible = 1 OR sp.sealed_deleted = 1)
          AND (:allowSensitive = 1 OR si.is_sensitive = 0 OR sp.sealed_deleted = 1)
        ORDER BY si.local_seq DESC
        LIMIT :limit
        """,
    )
    suspend fun itemsForPeerPull(keyEpoch: Long, sinceSeq: Long, beforeSeq: Long?, allowSensitive: Boolean, limit: Int = 100): List<SyncItemEntity>

    @Query("SELECT * FROM sync_items WHERE is_present = 1 AND needs_blob_pull = 1 ORDER BY updated_at DESC LIMIT :limit")
    suspend fun itemsNeedingBlobPull(limit: Int = 32): List<SyncItemEntity>

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        JOIN sync_items si ON si.sync_key = b.sync_key
        WHERE si.entity_kind = 'item' AND si.is_present = 1
          AND si.prep_state = 'ready'
          AND si.sync_eligible = 1
          AND (:allowSensitive = 1 OR si.is_sensitive = 0)
          AND (b.optional = 1 OR si.cloud_blob_policy IN ('auto', 'requested'))
          AND (
            b.local_available = 1
            OR (si.local_state = 'external' AND b.is_zip = 0 AND b.local_path LIKE 'content://%')
          )
          AND sb.cloud_available = 0
        GROUP BY b.blob_id
        ORDER BY b.optional ASC, sb.plaintext_bytes ASC, si.local_seq DESC
        LIMIT :limit
        """,
    )
    suspend fun pendingHubBlobUploads(allowSensitive: Boolean, limit: Int = 32): List<SyncItemBlobDetail>

    @Query("UPDATE sync_items SET prep_state = 'pending_state', item_key = NULL, hub_rev = 0, prep_error = NULL, updated_at = :now")
    suspend fun markAllForReSeal(now: String)

    @Query("UPDATE sync_items SET hub_rev = 0")
    suspend fun resetAllHubRevs(): Int

    @Query(
        """
        UPDATE sync_items SET cloud_blob_policy = 'defer', updated_at = :now
        WHERE cloud_blob_policy IN ('auto', 'requested')
          AND sync_key IN (SELECT sync_key FROM sync_item_blobs WHERE blob_id = :blobId AND optional = 0)
        """,
    )
    suspend fun downgradeCloudEvictedBlob(blobId: String, now: String): Int

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        JOIN sync_items si ON si.sync_key = b.sync_key
        WHERE si.is_present = 1 AND b.optional = 1 AND b.local_available = 0
        GROUP BY b.blob_id
        ORDER BY sb.updated_at DESC
        LIMIT :limit
        """,
    )
    suspend fun pendingOptionalIconDownloads(limit: Int = 8): List<SyncItemBlobDetail>

    @Query("DELETE FROM sync_items")
    suspend fun clearSyncItems()

    // --- sync_item_payloads ---
    @Upsert
    suspend fun upsertPayload(payload: SyncItemPayloadEntity)

    @Query("SELECT * FROM sync_item_payloads WHERE sync_key = :syncKey LIMIT 1")
    suspend fun payload(syncKey: String): SyncItemPayloadEntity?

    @Query("DELETE FROM sync_item_payloads")
    suspend fun clearPayloads()

    // --- sync_blobs & sync_item_blobs ---
    @Upsert
    suspend fun upsertBlobMeta(blob: SyncBlobEntity)

    @Query("SELECT * FROM sync_blobs WHERE blob_id = :blobId LIMIT 1")
    suspend fun blobMeta(blobId: String): SyncBlobEntity?

    @Query("UPDATE sync_blobs SET cloud_available = :available, updated_at = :now WHERE blob_id = :blobId")
    suspend fun setBlobCloudAvailable(blobId: String, available: Boolean, now: String): Int

    @Query("UPDATE sync_blobs SET cloud_available = 0, updated_at = :now")
    suspend fun resetAllCloudBlobAvailability(now: String)

    @Query("DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id)")
    suspend fun pruneUnreferencedBlobs(): Int

    @Upsert
    suspend fun upsertItemBlob(blob: SyncItemBlobEntity)

    @Query("DELETE FROM sync_item_blobs WHERE sync_key = :syncKey")
    suspend fun deleteItemBlobs(syncKey: String): Int

    @Query("DELETE FROM sync_item_blobs")
    suspend fun clearAllItemBlobs()

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        """,
    )
    suspend fun listAllBlobs(): List<SyncItemBlobDetail>

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        WHERE b.sync_key = :syncKey
        ORDER BY b.optional ASC, b.blob_id ASC
        """,
    )
    suspend fun blobsForItem(syncKey: String): List<SyncItemBlobDetail>

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        WHERE b.blob_id = :blobId AND b.local_available = 1 AND b.local_path IS NOT NULL
        LIMIT 1
        """,
    )
    suspend fun findLocalBlob(blobId: String): SyncItemBlobDetail?

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        WHERE b.blob_id = :blobId
        """,
    )
    suspend fun blobsByBlobId(blobId: String): List<SyncItemBlobDetail>

    @Query(
        """
        SELECT b.sync_key, b.blob_id, b.role, b.optional,
               sb.plaintext_sha256, sb.chunk_hashes_json, sb.plaintext_bytes, sb.ciphertext_bytes,
               sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name, b.local_path,
               sb.cloud_available, b.local_available, b.updated_at
        FROM sync_item_blobs b
        JOIN sync_blobs sb ON sb.blob_id = b.blob_id
        WHERE b.sync_key = :syncKey AND b.blob_id = :blobId
        LIMIT 1
        """,
    )
    suspend fun blob(syncKey: String, blobId: String): SyncItemBlobDetail?

    @Query("UPDATE sync_item_blobs SET local_available = 1, local_path = :localPath, updated_at = :now WHERE sync_key = :syncKey AND blob_id = :blobId")
    suspend fun setBlobLocalAvailable(syncKey: String, blobId: String, localPath: String, now: String): Int

    /** 绑定 SAF 外置文件/目录 URI：保持 local_available=0（绝不谎报可回传原始块），仅记录用户外部路径供打开与分享。 */
    @Query("UPDATE sync_item_blobs SET local_available = 0, local_path = :localPath, updated_at = :now WHERE sync_key = :syncKey AND blob_id = :blobId")
    suspend fun setBlobExternalUri(syncKey: String, blobId: String, localPath: String, now: String): Int

    @Query("UPDATE sync_item_blobs SET local_available = 1, local_path = :localPath, updated_at = :now WHERE blob_id = :blobId AND optional = 1")
    suspend fun setOptionalBlobLocalAvailable(blobId: String, localPath: String, now: String): Int

    @Query("UPDATE sync_item_blobs SET local_available = 0, local_path = NULL, updated_at = :now WHERE sync_key = :syncKey")
    suspend fun markItemBlobsLocalUnavailable(syncKey: String, now: String): Int

    // --- sync_item_targets ---
    @Upsert
    suspend fun upsertTarget(target: SyncItemTargetEntity)

    @Query("SELECT * FROM sync_item_targets WHERE sync_key = :syncKey AND target_id = :targetId LIMIT 1")
    suspend fun target(syncKey: String, targetId: String): SyncItemTargetEntity?

    @Query("SELECT * FROM sync_item_targets WHERE target_id LIKE 'peer:%'")
    fun observePeerTargets(): Flow<List<SyncItemTargetEntity>>

    @Query("SELECT EXISTS(SELECT 1 FROM sync_item_targets WHERE sync_key = :syncKey AND confirmed_content <> 'none')")
    suspend fun hasEverSynced(syncKey: String): Boolean

    @Query("SELECT EXISTS(SELECT 1 FROM sync_item_targets WHERE sync_key = :syncKey AND target_id <> :excludeTargetId AND confirmed_content = 'complete')")
    suspend fun hasOtherCompleteSource(syncKey: String, excludeTargetId: String): Boolean

    @Query("SELECT target_id FROM sync_item_targets WHERE sync_key = :syncKey AND confirmed_content = 'complete'")
    suspend fun completeTargetIds(syncKey: String): List<String>

    @Query("DELETE FROM sync_item_targets WHERE target_id = :targetId")
    suspend fun clearTargetsFor(targetId: String)

    @Query("DELETE FROM sync_item_targets")
    suspend fun clearAllTargets()

    @Query("SELECT * FROM sync_item_targets WHERE target_id = :targetId AND pending_complete_ack = 1")
    suspend fun pendingCompleteAcks(targetId: String): List<SyncItemTargetEntity>

    @Query(
        """
        INSERT INTO sync_item_targets(sync_key, target_id, confirmed_content, pushed_local_seq, remote_seq, pending_complete_ack, last_error, attempts, next_retry_at, updated_at)
        SELECT si.sync_key, 'hub', 'none', si.local_seq, 0, 0, NULL, 0, NULL, :now
        FROM sync_items si
        WHERE 1=1
        ON CONFLICT(sync_key, target_id) DO UPDATE SET
          confirmed_content = 'none',
          pushed_local_seq = excluded.pushed_local_seq,
          remote_seq = 0,
          pending_complete_ack = 0,
          last_error = NULL,
          attempts = 0,
          next_retry_at = NULL,
          updated_at = excluded.updated_at
        """,
    )
    suspend fun markAllHubTargetsReset(now: String)

    // --- sync_target_cursors ---
    @Upsert
    suspend fun upsertCursor(cursor: SyncTargetCursorEntity)

    @Query("SELECT * FROM sync_target_cursors WHERE target_id = :targetId LIMIT 1")
    suspend fun cursor(targetId: String): SyncTargetCursorEntity?

    @Query("DELETE FROM sync_target_cursors WHERE target_id = :targetId")
    suspend fun deleteCursor(targetId: String)

    @Query("DELETE FROM sync_target_cursors")
    suspend fun clearAllCursors()
}

@Database(
    entities = [
        ClipboardAppEntity::class,
        ClipboardGroupEntity::class,
        ClipboardItemEntity::class,
        SyncStateEntity::class,
        SyncPeerEntity::class,
        SyncItemEntity::class,
        SyncItemPayloadEntity::class,
        SyncBlobEntity::class,
        SyncItemBlobEntity::class,
        SyncItemTargetEntity::class,
        SyncTargetCursorEntity::class,
        SyncRemovedPeerEntity::class,
    ],
    version = 7,
    exportSchema = false,
)
abstract class PurePasteDatabase : RoomDatabase() {
    abstract fun clipboardDao(): ClipboardDao
    abstract fun syncDao(): SyncDao

    companion object {
        @Volatile private var instance: PurePasteDatabase? = null

        fun get(context: Context): PurePasteDatabase = instance ?: synchronized(this) {
            instance ?: Room.databaseBuilder(context.applicationContext, PurePasteDatabase::class.java, "purepaste.db")
                .setDriver(BundledSQLiteDriver())
                .setQueryCoroutineContext(Dispatchers.IO)
                .setJournalMode(JournalMode.WRITE_AHEAD_LOGGING)
                .addMigrations(
                    AuthoritativeSchemaV3.migration1To7,
                    AuthoritativeSchemaV3.migration2To7,
                    AuthoritativeSchemaV3.migration3To7,
                    AuthoritativeSchemaV3.migration4To7,
                    AuthoritativeSchemaV3.migration5To7,
                    AuthoritativeSchemaV3.migration6To7,
                )
                .addCallback(object : Callback() {
                    override fun onCreate(connection: SQLiteConnection) {
                        AuthoritativeSchemaV3.installFts(connection)
                    }

                    override fun onOpen(connection: SQLiteConnection) {
                        connection.execSQL("PRAGMA foreign_keys = ON")
                    }
                })
                .build()
                .also { instance = it }
        }
    }
}

suspend fun <R> RoomDatabase.inImmediateTransaction(block: suspend () -> R): R =
    useWriterConnection { transactor ->
        transactor.immediateTransaction { block() }
    }

private object AuthoritativeSchemaV3 {
    val migration1To7 = object : Migration(1, 7) { override fun migrate(connection: SQLiteConnection) = migrateLegacyToV7(connection) }
    val migration2To7 = object : Migration(2, 7) { override fun migrate(connection: SQLiteConnection) = migrateLegacyToV7(connection) }
    val migration3To7 = object : Migration(3, 7) { override fun migrate(connection: SQLiteConnection) = migrateLegacyToV7(connection) }
    val migration4To7 = object : Migration(4, 7) { override fun migrate(connection: SQLiteConnection) = migrateLegacyToV7(connection) }
    val migration5To7 = object : Migration(5, 7) {
        override fun migrate(connection: SQLiteConnection) {
            connection.execSQL("ALTER TABLE sync_items ADD COLUMN sync_eligible INTEGER NOT NULL DEFAULT 1")
            connection.execSQL("UPDATE sync_items SET sync_eligible = 0 WHERE is_sensitive = 1")
            migrateV6ToV7(connection)
        }
    }
    val migration6To7 = object : Migration(6, 7) {
        override fun migrate(connection: SQLiteConnection) = migrateV6ToV7(connection)
    }

    /** v6 → v7 无损范式化升级：7 张同步事实表、4 态 prep_state 双向 CHECK、清理 6 个冗余/死列、抹平残留 'downloading'。 */
    private fun migrateV6ToV7(connection: SQLiteConnection) {
        connection.execSQL("PRAGMA foreign_keys = OFF")
        connection.execSQL("PRAGMA legacy_alter_table = ON")
        try {
            connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai")
            connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au")
            connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad")
            connection.execSQL("DROP TABLE IF EXISTS clipboard_items_fts")

            // 1. 重建 clipboard_items：删 blob_id，将残留 'downloading' 归 'available'
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_sync_key")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_is_pinned_updated_at_id")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_is_pinned_created_at_id")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_is_pinned_use_count_id")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_kind_is_favorite")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_group_id")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_source_app_id")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_content_hash")
            connection.execSQL("DROP INDEX IF EXISTS index_clipboard_items_blob_id")
            connection.execSQL("ALTER TABLE clipboard_items RENAME TO clipboard_items_old_v6")
            connection.execSQL(
                """
                CREATE TABLE clipboard_items (
                    id TEXT NOT NULL PRIMARY KEY,
                    sync_key TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    sub_kind TEXT,
                    group_id TEXT,
                    source_app_id TEXT,
                    source_revision TEXT NOT NULL,
                    content_device_id TEXT NOT NULL,
                    content_device_name TEXT NOT NULL,
                    updated_by_device_id TEXT NOT NULL,
                    content TEXT NOT NULL,
                    rich_content TEXT,
                    content_hash TEXT NOT NULL,
                    perceptual_hash TEXT,
                    summary TEXT,
                    text_char_count INTEGER NOT NULL DEFAULT 0,
                    search_text TEXT,
                    file_types TEXT,
                    size_bytes INTEGER NOT NULL DEFAULT 0,
                    width INTEGER,
                    height INTEGER,
                    thumbnail_file TEXT,
                    use_count INTEGER NOT NULL DEFAULT 0,
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    is_sensitive INTEGER NOT NULL DEFAULT 0,
                    note TEXT,
                    remote_file_state TEXT CHECK (remote_file_state IS NULL OR remote_file_state IN ('available', 'failed')),
                    platform TEXT NOT NULL DEFAULT 'android',
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    meta_updated_at TEXT NOT NULL,
                    FOREIGN KEY(source_app_id) REFERENCES clipboard_apps(id) ON DELETE SET NULL
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                INSERT INTO clipboard_items(
                    id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                    content_device_id, content_device_name, updated_by_device_id,
                    content, rich_content, content_hash, perceptual_hash, summary,
                    text_char_count, search_text, file_types, size_bytes, width, height,
                    thumbnail_file, use_count, is_favorite, is_pinned, is_sensitive, note,
                    remote_file_state, platform, created_at, updated_at, meta_updated_at
                )
                SELECT
                    id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                    content_device_id, content_device_name, updated_by_device_id,
                    content, rich_content, content_hash, perceptual_hash, summary,
                    text_char_count, search_text, file_types, size_bytes, width, height,
                    thumbnail_file, use_count, is_favorite, is_pinned, is_sensitive, note,
                    CASE WHEN remote_file_state = 'downloading' THEN 'available' ELSE remote_file_state END,
                    platform, created_at, updated_at, meta_updated_at
                FROM clipboard_items_old_v6
                """.trimIndent(),
            )
            connection.execSQL("DROP TABLE clipboard_items_old_v6")
            connection.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS index_clipboard_items_sync_key ON clipboard_items(sync_key)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_is_pinned_updated_at_id ON clipboard_items(is_pinned, updated_at, id)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_is_pinned_created_at_id ON clipboard_items(is_pinned, created_at, id)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_is_pinned_use_count_id ON clipboard_items(is_pinned, use_count, id)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_kind_is_favorite ON clipboard_items(kind, is_favorite)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_group_id ON clipboard_items(group_id)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_source_app_id ON clipboard_items(source_app_id)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_content_hash ON clipboard_items(content_hash)")

            // 2. 重建 sync_items：4 态 prep_state CHECK、合并 manual_share 至 sync_eligible、删除 needs_apply
            connection.execSQL("DROP INDEX IF EXISTS index_sync_items_item_key")
            connection.execSQL("DROP INDEX IF EXISTS index_sync_items_prep_state_history_backfill_local_seq")
            connection.execSQL("DROP INDEX IF EXISTS index_sync_items_entity_kind_item_id")
            connection.execSQL("DROP INDEX IF EXISTS index_sync_items_prep_state_needs_apply_needs_blob_pull")
            connection.execSQL("ALTER TABLE sync_items RENAME TO sync_items_old_v6")
            connection.execSQL(
                """
                CREATE TABLE sync_items (
                    sync_key TEXT NOT NULL PRIMARY KEY,
                    entity_kind TEXT NOT NULL,
                    item_id TEXT,
                    item_key TEXT,
                    origin TEXT NOT NULL,
                    is_present INTEGER NOT NULL,
                    is_sensitive INTEGER NOT NULL,
                    sync_eligible INTEGER NOT NULL DEFAULT 1,
                    is_protected INTEGER NOT NULL,
                    content_ver_seq INTEGER NOT NULL,
                    content_ver_device TEXT NOT NULL,
                    presence_ver_seq INTEGER NOT NULL,
                    presence_ver_device TEXT NOT NULL,
                    favorite_ver_seq INTEGER NOT NULL,
                    favorite_ver_device TEXT NOT NULL,
                    pinned_ver_seq INTEGER NOT NULL,
                    pinned_ver_device TEXT NOT NULL,
                    note_ver_seq INTEGER NOT NULL,
                    note_ver_device TEXT NOT NULL,
                    group_ref_ver_seq INTEGER NOT NULL,
                    group_ref_ver_device TEXT NOT NULL,
                    sensitive_ver_seq INTEGER NOT NULL,
                    sensitive_ver_device TEXT NOT NULL,
                    local_seq INTEGER NOT NULL,
                    hub_rev INTEGER NOT NULL,
                    payload_updated_at_ms INTEGER NOT NULL,
                    prep_state TEXT NOT NULL CHECK (prep_state IN ('pending_content', 'pending_state', 'ready', 'failed')),
                    prep_error TEXT,
                    history_backfill INTEGER NOT NULL,
                    cloud_blob_policy TEXT NOT NULL,
                    local_state TEXT NOT NULL,
                    needs_blob_pull INTEGER NOT NULL,
                    updated_at TEXT NOT NULL,
                    CHECK ((prep_state = 'failed' AND prep_error IS NOT NULL AND length(prep_error) > 0) OR (prep_state <> 'failed' AND prep_error IS NULL))
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                INSERT INTO sync_items(
                    sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, sync_eligible, is_protected,
                    content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                    favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                    note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                    sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
                    prep_state, prep_error, history_backfill, cloud_blob_policy, local_state, needs_blob_pull, updated_at
                )
                SELECT
                    sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive,
                    CASE WHEN sync_eligible = 1 OR manual_share = 1 THEN 1 ELSE 0 END,
                    is_protected,
                    content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                    favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                    note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                    sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
                    CASE WHEN prep_error IS NOT NULL AND length(prep_error) > 0 THEN 'failed' ELSE prep_state END,
                    CASE WHEN prep_error IS NOT NULL AND length(prep_error) > 0 THEN prep_error ELSE NULL END,
                    CASE WHEN entity_kind = 'group' THEN 0 ELSE history_backfill END,
                    cloud_blob_policy, local_state, needs_blob_pull, updated_at
                FROM sync_items_old_v6
                """.trimIndent(),
            )
            connection.execSQL("DROP TABLE sync_items_old_v6")
            connection.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS index_sync_items_item_key ON sync_items(item_key)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_items_prep_state_history_backfill_local_seq ON sync_items(prep_state, history_backfill, local_seq)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_items_entity_kind_item_id ON sync_items(entity_kind, item_id)")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_items_is_present_needs_blob_pull_updated_at ON sync_items(is_present, needs_blob_pull, updated_at)")

            // 3. 拆分 sync_item_blobs → sync_blobs + 瘦身 sync_item_blobs
            connection.execSQL("DROP INDEX IF EXISTS index_sync_item_blobs_blob_id")
            connection.execSQL("ALTER TABLE sync_item_blobs RENAME TO sync_item_blobs_old_v6")
            connection.execSQL(
                """
                CREATE TABLE sync_blobs (
                    blob_id TEXT NOT NULL PRIMARY KEY,
                    plaintext_sha256 TEXT NOT NULL,
                    chunk_hashes_json TEXT NOT NULL,
                    plaintext_bytes INTEGER NOT NULL,
                    ciphertext_bytes INTEGER NOT NULL,
                    chunk_size INTEGER NOT NULL,
                    chunk_count INTEGER NOT NULL,
                    cloud_available INTEGER NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                INSERT OR IGNORE INTO sync_blobs(
                    blob_id, plaintext_sha256, chunk_hashes_json, plaintext_bytes, ciphertext_bytes,
                    chunk_size, chunk_count, cloud_available, updated_at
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
                FROM sync_item_blobs_old_v6
                GROUP BY blob_id
                """.trimIndent(),
            )
            connection.execSQL(
                """
                CREATE TABLE sync_item_blobs (
                    sync_key TEXT NOT NULL,
                    blob_id TEXT NOT NULL,
                    role TEXT NOT NULL,
                    optional INTEGER NOT NULL,
                    is_zip INTEGER NOT NULL,
                    file_name TEXT,
                    local_path TEXT,
                    local_available INTEGER NOT NULL,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY(sync_key, blob_id),
                    FOREIGN KEY(sync_key) REFERENCES sync_items(sync_key) ON DELETE CASCADE,
                    FOREIGN KEY(blob_id) REFERENCES sync_blobs(blob_id) ON DELETE NO ACTION
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                INSERT OR IGNORE INTO sync_item_blobs(
                    sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at
                )
                SELECT
                    sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at
                FROM sync_item_blobs_old_v6
                """.trimIndent(),
            )
            connection.execSQL("DROP TABLE sync_item_blobs_old_v6")
            connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_item_blobs_blob_id ON sync_item_blobs(blob_id)")

            // 4. 瘦身 sync_target_cursors：删除死列 realtime_push_cursor / backfill_push_cursor
            connection.execSQL("ALTER TABLE sync_target_cursors RENAME TO sync_target_cursors_old_v6")
            connection.execSQL(
                """
                CREATE TABLE sync_target_cursors (
                    target_id TEXT NOT NULL PRIMARY KEY,
                    synced_seq INTEGER NOT NULL,
                    window_high INTEGER NOT NULL,
                    catchup_before INTEGER,
                    updated_at TEXT NOT NULL
                )
                """.trimIndent(),
            )
            connection.execSQL(
                """
                INSERT OR IGNORE INTO sync_target_cursors(target_id, synced_seq, window_high, catchup_before, updated_at)
                SELECT target_id, synced_seq, window_high, catchup_before, updated_at
                FROM sync_target_cursors_old_v6
                """.trimIndent(),
            )
            connection.execSQL("DROP TABLE sync_target_cursors_old_v6")

            installFts(connection)
        } finally {
            connection.execSQL("PRAGMA legacy_alter_table = OFF")
            connection.execSQL("PRAGMA foreign_keys = ON")
        }
    }

    fun installFts(connection: SQLiteConnection) {
        connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai")
        connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au")
        connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad")
        connection.execSQL("DROP TABLE IF EXISTS clipboard_items_fts")
        connection.execSQL("CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts USING fts5(sync_key UNINDEXED, search_text, note, tokenize='trigram')")
        connection.execSQL(
            """
            CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ai AFTER INSERT ON clipboard_items BEGIN
              INSERT INTO clipboard_items_fts(sync_key, search_text, note)
              VALUES (NEW.sync_key, COALESCE(NEW.search_text, ''), COALESCE(NEW.note, ''));
            END
            """.trimIndent(),
        )
        connection.execSQL(
            """
            CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_au AFTER UPDATE OF sync_key, search_text, note ON clipboard_items BEGIN
              DELETE FROM clipboard_items_fts WHERE sync_key = OLD.sync_key;
              INSERT INTO clipboard_items_fts(sync_key, search_text, note)
              VALUES (NEW.sync_key, COALESCE(NEW.search_text, ''), COALESCE(NEW.note, ''));
            END
            """.trimIndent(),
        )
        connection.execSQL(
            """
            CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ad AFTER DELETE ON clipboard_items BEGIN
              DELETE FROM clipboard_items_fts WHERE sync_key = OLD.sync_key;
            END
            """.trimIndent(),
        )
        connection.execSQL(
            """
            INSERT INTO clipboard_items_fts(sync_key, search_text, note)
            SELECT i.sync_key, COALESCE(i.search_text, ''), COALESCE(i.note, '')
            FROM clipboard_items i
            WHERE NOT EXISTS (SELECT 1 FROM clipboard_items_fts f WHERE f.sync_key = i.sync_key)
            """.trimIndent(),
        )
    }

    /** 无损迁移：100% 保留 clipboard_apps / clipboard_groups / clipboard_items，彻底移除旧 v2 表并重建 7 张 v3 同步表。 */
    private fun migrateLegacyToV7(connection: SQLiteConnection) {
        val now = ProtocolTime.now()
        connection.execSQL("PRAGMA foreign_keys = OFF")
        connection.execSQL("PRAGMA legacy_alter_table = ON")
        connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai")
        connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au")
        connection.execSQL("DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad")
        connection.execSQL("DROP TABLE IF EXISTS clipboard_items_fts")

        // 1. 清理旧 v2 同步表
        listOf(
            "sync_outbox_deliveries", "sync_outbox", "sync_inbound_receipts",
            "sync_item_peer_facts", "sync_item_facts", "sync_blob_transfers",
            "android_backfill_routes", "android_transfer_retries",
            "android_source_icon_tasks", "android_blob_routes",
            "android_content_resources", "android_hub_ack_retries",
        ).forEach { connection.execSQL("DROP TABLE IF EXISTS $it") }

        // 2. 重建 clipboard_groups（物理删除，去掉 deleted_at）
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS clipboard_groups_v5 (
                id TEXT NOT NULL PRIMARY KEY,
                name TEXT NOT NULL,
                icon TEXT NOT NULL,
                is_hidden INTEGER NOT NULL DEFAULT 0,
                sort_order INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            )
            """.trimIndent(),
        )
        runCatching {
            connection.execSQL(
                """
                INSERT OR IGNORE INTO clipboard_groups_v5(id, name, icon, is_hidden, sort_order, created_at, updated_at)
                SELECT id, name, icon, is_hidden, sort_order, created_at, updated_at
                FROM clipboard_groups WHERE deleted_at IS NULL
                """.trimIndent(),
            )
        }
        connection.execSQL("DROP TABLE IF EXISTS clipboard_groups")
        connection.execSQL("ALTER TABLE clipboard_groups_v5 RENAME TO clipboard_groups")

        // 3. 重建 clipboard_items（保留全部未删除历史，移除 deleted_at 与 group_id 强外键，规范化确定性 sync_key）
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS clipboard_items_v5 (
                id TEXT NOT NULL PRIMARY KEY,
                sync_key TEXT NOT NULL,
                kind TEXT NOT NULL,
                sub_kind TEXT,
                group_id TEXT,
                source_app_id TEXT,
                source_revision TEXT NOT NULL,
                content_device_id TEXT NOT NULL,
                content_device_name TEXT NOT NULL,
                updated_by_device_id TEXT NOT NULL,
                content TEXT NOT NULL,
                rich_content TEXT,
                content_hash TEXT NOT NULL,
                perceptual_hash TEXT,
                summary TEXT,
                text_char_count INTEGER NOT NULL DEFAULT 0,
                search_text TEXT,
                file_types TEXT,
                size_bytes INTEGER NOT NULL DEFAULT 0,
                width INTEGER,
                height INTEGER,
                thumbnail_file TEXT,
                use_count INTEGER NOT NULL DEFAULT 0,
                is_favorite INTEGER NOT NULL DEFAULT 0,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                is_sensitive INTEGER NOT NULL DEFAULT 0,
                note TEXT,
                remote_file_state TEXT CHECK (remote_file_state IS NULL OR remote_file_state IN ('available', 'failed')),
                platform TEXT NOT NULL DEFAULT 'android',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                meta_updated_at TEXT NOT NULL,
                FOREIGN KEY(source_app_id) REFERENCES clipboard_apps(id) ON DELETE SET NULL
            )
            """.trimIndent(),
        )
        runCatching {
            connection.execSQL(
                """
                INSERT OR IGNORE INTO clipboard_items_v5(
                    id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                    content_device_id, content_device_name, updated_by_device_id,
                    content, rich_content, content_hash, perceptual_hash, summary,
                    text_char_count, search_text, file_types, size_bytes, width, height,
                    thumbnail_file, use_count, is_favorite, is_pinned, is_sensitive, note,
                    remote_file_state, platform, created_at, updated_at, meta_updated_at
                )
                SELECT
                    id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                    content_device_id, content_device_name, updated_by_device_id,
                    content, rich_content, content_hash, perceptual_hash, summary,
                    COALESCE(text_char_count, 0), search_text, file_types, COALESCE(size_bytes, 0), width, height,
                    thumbnail_file, COALESCE(use_count, 0), is_favorite, is_pinned, is_sensitive, note,
                    CASE WHEN remote_file_state = 'downloading' THEN 'available' ELSE remote_file_state END,
                    platform, created_at, updated_at, meta_updated_at
                FROM clipboard_items WHERE deleted_at IS NULL
                """.trimIndent(),
            )
        }
        connection.execSQL("DROP TABLE IF EXISTS clipboard_items")
        connection.execSQL("ALTER TABLE clipboard_items_v5 RENAME TO clipboard_items")
        connection.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS index_clipboard_items_sync_key ON clipboard_items(sync_key)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_is_pinned_updated_at_id ON clipboard_items(is_pinned, updated_at, id)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_is_pinned_created_at_id ON clipboard_items(is_pinned, created_at, id)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_is_pinned_use_count_id ON clipboard_items(is_pinned, use_count, id)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_kind_is_favorite ON clipboard_items(kind, is_favorite)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_group_id ON clipboard_items(group_id)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_source_app_id ON clipboard_items(source_app_id)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_clipboard_items_content_hash ON clipboard_items(content_hash)")

        // 4. 重建 sync_state（保留 space_id/space_name/key_epoch 与高水位）
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_state_v5 (
                singleton_id INTEGER NOT NULL PRIMARY KEY,
                space_id TEXT NOT NULL,
                space_name TEXT NOT NULL,
                key_epoch INTEGER NOT NULL,
                lamport_high_water INTEGER NOT NULL,
                local_seq_high_water INTEGER NOT NULL,
                space_reset_generation INTEGER NOT NULL,
                storage_generation INTEGER NOT NULL,
                updated_at TEXT NOT NULL
            )
            """.trimIndent(),
        )
        runCatching {
            connection.execSQL(
                """
                INSERT OR REPLACE INTO sync_state_v5(
                    singleton_id, space_id, space_name, key_epoch,
                    lamport_high_water, local_seq_high_water, space_reset_generation, storage_generation, updated_at
                )
                SELECT 1, space_id, space_name, key_epoch,
                       MAX(sender_seq_high_water, hub_observed_latest_seq), 0, 0, storage_generation + 1, '$now'
                FROM sync_state WHERE singleton_id = 1
                """.trimIndent(),
            )
        }
        connection.execSQL("DROP TABLE IF EXISTS sync_state")
        connection.execSQL("ALTER TABLE sync_state_v5 RENAME TO sync_state")

        // 5. 重建 sync_peers 与 sync_removed_peers
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_removed_peers (
                device_id TEXT NOT NULL PRIMARY KEY,
                tls_spki_sha256 TEXT,
                removed_at_ms INTEGER NOT NULL,
                restored_at_ms INTEGER,
                updated_at TEXT NOT NULL
            )
            """.trimIndent(),
        )
        runCatching {
            val nowMs = System.currentTimeMillis()
            connection.execSQL(
                """
                INSERT OR IGNORE INTO sync_removed_peers(device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at)
                SELECT device_id, tls_spki_sha256, $nowMs, NULL, '$now'
                FROM sync_peers WHERE revoked_at IS NOT NULL
                """.trimIndent(),
            )
        }
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_peers_v5 (
                device_id TEXT NOT NULL PRIMARY KEY,
                device_name TEXT NOT NULL,
                platform TEXT NOT NULL,
                tls_spki_sha256 TEXT NOT NULL,
                authenticated_epoch INTEGER NOT NULL,
                lan_host TEXT,
                lan_port INTEGER,
                last_seen_at TEXT
            )
            """.trimIndent(),
        )
        runCatching {
            connection.execSQL(
                """
                INSERT OR IGNORE INTO sync_peers_v5(device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, lan_host, lan_port, last_seen_at)
                SELECT device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, lan_host, lan_port, last_seen_at
                FROM sync_peers
                """.trimIndent(),
            )
        }
        connection.execSQL("DROP TABLE IF EXISTS sync_peers")
        connection.execSQL("ALTER TABLE sync_peers_v5 RENAME TO sync_peers")

        // 6. 创建其余 6 张 v3 同步表（共 7 张）
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_items (
                sync_key TEXT NOT NULL PRIMARY KEY,
                entity_kind TEXT NOT NULL,
                item_id TEXT,
                item_key TEXT,
                origin TEXT NOT NULL,
                is_present INTEGER NOT NULL,
                is_sensitive INTEGER NOT NULL,
                sync_eligible INTEGER NOT NULL DEFAULT 1,
                is_protected INTEGER NOT NULL,
                content_ver_seq INTEGER NOT NULL,
                content_ver_device TEXT NOT NULL,
                presence_ver_seq INTEGER NOT NULL,
                presence_ver_device TEXT NOT NULL,
                favorite_ver_seq INTEGER NOT NULL,
                favorite_ver_device TEXT NOT NULL,
                pinned_ver_seq INTEGER NOT NULL,
                pinned_ver_device TEXT NOT NULL,
                note_ver_seq INTEGER NOT NULL,
                note_ver_device TEXT NOT NULL,
                group_ref_ver_seq INTEGER NOT NULL,
                group_ref_ver_device TEXT NOT NULL,
                sensitive_ver_seq INTEGER NOT NULL,
                sensitive_ver_device TEXT NOT NULL,
                local_seq INTEGER NOT NULL,
                hub_rev INTEGER NOT NULL,
                payload_updated_at_ms INTEGER NOT NULL,
                prep_state TEXT NOT NULL CHECK (prep_state IN ('pending_content', 'pending_state', 'ready', 'failed')),
                prep_error TEXT,
                history_backfill INTEGER NOT NULL,
                cloud_blob_policy TEXT NOT NULL,
                local_state TEXT NOT NULL,
                needs_blob_pull INTEGER NOT NULL,
                updated_at TEXT NOT NULL,
                CHECK ((prep_state = 'failed' AND prep_error IS NOT NULL AND length(prep_error) > 0) OR (prep_state <> 'failed' AND prep_error IS NULL))
            )
            """.trimIndent(),
        )
        connection.execSQL("CREATE UNIQUE INDEX IF NOT EXISTS index_sync_items_item_key ON sync_items(item_key)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_items_prep_state_history_backfill_local_seq ON sync_items(prep_state, history_backfill, local_seq)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_items_entity_kind_item_id ON sync_items(entity_kind, item_id)")
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_items_is_present_needs_blob_pull_updated_at ON sync_items(is_present, needs_blob_pull, updated_at)")

        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_item_payloads (
                sync_key TEXT NOT NULL PRIMARY KEY,
                key_epoch INTEGER NOT NULL,
                sealed_deleted INTEGER NOT NULL,
                sealed_protected INTEGER NOT NULL,
                envelope BLOB NOT NULL,
                envelope_sha256 TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                FOREIGN KEY(sync_key) REFERENCES sync_items(sync_key) ON DELETE CASCADE
            )
            """.trimIndent(),
        )
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_blobs (
                blob_id TEXT NOT NULL PRIMARY KEY,
                plaintext_sha256 TEXT NOT NULL,
                chunk_hashes_json TEXT NOT NULL,
                plaintext_bytes INTEGER NOT NULL,
                ciphertext_bytes INTEGER NOT NULL,
                chunk_size INTEGER NOT NULL,
                chunk_count INTEGER NOT NULL,
                cloud_available INTEGER NOT NULL,
                updated_at TEXT NOT NULL
            )
            """.trimIndent(),
        )
        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_item_blobs (
                sync_key TEXT NOT NULL,
                blob_id TEXT NOT NULL,
                role TEXT NOT NULL,
                optional INTEGER NOT NULL,
                is_zip INTEGER NOT NULL,
                file_name TEXT,
                local_path TEXT,
                local_available INTEGER NOT NULL,
                updated_at TEXT NOT NULL,
                PRIMARY KEY(sync_key, blob_id),
                FOREIGN KEY(sync_key) REFERENCES sync_items(sync_key) ON DELETE CASCADE,
                FOREIGN KEY(blob_id) REFERENCES sync_blobs(blob_id) ON DELETE NO ACTION
            )
            """.trimIndent(),
        )
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_item_blobs_blob_id ON sync_item_blobs(blob_id)")

        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_item_targets (
                sync_key TEXT NOT NULL,
                target_id TEXT NOT NULL,
                confirmed_content TEXT NOT NULL,
                pushed_local_seq INTEGER NOT NULL,
                remote_seq INTEGER NOT NULL,
                pending_complete_ack INTEGER NOT NULL,
                last_error TEXT,
                attempts INTEGER NOT NULL,
                next_retry_at TEXT,
                updated_at TEXT NOT NULL,
                PRIMARY KEY(sync_key, target_id),
                FOREIGN KEY(sync_key) REFERENCES sync_items(sync_key) ON DELETE CASCADE
            )
            """.trimIndent(),
        )
        connection.execSQL("CREATE INDEX IF NOT EXISTS index_sync_item_targets_target_id_pushed_local_seq ON sync_item_targets(target_id, pushed_local_seq)")

        connection.execSQL(
            """
            CREATE TABLE IF NOT EXISTS sync_target_cursors (
                target_id TEXT NOT NULL PRIMARY KEY,
                synced_seq INTEGER NOT NULL,
                window_high INTEGER NOT NULL,
                catchup_before INTEGER,
                updated_at TEXT NOT NULL
            )
            """.trimIndent(),
        )

        // 7. 为存量本地条目补种子 sync_items（标记 history_backfill=1 走低优队列，待启动后台补封）
        val nowMs = System.currentTimeMillis()
        connection.execSQL(
            """
            INSERT OR IGNORE INTO sync_items(
                sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, sync_eligible, is_protected,
                content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
                prep_state, prep_error, history_backfill, cloud_blob_policy, local_state,
                needs_blob_pull, updated_at
            )
            SELECT
                sync_key, 'item', id, NULL, 'local', 1, is_sensitive,
                CASE WHEN is_sensitive = 1 THEN 0 ELSE 1 END,
                CASE WHEN is_favorite = 1 OR is_pinned = 1 THEN 1 ELSE 0 END,
                1, content_device_id, 1, content_device_id,
                1, content_device_id, 1, content_device_id,
                1, content_device_id, 1, content_device_id,
                1, content_device_id, 0, 0, $nowMs,
                'pending_state', NULL, 1, 'auto', 'managed',
                0, '$now'
            FROM clipboard_items
            """.trimIndent(),
        )
        connection.execSQL(
            """
            INSERT OR IGNORE INTO sync_items(
                sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, sync_eligible, is_protected,
                content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
                prep_state, prep_error, history_backfill, cloud_blob_policy, local_state,
                needs_blob_pull, updated_at
            )
            SELECT
                id, 'group', id, NULL, 'local', 1, 0, 1, 1,
                1, 'legacy', 1, 'legacy',
                0, '', 0, '', 0, '', 0, '', 0, '',
                0, 0, $nowMs,
                'pending_state', NULL, 0, 'auto', 'managed',
                0, '$now'
            FROM clipboard_groups
            """.trimIndent(),
        )

        installFts(connection)
        connection.execSQL("PRAGMA legacy_alter_table = OFF")
        connection.execSQL("PRAGMA foreign_keys = ON")
    }
}
