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
import androidx.room.migration.Migration
import androidx.sqlite.SQLiteConnection
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow

internal const val LIST_COLUMNS = """
    i.id, i.sync_key, i.kind, i.sub_kind, i.group_id, i.source_revision,
    i.content_device_name, i.source_app_id, a.name AS source_app_name,
    i.summary, i.note, i.text_char_count, i.size_bytes, i.width, i.height,
    i.file_types, i.remote_file_state, i.use_count, i.created_at, i.updated_at,
    i.is_favorite, i.is_pinned, i.is_sensitive, i.thumbnail_file,
    a.icon_hash, a.accent_start, a.accent_end,
    EXISTS(
      SELECT 1 FROM sync_item_peer_facts pf
      JOIN sync_state ss ON ss.singleton_id = 1
      WHERE pf.space_id = ss.space_id AND pf.key_epoch = ss.key_epoch
        AND pf.sync_key = i.sync_key AND pf.lan_acked_sender_seq IS NOT NULL
    ) AS lan_acked,
    (
      SELECT f.hub_acked_seq FROM sync_item_facts f
      JOIN sync_state ss ON ss.singleton_id = 1
      WHERE f.space_id = ss.space_id AND f.key_epoch = ss.key_epoch AND f.sync_key = i.sync_key
    ) AS hub_acked_seq
"""

@Dao
interface ClipboardDao {
    @Query("SELECT $LIST_COLUMNS FROM clipboard_items i LEFT JOIN clipboard_apps a ON a.id = i.source_app_id WHERE i.deleted_at IS NULL ORDER BY i.is_pinned DESC, i.updated_at DESC, i.id DESC LIMIT :limit")
    fun observeAll(limit: Int = 100): Flow<List<ClipboardListItem>>

    @RawQuery(observedEntities = [ClipboardItemEntity::class, ClipboardAppEntity::class, SyncItemFactEntity::class, SyncItemPeerFactEntity::class, SyncStateEntity::class])
    fun observeSearch(query: RoomRawQuery): Flow<List<ClipboardListItem>>

    @Query("SELECT * FROM clipboard_groups WHERE deleted_at IS NULL ORDER BY sort_order,id")
    fun observeGroups(): Flow<List<ClipboardGroupEntity>>

    @Query("SELECT * FROM clipboard_apps ORDER BY name,id")
    fun observeApps(): Flow<List<ClipboardAppEntity>>

    @Query("SELECT * FROM clipboard_items WHERE id = :id LIMIT 1")
    suspend fun get(id: String): ClipboardItemEntity?

    @Query("SELECT COUNT(*) FROM clipboard_items WHERE deleted_at IS NULL")
    suspend fun activeCount(): Int

    @Query("SELECT COALESCE(SUM(COALESCE(size_bytes,0)),0) FROM clipboard_items WHERE deleted_at IS NULL")
    suspend fun activeSizeBytes(): Long

    @Query("SELECT * FROM clipboard_apps WHERE id=:id LIMIT 1")
    suspend fun app(id: String): ClipboardAppEntity?

    @Upsert
    suspend fun upsertApp(app: ClipboardAppEntity)

    @Query("SELECT * FROM clipboard_groups WHERE id=:id LIMIT 1")
    suspend fun group(id: String): ClipboardGroupEntity?

    @Upsert
    suspend fun upsertGroup(group: ClipboardGroupEntity)

    @Query("SELECT * FROM clipboard_groups WHERE deleted_at IS NULL ORDER BY sort_order,id")
    suspend fun groups(): List<ClipboardGroupEntity>

    @Upsert
    suspend fun upsert(item: ClipboardItemEntity)

    @Query("UPDATE clipboard_items SET is_favorite = CASE is_favorite WHEN 0 THEN 1 ELSE 0 END, updated_by_device_id = :deviceId, meta_updated_at = :now WHERE id = :id")
    suspend fun toggleFavorite(id: String, deviceId: String, now: String): Int

    @Query("UPDATE clipboard_items SET is_pinned = CASE is_pinned WHEN 0 THEN 1 ELSE 0 END, updated_by_device_id = :deviceId, meta_updated_at = :now WHERE id = :id")
    suspend fun togglePinned(id: String, deviceId: String, now: String): Int

    @Query("UPDATE clipboard_items SET deleted_at = :now, updated_by_device_id = :deviceId, meta_updated_at = :now WHERE id = :id AND deleted_at IS NULL")
    suspend fun softDelete(id: String, deviceId: String, now: String): Int

    @Query("UPDATE clipboard_items SET thumbnail_file = :relativeFile, width = :width, height = :height WHERE id = :id AND source_revision = :sourceRevision AND deleted_at IS NULL")
    suspend fun commitThumbnail(id: String, sourceRevision: String, relativeFile: String, width: Int, height: Int): Int

    @Query("UPDATE clipboard_items SET remote_file_state='available' WHERE sync_key=:syncKey AND blob_id=:blobId AND deleted_at IS NULL")
    suspend fun markBlobAvailable(syncKey: String, blobId: String): Int

    @Query("SELECT * FROM clipboard_items i WHERE i.deleted_at IS NULL AND i.is_pinned = 0 AND i.is_favorite = 0 AND i.updated_at < :cutoff AND NOT EXISTS (SELECT 1 FROM sync_outbox o JOIN sync_outbox_deliveries d ON d.outbox_id = o.id WHERE o.sync_key = i.sync_key AND d.state NOT IN ('acked','cancelled','permanent_failure')) AND NOT EXISTS (SELECT 1 FROM sync_blob_transfers b WHERE b.sync_key = i.sync_key AND (b.state IN ('pending','running','paused') OR b.quota_lease_id IS NOT NULL)) AND NOT EXISTS (SELECT 1 FROM android_content_resources r WHERE r.sync_key=i.sync_key AND r.state IN ('reserved','downloading')) ORDER BY i.updated_at ASC LIMIT :limit")
    suspend fun evictionCandidates(cutoff: String, limit: Int): List<ClipboardItemEntity>

    @Query("DELETE FROM clipboard_items WHERE id IN (:ids)")
    suspend fun deleteByIds(ids: List<String>): Int
}

@Dao
interface SyncDao {
    @Query("SELECT * FROM sync_state WHERE singleton_id = 1")
    suspend fun state(): SyncStateEntity?

    @Query("SELECT * FROM sync_state WHERE singleton_id = 1")
    fun observeState(): Flow<SyncStateEntity?>

    @Insert(onConflict = OnConflictStrategy.IGNORE)
    suspend fun initializeState(state: SyncStateEntity): Long

    @Query("UPDATE sync_state SET sender_seq_high_water = sender_seq_high_water + 1, updated_at = :now WHERE singleton_id = 1")
    suspend fun incrementSenderSeq(now: String): Int

    @Query("SELECT sender_seq_high_water FROM sync_state WHERE singleton_id = 1")
    suspend fun senderSeq(): Long

    @Query("UPDATE sync_state SET space_id=:spaceId, space_name=:spaceName, key_epoch=:keyEpoch, hub_observed_latest_seq=0, hub_applied_seq=0, hub_min_available_seq=0, storage_generation=storage_generation+1, updated_at=:now WHERE singleton_id=1")
    suspend fun switchSpaceState(spaceId: String, spaceName: String, keyEpoch: Long, now: String): Int

    @Query("UPDATE sync_state SET key_epoch=:toEpoch, storage_generation=storage_generation+1, updated_at=:now WHERE singleton_id=1 AND space_id=:spaceId AND key_epoch=:fromEpoch")
    suspend fun rotateKeyEpoch(spaceId: String, fromEpoch: Long, toEpoch: Long, now: String): Int

    @Query("UPDATE sync_peers SET authenticated_epoch=:toEpoch WHERE authenticated_epoch=:fromEpoch AND revoked_at IS NULL")
    suspend fun rotatePeerEpochs(fromEpoch: Long, toEpoch: Long): Int

    @Query("DELETE FROM sync_outbox WHERE space_id <> :spaceId")
    suspend fun deleteOtherSpaceOutbox(spaceId: String)

    @Query("DELETE FROM sync_peers")
    suspend fun clearPeers()

    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insertOutbox(outbox: SyncOutboxEntity): Long

    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insertDeliveries(deliveries: List<SyncOutboxDeliveryEntity>)

    @Query("""SELECT * FROM (
        SELECT d.outbox_id, d.target_scope, d.attempts, o.lane, o.envelope, o.event_id, o.sender_seq, o.sync_key, o.source_revision, 'outbox' AS queue_kind
        FROM sync_outbox_deliveries d JOIN sync_outbox o ON o.id=d.outbox_id
        WHERE d.state='pending' AND (d.next_retry_at IS NULL OR d.next_retry_at <= :now)
          AND NOT EXISTS (SELECT 1 FROM sync_blob_transfers b WHERE b.space_id=o.space_id AND b.key_epoch=o.key_epoch AND b.sync_key=o.sync_key AND b.direction='upload' AND NOT EXISTS (SELECT 1 FROM android_blob_routes br WHERE br.transfer_id=b.transfer_id AND br.target_scope=d.target_scope AND br.state='ready'))
        UNION ALL
        SELECT q.outbox_id, 'peer:' || q.peer_device_id AS target_scope, q.attempts, 'backfill' AS lane,
          o.envelope, o.event_id, o.sender_seq, o.sync_key, o.source_revision, 'backfill' AS queue_kind
        FROM android_backfill_routes q JOIN sync_outbox o ON o.id=q.outbox_id
        WHERE q.state='pending' AND (q.next_retry_at IS NULL OR q.next_retry_at <= :now)
          AND NOT EXISTS (SELECT 1 FROM sync_blob_transfers b WHERE b.space_id=o.space_id AND b.key_epoch=o.key_epoch AND b.sync_key=o.sync_key AND b.direction='upload' AND NOT EXISTS (SELECT 1 FROM android_blob_routes br WHERE br.transfer_id=b.transfer_id AND br.target_scope='peer:' || q.peer_device_id AND br.state='ready'))
      ) ORDER BY CASE lane WHEN 'realtime' THEN 0 WHEN 'meta' THEN 1 ELSE 2 END, sender_seq LIMIT :limit""")
    suspend fun pendingDeliveries(now: String, limit: Int): List<PendingDelivery>

    @Query("UPDATE sync_outbox_deliveries SET state='in_flight', attempts=attempts+1, last_attempt_at=:now, updated_at=:now WHERE outbox_id=:outboxId AND target_scope=:scope AND state='pending'")
    suspend fun markInFlight(outboxId: Long, scope: String, now: String): Int

    @Query("UPDATE sync_outbox_deliveries SET state='pending', next_retry_at=:retryAt, last_error=:error, acked_at=NULL, updated_at=:now WHERE outbox_id=:outboxId AND target_scope=:scope")
    suspend fun markRetry(outboxId: Long, scope: String, retryAt: String, error: String, now: String): Int

    @Query("UPDATE sync_outbox_deliveries SET state='acked', ack_reference=:reference, acked_at=:now, last_error=NULL, updated_at=:now WHERE outbox_id=:outboxId AND target_scope=:scope")
    suspend fun markAcked(outboxId: Long, scope: String, reference: String, now: String): Int

    @Query("SELECT * FROM sync_outbox_deliveries WHERE outbox_id=:outboxId AND target_scope=:scope LIMIT 1")
    suspend fun outboxDelivery(outboxId: Long, scope: String): SyncOutboxDeliveryEntity?

    @Query("UPDATE sync_outbox_deliveries SET state='pending', next_retry_at=NULL, last_error=COALESCE(last_error,'process_restart'), updated_at=:now WHERE state='in_flight'")
    suspend fun requeueInflight(now: String): Int

    @Query("UPDATE android_backfill_routes SET state='pending', next_retry_at=NULL, last_error=COALESCE(last_error,'process_restart'), updated_at=:now WHERE state='in_flight'")
    suspend fun requeueBackfillInflight(now: String): Int

    @Query("INSERT OR IGNORE INTO android_backfill_routes(outbox_id,peer_device_id,state,attempts,created_at,updated_at) SELECT o.id,:peerId,'pending',0,:now,:now FROM sync_outbox o WHERE o.space_id=:spaceId AND NOT EXISTS (SELECT 1 FROM sync_outbox_deliveries d WHERE d.outbox_id=o.id AND d.target_scope='peer:' || :peerId)")
    suspend fun addBackfillRoutes(spaceId: String, peerId: String, now: String)

    @Query("UPDATE android_backfill_routes SET state='in_flight', attempts=attempts+1, updated_at=:now WHERE outbox_id=:outboxId AND peer_device_id=:peerId AND state='pending'")
    suspend fun markBackfillInFlight(outboxId: Long, peerId: String, now: String): Int

    @Query("UPDATE android_backfill_routes SET state='pending',next_retry_at=:retryAt,last_error=:error,updated_at=:now WHERE outbox_id=:outboxId AND peer_device_id=:peerId")
    suspend fun markBackfillRetry(outboxId: Long, peerId: String, retryAt: String, error: String, now: String): Int

    @Query("UPDATE android_backfill_routes SET state='acked',next_retry_at=NULL,last_error=NULL,updated_at=:now WHERE outbox_id=:outboxId AND peer_device_id=:peerId")
    suspend fun markBackfillAcked(outboxId: Long, peerId: String, now: String): Int

    @Query("SELECT * FROM android_backfill_routes WHERE outbox_id=:outboxId AND peer_device_id=:peerId LIMIT 1")
    suspend fun backfillRoute(outboxId: Long, peerId: String): AndroidBackfillRouteEntity?

    @Query("SELECT * FROM sync_inbound_receipts WHERE space_id=:spaceId AND sender_device_id=:senderDeviceId AND sender_seq=:senderSeq")
    suspend fun receipt(spaceId: String, senderDeviceId: String, senderSeq: Long): SyncInboundReceiptEntity?

    @Insert(onConflict = OnConflictStrategy.ABORT)
    suspend fun insertReceipt(receipt: SyncInboundReceiptEntity)

    @Upsert suspend fun upsertItemFact(fact: SyncItemFactEntity)
    @Upsert suspend fun upsertPeerFact(fact: SyncItemPeerFactEntity)
    @Upsert suspend fun upsertPeer(peer: SyncPeerEntity)
    @Upsert suspend fun upsertTransfer(transfer: SyncBlobTransferEntity)
    @Upsert suspend fun upsertTransferRetry(retry: AndroidTransferRetryEntity)
    @Query("DELETE FROM android_transfer_retries WHERE transfer_id=:transferId") suspend fun clearTransferRetry(transferId: String): Int
    @Query("SELECT r.* FROM android_transfer_retries r JOIN sync_blob_transfers b ON b.transfer_id=r.transfer_id WHERE b.state='paused' AND r.next_retry_at<=:now ORDER BY r.next_retry_at")
    suspend fun dueTransferRetries(now: String): List<AndroidTransferRetryEntity>
    @Query("SELECT MIN(next_retry_at) FROM android_transfer_retries") suspend fun nextTransferRetryAt(): String?

    @Upsert suspend fun upsertIconTask(task: AndroidSourceIconTaskEntity)
    @Query("SELECT * FROM android_source_icon_tasks WHERE icon_hash=:hash LIMIT 1")
    suspend fun iconTask(hash: String): AndroidSourceIconTaskEntity?
    @Query("SELECT * FROM android_source_icon_tasks WHERE state='pending' AND (next_retry_at IS NULL OR next_retry_at<=:now) ORDER BY updated_at LIMIT :limit")
    suspend fun pendingIconTasks(now: String, limit: Int): List<AndroidSourceIconTaskEntity>
    @Query("SELECT MIN(next_retry_at) FROM android_source_icon_tasks WHERE state='pending'")
    suspend fun nextIconRetryAt(): String?
    @Query("UPDATE android_source_icon_tasks SET state='pending',next_retry_at=NULL,last_error=NULL,updated_at=:now WHERE local_file IS NOT NULL")
    suspend fun requeueLocalIcons(now: String): Int

    @Query("SELECT * FROM sync_blob_transfers WHERE state IN ('pending','running','paused') ORDER BY updated_at")
    suspend fun resumableTransfers(): List<SyncBlobTransferEntity>

    @Query("SELECT * FROM sync_blob_transfers ORDER BY updated_at DESC")
    fun observeTransfers(): Flow<List<SyncBlobTransferEntity>>

    @Query("SELECT COALESCE(SUM(CASE WHEN state='pending' THEN 1 ELSE 0 END),0) AS pending, COALESCE(SUM(CASE WHEN state='in_flight' THEN 1 ELSE 0 END),0) AS in_flight, COALESCE(SUM(CASE WHEN state='acked' THEN 1 ELSE 0 END),0) AS acked, COALESCE(SUM(CASE WHEN state='cancelled' THEN 1 ELSE 0 END),0) AS cancelled FROM android_backfill_routes")
    fun observeBackfillProgress(): Flow<BackfillProgress>

    @Query("UPDATE sync_blob_transfers SET state='failed',last_error='cancelled_by_user',updated_at=:now WHERE transfer_id=:transferId AND state IN ('pending','running','paused')")
    suspend fun cancelTransfer(transferId: String, now: String): Int

    @Query("UPDATE sync_blob_transfers SET state='pending',last_error=NULL,updated_at=:now WHERE transfer_id=:transferId AND state IN ('paused','failed')")
    suspend fun retryTransfer(transferId: String, now: String): Int

    @Query("DELETE FROM android_transfer_retries WHERE transfer_id=:transferId")
    suspend fun clearTransferRetryForUser(transferId: String): Int

    @Query("SELECT * FROM sync_blob_transfers WHERE space_id=:spaceId AND key_epoch=:keyEpoch AND sync_key=:syncKey ORDER BY updated_at DESC LIMIT 1")
    suspend fun latestTransfer(spaceId: String, keyEpoch: Long, syncKey: String): SyncBlobTransferEntity?

    @Query("SELECT * FROM sync_blob_transfers WHERE transfer_id=:transferId LIMIT 1")
    suspend fun transfer(transferId: String): SyncBlobTransferEntity?

    @Query("SELECT * FROM android_transfer_retries WHERE transfer_id=:transferId LIMIT 1")
    suspend fun transferRetry(transferId: String): AndroidTransferRetryEntity?

    @Upsert suspend fun upsertBlobRoutes(routes: List<AndroidBlobRouteEntity>)
    @Query("SELECT * FROM android_blob_routes WHERE state IN ('pending','paused') AND (next_retry_at IS NULL OR next_retry_at<=:now) ORDER BY updated_at LIMIT :limit")
    suspend fun pendingBlobRoutes(now: String, limit: Int = 32): List<AndroidBlobRouteEntity>
    @Query("SELECT * FROM android_blob_routes WHERE transfer_id=:transferId AND target_scope=:targetScope LIMIT 1")
    suspend fun blobRoute(transferId: String, targetScope: String): AndroidBlobRouteEntity?
    @Query("SELECT MIN(next_retry_at) FROM android_blob_routes WHERE state='paused'")
    suspend fun nextBlobRouteRetryAt(): String?
    @Query("SELECT COUNT(*) FROM android_blob_routes WHERE transfer_id=:transferId AND state<>'ready' AND state<>'cancelled'")
    suspend fun unreadyBlobRouteCount(transferId: String): Int
    @Query("INSERT OR IGNORE INTO android_blob_routes(transfer_id,target_scope,state,attempts,updated_at) SELECT transfer_id,'peer:' || :peerId,'pending',0,:now FROM sync_blob_transfers WHERE space_id=:spaceId AND direction='upload'")
    suspend fun addPeerBlobRoutes(spaceId: String, peerId: String, now: String)
    @Query("INSERT OR IGNORE INTO android_blob_routes(transfer_id,target_scope,state,attempts,updated_at) SELECT transfer_id,'hub','pending',0,:now FROM sync_blob_transfers WHERE space_id=:spaceId AND direction='upload'")
    suspend fun addHubBlobRoutes(spaceId: String, now: String)

    @Upsert suspend fun upsertContentResource(resource: AndroidContentResourceEntity)
    @Query("SELECT * FROM android_content_resources WHERE sync_key=:syncKey AND source_revision=:sourceRevision LIMIT 1")
    suspend fun contentResource(syncKey: String, sourceRevision: String): AndroidContentResourceEntity?
    @Query("SELECT * FROM android_content_resources WHERE sync_key=:syncKey")
    suspend fun contentResources(syncKey: String): List<AndroidContentResourceEntity>
    @Query("UPDATE android_content_resources SET snapshot_file=:path,state=:state,updated_at=:now WHERE resource_id=:resourceId")
    suspend fun publishContentResource(resourceId: String, path: String, state: String, now: String): Int
    @Query("DELETE FROM android_content_resources WHERE sync_key=:syncKey")
    suspend fun deleteContentResources(syncKey: String): Int
    @Query("DELETE FROM sync_blob_transfers WHERE sync_key=:syncKey AND state='completed'")
    suspend fun deleteCompletedTransfers(syncKey: String): Int

    @Upsert suspend fun upsertHubAckRetry(retry: AndroidHubAckRetryEntity)
    @Query("SELECT * FROM android_hub_ack_retries WHERE event_id=:eventId LIMIT 1")
    suspend fun hubAckRetry(eventId: String): AndroidHubAckRetryEntity?
    @Query("SELECT * FROM android_hub_ack_retries WHERE next_retry_at<=:now ORDER BY hub_seq LIMIT 1")
    suspend fun dueHubAckRetry(now: String): AndroidHubAckRetryEntity?
    @Query("SELECT MIN(next_retry_at) FROM android_hub_ack_retries")
    suspend fun nextHubAckRetryAt(): String?
    @Query("DELETE FROM android_hub_ack_retries WHERE event_id=:eventId")
    suspend fun deleteHubAckRetry(eventId: String): Int

    @Query("SELECT * FROM sync_peers WHERE revoked_at IS NULL")
    suspend fun activePeers(): List<SyncPeerEntity>

    @Query("SELECT * FROM sync_peers WHERE revoked_at IS NULL ORDER BY device_name,device_id")
    fun observeActivePeers(): Flow<List<SyncPeerEntity>>

    @Query("SELECT * FROM sync_peers WHERE device_id=:deviceId AND revoked_at IS NULL LIMIT 1")
    suspend fun activePeer(deviceId: String): SyncPeerEntity?

    @Query("UPDATE sync_peers SET revoked_at=:now WHERE device_id=:deviceId AND revoked_at IS NULL")
    suspend fun revokePeer(deviceId: String, now: String): Int

    @Query("SELECT * FROM sync_outbox WHERE id=:id LIMIT 1")
    suspend fun outbox(id: Long): SyncOutboxEntity?

    @Query("SELECT * FROM sync_outbox WHERE event_id=:eventId LIMIT 1")
    suspend fun outboxByEvent(eventId: String): SyncOutboxEntity?

    @Query("SELECT * FROM sync_outbox WHERE space_id=:spaceId AND key_epoch=:keyEpoch AND sender_seq>:after ORDER BY sender_seq LIMIT :limit")
    suspend fun localBackfill(spaceId: String, keyEpoch: Long, after: Long, limit: Int): List<SyncOutboxEntity>

    @Query("SELECT MIN(sender_seq) FROM sync_outbox WHERE space_id=:spaceId AND key_epoch=:keyEpoch")
    suspend fun localMinimumRetainedSeq(spaceId: String, keyEpoch: Long): Long?

    @Query("SELECT quota_lease_id FROM android_content_resources UNION SELECT quota_lease_id FROM sync_blob_transfers WHERE quota_lease_id IS NOT NULL")
    suspend fun activeQuotaLeaseIds(): List<String>

    @Query("SELECT * FROM sync_item_facts WHERE space_id=:spaceId AND key_epoch=:keyEpoch AND sync_key=:syncKey LIMIT 1")
    suspend fun itemFact(spaceId: String, keyEpoch: Long, syncKey: String): SyncItemFactEntity?

    @Query("SELECT * FROM sync_item_peer_facts WHERE space_id=:spaceId AND key_epoch=:keyEpoch AND sync_key=:syncKey AND peer_device_id=:peerId LIMIT 1")
    suspend fun peerFact(spaceId: String, keyEpoch: Long, syncKey: String, peerId: String): SyncItemPeerFactEntity?

    @Query("UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,:latestSeq), hub_min_available_seq=MAX(hub_min_available_seq,:minSeq), updated_at=:now WHERE singleton_id=1")
    suspend fun observeHubBoundary(latestSeq: Long, minSeq: Long, now: String): Int

    @Query("UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,:seq), updated_at=:now WHERE singleton_id=1 AND :seq>=1")
    suspend fun observeHubEvent(seq: Long, now: String): Int

    @Query("UPDATE sync_state SET hub_applied_seq=:seq, updated_at=:now WHERE singleton_id=1 AND hub_applied_seq < :seq AND :seq <= hub_observed_latest_seq")
    suspend fun advanceHubApplied(seq: Long, now: String): Int

    @Query("UPDATE sync_state SET hub_observed_latest_seq=MAX(hub_observed_latest_seq,:latestSeq), hub_min_available_seq=MAX(hub_min_available_seq,:minSeq), hub_applied_seq=CASE WHEN hub_applied_seq<:minSeq THEN :minSeq ELSE hub_applied_seq END, updated_at=:now WHERE singleton_id=1 AND :minSeq>=0 AND :latestSeq>=:minSeq")
    suspend fun applyHubRetentionBoundary(latestSeq: Long, minSeq: Long, now: String): Int

    @Query("UPDATE sync_peers SET lan_host=:host, lan_port=:port, last_seen_at=:now WHERE device_id=:deviceId AND revoked_at IS NULL")
    suspend fun refreshPeerRoute(deviceId: String, host: String, port: Int, now: String): Int

}

@Database(
    entities = [ClipboardAppEntity::class, ClipboardGroupEntity::class, ClipboardItemEntity::class, SyncStateEntity::class, SyncPeerEntity::class, SyncOutboxEntity::class, SyncOutboxDeliveryEntity::class, SyncInboundReceiptEntity::class, SyncItemFactEntity::class, SyncItemPeerFactEntity::class, SyncBlobTransferEntity::class, AndroidBackfillRouteEntity::class, AndroidTransferRetryEntity::class, AndroidSourceIconTaskEntity::class, AndroidBlobRouteEntity::class, AndroidContentResourceEntity::class, AndroidHubAckRetryEntity::class],
    version = 4,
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
                .addMigrations(AuthoritativeSchema.migration1To2, AuthoritativeSchema.migration2To3, AuthoritativeSchema.migration3To4)
                .addCallback(object : Callback() {
                    override fun onCreate(connection: SQLiteConnection) {
                        AuthoritativeSchema.rebuildFresh(connection)
                    }

                    override fun onOpen(connection: SQLiteConnection) {
                        connection.execSQL("PRAGMA foreign_keys = ON")
                        AuthoritativeSchema.ftsStatements.forEach(connection::execSQL)
                    }
                })
                .build()
                .also { instance = it }
        }
    }
}

private object AuthoritativeSchema {
    private val timeCheck = "length(%s)=24 AND strftime('%Y-%m-%dT%H:%M:%fZ',%s) IS NOT NULL AND %s=strftime('%Y-%m-%dT%H:%M:%fZ',%s)"
    private fun tc(column: String) = timeCheck.format(column, column, column, column)
    val authoritativeStatements = listOf(
        """CREATE TABLE clipboard_apps(id TEXT NOT NULL PRIMARY KEY,name TEXT NOT NULL,icon_hash TEXT,accent_start TEXT,accent_end TEXT,platform TEXT NOT NULL CHECK(platform IN('macos','windows','android')),created_at TEXT NOT NULL CHECK(${tc("created_at")}),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}))""",
        """CREATE TABLE clipboard_groups(id TEXT NOT NULL PRIMARY KEY,name TEXT NOT NULL,icon TEXT NOT NULL,is_hidden INTEGER NOT NULL CHECK(is_hidden IN(0,1)),sort_order INTEGER NOT NULL,created_at TEXT NOT NULL CHECK(${tc("created_at")}),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),deleted_at TEXT CHECK(deleted_at IS NULL OR (${tc("deleted_at")})))""",
        """CREATE TABLE clipboard_items(id TEXT NOT NULL PRIMARY KEY,sync_key TEXT NOT NULL,kind TEXT NOT NULL CHECK(kind IN('text','image','files')),sub_kind TEXT,group_id TEXT,source_app_id TEXT,source_revision TEXT NOT NULL,content_device_id TEXT NOT NULL,content_device_name TEXT NOT NULL,updated_by_device_id TEXT NOT NULL,content TEXT NOT NULL,rich_content TEXT,content_hash TEXT NOT NULL,perceptual_hash TEXT,summary TEXT,text_char_count INTEGER,search_text TEXT,file_types TEXT,size_bytes INTEGER,width INTEGER,height INTEGER,thumbnail_file TEXT,use_count INTEGER NOT NULL CHECK(use_count>=0),is_favorite INTEGER NOT NULL CHECK(is_favorite IN(0,1)),is_pinned INTEGER NOT NULL CHECK(is_pinned IN(0,1)),is_sensitive INTEGER NOT NULL CHECK(is_sensitive IN(0,1)),note TEXT,blob_id TEXT,remote_file_state TEXT CHECK(remote_file_state IS NULL OR remote_file_state IN('available','downloading','failed')),platform TEXT NOT NULL CHECK(platform IN('macos','windows','android')),created_at TEXT NOT NULL CHECK(${tc("created_at")}),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),meta_updated_at TEXT NOT NULL CHECK(${tc("meta_updated_at")}),deleted_at TEXT CHECK(deleted_at IS NULL OR (${tc("deleted_at")})),CHECK((kind='text' AND sub_kind IN('html','rtf') AND rich_content IS NOT NULL AND length(rich_content)>0) OR ((kind<>'text' OR sub_kind IS NULL OR sub_kind NOT IN('html','rtf')) AND rich_content IS NULL)),FOREIGN KEY(group_id) REFERENCES clipboard_groups(id) ON DELETE SET NULL,FOREIGN KEY(source_app_id) REFERENCES clipboard_apps(id) ON DELETE SET NULL)""",
        """CREATE UNIQUE INDEX index_clipboard_items_sync_key ON clipboard_items(sync_key)""",
        """CREATE INDEX index_clipboard_items_deleted_at_is_pinned_updated_at_id ON clipboard_items(deleted_at,is_pinned,updated_at,id)""",
        """CREATE INDEX index_clipboard_items_deleted_at_is_pinned_created_at_id ON clipboard_items(deleted_at,is_pinned,created_at,id)""",
        """CREATE INDEX index_clipboard_items_deleted_at_is_pinned_use_count_id ON clipboard_items(deleted_at,is_pinned,use_count,id)""",
        """CREATE INDEX index_clipboard_items_deleted_at_kind_is_favorite ON clipboard_items(deleted_at,kind,is_favorite)""",
        """CREATE INDEX index_clipboard_items_deleted_at_group_id ON clipboard_items(deleted_at,group_id)""",
        """CREATE INDEX index_clipboard_items_group_id ON clipboard_items(group_id)""",
        """CREATE INDEX index_clipboard_items_source_app_id ON clipboard_items(source_app_id)""",
        """CREATE INDEX index_clipboard_items_content_hash ON clipboard_items(content_hash)""",
        """CREATE INDEX index_clipboard_items_blob_id ON clipboard_items(blob_id)""",
        """CREATE TABLE sync_state(singleton_id INTEGER NOT NULL PRIMARY KEY CHECK(singleton_id=1),space_id TEXT NOT NULL,space_name TEXT NOT NULL,key_epoch INTEGER NOT NULL CHECK(key_epoch>=0),sender_seq_high_water INTEGER NOT NULL CHECK(sender_seq_high_water>=0),hub_observed_latest_seq INTEGER NOT NULL CHECK(hub_observed_latest_seq>=0),hub_applied_seq INTEGER NOT NULL CHECK(hub_applied_seq>=0),hub_min_available_seq INTEGER NOT NULL CHECK(hub_min_available_seq>=0),storage_generation INTEGER NOT NULL CHECK(storage_generation>=1),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),CHECK((space_id='' AND key_epoch=0) OR(space_id<>'' AND key_epoch>=1)),CHECK(hub_applied_seq<=hub_observed_latest_seq))""",
        """CREATE TABLE sync_peers(device_id TEXT NOT NULL PRIMARY KEY,device_name TEXT NOT NULL,platform TEXT NOT NULL CHECK(platform IN('macos','windows','android')),tls_spki_sha256 TEXT NOT NULL,authenticated_epoch INTEGER NOT NULL CHECK(authenticated_epoch>=1),lan_host TEXT,lan_port INTEGER CHECK(lan_port IS NULL OR lan_port BETWEEN 1 AND 65535),last_seen_at TEXT CHECK(last_seen_at IS NULL OR (${tc("last_seen_at")})),last_lan_cursor INTEGER NOT NULL CHECK(last_lan_cursor>=0),revoked_at TEXT CHECK(revoked_at IS NULL OR (${tc("revoked_at")})))""",
        """CREATE TABLE sync_outbox(id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,event_id TEXT NOT NULL UNIQUE,space_id TEXT NOT NULL,key_epoch INTEGER NOT NULL CHECK(key_epoch>=1),sender_seq INTEGER NOT NULL UNIQUE CHECK(sender_seq>=1),sync_key TEXT NOT NULL,lane TEXT NOT NULL CHECK(lane IN('realtime','backfill','meta')),op_type TEXT NOT NULL CHECK(op_type IN('upsert_item','update_meta','delete_item','upsert_group','delete_group')),envelope BLOB NOT NULL,envelope_sha256 TEXT NOT NULL CHECK(length(envelope_sha256)=64),source_revision TEXT NOT NULL,created_at TEXT NOT NULL CHECK(${tc("created_at")}))""",
        """CREATE UNIQUE INDEX index_sync_outbox_event_id ON sync_outbox(event_id)""",
        """CREATE UNIQUE INDEX index_sync_outbox_sender_seq ON sync_outbox(sender_seq)""",
        """CREATE INDEX index_sync_outbox_space_id_sync_key_sender_seq ON sync_outbox(space_id,sync_key,sender_seq)""",
        """CREATE TABLE sync_outbox_deliveries(outbox_id INTEGER NOT NULL,target_scope TEXT NOT NULL CHECK(target_scope='hub' OR target_scope GLOB 'peer:*'),state TEXT NOT NULL CHECK(state IN('pending','in_flight','acked','permanent_failure','cancelled')),attempts INTEGER NOT NULL CHECK(attempts>=0),next_retry_at TEXT CHECK(next_retry_at IS NULL OR (${tc("next_retry_at")})),last_attempt_at TEXT CHECK(last_attempt_at IS NULL OR (${tc("last_attempt_at")})),ack_reference TEXT,acked_at TEXT CHECK(acked_at IS NULL OR (${tc("acked_at")})),last_error TEXT,created_at TEXT NOT NULL CHECK(${tc("created_at")}),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),PRIMARY KEY(outbox_id,target_scope),FOREIGN KEY(outbox_id) REFERENCES sync_outbox(id) ON DELETE CASCADE,CHECK((state='acked' AND acked_at IS NOT NULL) OR(state<>'acked' AND acked_at IS NULL)))""",
        """CREATE INDEX index_sync_outbox_deliveries_outbox_id ON sync_outbox_deliveries(outbox_id)""",
        """CREATE INDEX index_sync_outbox_deliveries_state_next_retry_at_outbox_id ON sync_outbox_deliveries(state,next_retry_at,outbox_id)""",
        """CREATE TABLE sync_inbound_receipts(space_id TEXT NOT NULL,sender_device_id TEXT NOT NULL,sender_seq INTEGER NOT NULL CHECK(sender_seq>=1),key_epoch INTEGER NOT NULL CHECK(key_epoch>=1),event_id TEXT NOT NULL,envelope_sha256 TEXT NOT NULL CHECK(length(envelope_sha256)=64),committed_at TEXT NOT NULL CHECK(${tc("committed_at")}),PRIMARY KEY(space_id,sender_device_id,sender_seq),UNIQUE(space_id,event_id))""",
        """CREATE UNIQUE INDEX index_sync_inbound_receipts_space_id_event_id ON sync_inbound_receipts(space_id,event_id)""",
        """CREATE TABLE sync_item_facts(space_id TEXT NOT NULL,key_epoch INTEGER NOT NULL CHECK(key_epoch>=1),sync_key TEXT NOT NULL,hub_acked_seq INTEGER CHECK(hub_acked_seq IS NULL OR hub_acked_seq>=0),blob_local_ready INTEGER NOT NULL CHECK(blob_local_ready IN(0,1)),blob_hub_ready INTEGER NOT NULL CHECK(blob_hub_ready IN(0,1)),last_error TEXT,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),PRIMARY KEY(space_id,key_epoch,sync_key))""",
        """CREATE TABLE sync_item_peer_facts(space_id TEXT NOT NULL,key_epoch INTEGER NOT NULL CHECK(key_epoch>=1),sync_key TEXT NOT NULL,peer_device_id TEXT NOT NULL,lan_acked_sender_seq INTEGER CHECK(lan_acked_sender_seq IS NULL OR lan_acked_sender_seq>=1),hub_applied_sender_seq INTEGER CHECK(hub_applied_sender_seq IS NULL OR hub_applied_sender_seq>=1),hub_applied_hub_seq INTEGER CHECK(hub_applied_hub_seq IS NULL OR hub_applied_hub_seq>=1),last_error TEXT,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),PRIMARY KEY(space_id,key_epoch,sync_key,peer_device_id),FOREIGN KEY(space_id,key_epoch,sync_key) REFERENCES sync_item_facts(space_id,key_epoch,sync_key) ON DELETE CASCADE,CHECK(lan_acked_sender_seq IS NOT NULL OR hub_applied_sender_seq IS NOT NULL),CHECK((hub_applied_sender_seq IS NULL)=(hub_applied_hub_seq IS NULL)))""",
        """CREATE INDEX index_sync_item_peer_facts_space_id_key_epoch_sync_key ON sync_item_peer_facts(space_id,key_epoch,sync_key)""",
        """CREATE TABLE sync_blob_transfers(transfer_id TEXT NOT NULL PRIMARY KEY,space_id TEXT NOT NULL,key_epoch INTEGER NOT NULL CHECK(key_epoch>=1),sync_key TEXT NOT NULL,blob_id TEXT NOT NULL,plaintext_sha256 TEXT NOT NULL,direction TEXT NOT NULL CHECK(direction IN('upload','download')),source_kind TEXT NOT NULL CHECK(source_kind IN('lan','hub')),snapshot_file TEXT,quota_lease_id TEXT,plaintext_bytes INTEGER NOT NULL CHECK(plaintext_bytes>=0),ciphertext_bytes INTEGER NOT NULL CHECK(ciphertext_bytes>=0),chunk_size INTEGER NOT NULL CHECK(chunk_size>0),chunk_count INTEGER NOT NULL CHECK(chunk_count>=0),verified_ranges TEXT NOT NULL,attempt_generation INTEGER NOT NULL CHECK(attempt_generation>=1),state TEXT NOT NULL CHECK(state IN('pending','running','paused','completed','failed')),last_error TEXT,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}))""",
        """CREATE INDEX index_sync_blob_transfers_space_id_key_epoch_sync_key_state ON sync_blob_transfers(space_id,key_epoch,sync_key,state)""",
        """CREATE INDEX index_sync_blob_transfers_space_id_key_epoch_blob_id_state ON sync_blob_transfers(space_id,key_epoch,blob_id,state)""",
        """CREATE TABLE android_backfill_routes(outbox_id INTEGER NOT NULL,peer_device_id TEXT NOT NULL,state TEXT NOT NULL CHECK(state IN('pending','in_flight','acked','cancelled')),attempts INTEGER NOT NULL CHECK(attempts>=0),next_retry_at TEXT CHECK(next_retry_at IS NULL OR (${tc("next_retry_at")})),last_error TEXT,created_at TEXT NOT NULL CHECK(${tc("created_at")}),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),PRIMARY KEY(outbox_id,peer_device_id),FOREIGN KEY(outbox_id) REFERENCES sync_outbox(id) ON DELETE CASCADE)""",
        """CREATE INDEX index_android_backfill_routes_outbox_id ON android_backfill_routes(outbox_id)""",
        """CREATE INDEX index_android_backfill_routes_state_next_retry_at_outbox_id ON android_backfill_routes(state,next_retry_at,outbox_id)""",
        """CREATE TABLE android_transfer_retries(transfer_id TEXT NOT NULL PRIMARY KEY,attempts INTEGER NOT NULL CHECK(attempts>=1),next_retry_at TEXT NOT NULL CHECK(${tc("next_retry_at")}),last_error TEXT NOT NULL,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),FOREIGN KEY(transfer_id) REFERENCES sync_blob_transfers(transfer_id) ON DELETE CASCADE)""",
        """CREATE INDEX index_android_transfer_retries_next_retry_at ON android_transfer_retries(next_retry_at)""",
        """CREATE TABLE android_source_icon_tasks(icon_hash TEXT NOT NULL PRIMARY KEY CHECK(length(icon_hash)=64),local_file TEXT,state TEXT NOT NULL CHECK(state IN('pending','completed','failed')),attempts INTEGER NOT NULL CHECK(attempts>=0),next_retry_at TEXT CHECK(next_retry_at IS NULL OR (${tc("next_retry_at")})),last_error TEXT,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}))""",
        """CREATE INDEX index_android_source_icon_tasks_state_next_retry_at_updated_at ON android_source_icon_tasks(state,next_retry_at,updated_at)""",
        """CREATE TABLE android_blob_routes(transfer_id TEXT NOT NULL,target_scope TEXT NOT NULL CHECK(target_scope='hub' OR target_scope GLOB 'peer:*'),state TEXT NOT NULL CHECK(state IN('pending','running','ready','paused','cancelled')),attempts INTEGER NOT NULL CHECK(attempts>=0),next_retry_at TEXT CHECK(next_retry_at IS NULL OR (${tc("next_retry_at")})),last_error TEXT,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}),PRIMARY KEY(transfer_id,target_scope),FOREIGN KEY(transfer_id) REFERENCES sync_blob_transfers(transfer_id) ON DELETE CASCADE)""",
        """CREATE INDEX index_android_blob_routes_transfer_id ON android_blob_routes(transfer_id)""",
        """CREATE INDEX index_android_blob_routes_state_next_retry_at_updated_at ON android_blob_routes(state,next_retry_at,updated_at)""",
        """CREATE TABLE android_content_resources(resource_id TEXT NOT NULL PRIMARY KEY,sync_key TEXT NOT NULL,source_revision TEXT NOT NULL,snapshot_file TEXT NOT NULL,is_zip INTEGER NOT NULL CHECK(is_zip IN(0,1)),quota_lease_id TEXT NOT NULL,reserved_bytes INTEGER NOT NULL CHECK(reserved_bytes>=0),ref_count INTEGER NOT NULL CHECK(ref_count>=1),state TEXT NOT NULL CHECK(state IN('reserved','ready','downloading','published')),updated_at TEXT NOT NULL CHECK(${tc("updated_at")}))""",
        """CREATE UNIQUE INDEX index_android_content_resources_sync_key_source_revision ON android_content_resources(sync_key,source_revision)""",
        """CREATE INDEX index_android_content_resources_quota_lease_id ON android_content_resources(quota_lease_id)""",
        """CREATE TABLE android_hub_ack_retries(event_id TEXT NOT NULL PRIMARY KEY,hub_seq INTEGER NOT NULL CHECK(hub_seq>=1),ack_json TEXT NOT NULL,sync_key TEXT NOT NULL,content_changed INTEGER NOT NULL CHECK(content_changed IN(0,1)),attempts INTEGER NOT NULL CHECK(attempts>=1),next_retry_at TEXT NOT NULL CHECK(${tc("next_retry_at")}),last_error TEXT NOT NULL,updated_at TEXT NOT NULL CHECK(${tc("updated_at")}))""",
        """CREATE INDEX index_android_hub_ack_retries_next_retry_at_hub_seq ON android_hub_ack_retries(next_retry_at,hub_seq)""",
    )

    fun rebuildFresh(connection: SQLiteConnection) {
        connection.execSQL("PRAGMA foreign_keys=OFF")
        listOf("clipboard_items_fts","android_hub_ack_retries","android_content_resources","android_blob_routes","android_source_icon_tasks","android_transfer_retries","android_backfill_routes","sync_blob_transfers","sync_item_peer_facts","sync_item_facts","sync_inbound_receipts","sync_outbox_deliveries","sync_outbox","sync_peers","sync_state","clipboard_items","clipboard_groups","clipboard_apps").forEach { connection.execSQL("DROP TABLE IF EXISTS $it") }
        authoritativeStatements.forEach(connection::execSQL)
        ftsStatements.forEach(connection::execSQL)
        connection.execSQL("PRAGMA foreign_keys=ON")
    }

    val migration1To2 = object : Migration(1, 2) {
        override fun migrate(connection: SQLiteConnection) {
            connection.execSQL("ALTER TABLE clipboard_items RENAME TO clipboard_items_v1")
            listOf(
                "index_clipboard_items_sync_key","index_clipboard_items_deleted_at_is_pinned_updated_at_id",
                "index_clipboard_items_deleted_at_is_pinned_created_at_id","index_clipboard_items_deleted_at_is_pinned_use_count_id",
                "index_clipboard_items_deleted_at_kind_is_favorite","index_clipboard_items_deleted_at_group_id",
                "index_clipboard_items_group_id","index_clipboard_items_source_app_id","index_clipboard_items_content_hash","index_clipboard_items_blob_id",
            ).forEach { connection.execSQL("DROP INDEX IF EXISTS $it") }
            authoritativeStatements.takeWhile { !it.startsWith("CREATE TABLE android_backfill_routes") }.forEach(connection::execSQL)
            connection.execSQL("""
                INSERT INTO clipboard_items(
                    id,sync_key,kind,sub_kind,group_id,source_app_id,source_revision,
                    content_device_id,content_device_name,updated_by_device_id,content,rich_content,
                    content_hash,perceptual_hash,summary,text_char_count,search_text,file_types,size_bytes,
                    width,height,thumbnail_file,use_count,is_favorite,is_pinned,is_sensitive,note,blob_id,
                    remote_file_state,platform,created_at,updated_at,meta_updated_at,deleted_at
                )
                SELECT id,sync_key,kind,sub_kind,NULL,NULL,
                    lower(substr(printf('%012x',updated_at),1,8)||'-'||substr(printf('%012x',updated_at),9,4)||'-7'||substr(hex(randomblob(2)),1,3)||'-a'||substr(hex(randomblob(2)),1,3)||'-'||substr(hex(randomblob(6)),1,12)),
                    content_device_id,content_device_name,updated_by_device_id,content,NULL,
                    content_hash,perceptual_hash,summary,text_char_count,content,NULL,size_bytes,
                    NULL,NULL,NULL,use_count,is_favorite,is_pinned,is_sensitive,note,blob_id,
                    NULL,platform,
                    strftime('%Y-%m-%dT%H:%M:%fZ',created_at/1000.0,'unixepoch'),
                    strftime('%Y-%m-%dT%H:%M:%fZ',updated_at/1000.0,'unixepoch'),
                    strftime('%Y-%m-%dT%H:%M:%fZ',meta_updated_at/1000.0,'unixepoch'),
                    CASE WHEN deleted_at IS NULL THEN NULL ELSE strftime('%Y-%m-%dT%H:%M:%fZ',deleted_at/1000.0,'unixepoch') END
                FROM clipboard_items_v1
            """.trimIndent())
            connection.execSQL("DROP TABLE clipboard_items_v1")
            ftsStatements.forEach(connection::execSQL)
        }
    }

    val migration2To3 = object : Migration(2, 3) {
        override fun migrate(connection: SQLiteConnection) {
            authoritativeStatements.dropWhile { !it.startsWith("CREATE TABLE android_backfill_routes") }
                .takeWhile { !it.startsWith("CREATE TABLE android_blob_routes") }.forEach(connection::execSQL)
        }
    }

    val migration3To4 = object : Migration(3, 4) {
        override fun migrate(connection: SQLiteConnection) {
            authoritativeStatements.dropWhile { !it.startsWith("CREATE TABLE android_blob_routes") }.forEach(connection::execSQL)
            connection.execSQL("""
                INSERT OR IGNORE INTO android_blob_routes(transfer_id,target_scope,state,attempts,updated_at)
                SELECT DISTINCT b.transfer_id,d.target_scope,'pending',0,b.updated_at
                FROM sync_blob_transfers b JOIN sync_outbox o ON o.space_id=b.space_id AND o.key_epoch=b.key_epoch AND o.sync_key=b.sync_key
                JOIN sync_outbox_deliveries d ON d.outbox_id=o.id WHERE b.direction='upload'
            """.trimIndent())
        }
    }

    val ftsStatements = listOf(
        """CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts USING fts5(sync_key UNINDEXED, search_text, note, tokenize = 'trigram')""",
        """CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ai AFTER INSERT ON clipboard_items WHEN NEW.deleted_at IS NULL BEGIN INSERT INTO clipboard_items_fts(sync_key,search_text,note) VALUES(NEW.sync_key,COALESCE(NEW.search_text,''),COALESCE(NEW.note,'')); END""",
        """CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_au AFTER UPDATE OF sync_key,search_text,note,deleted_at ON clipboard_items BEGIN DELETE FROM clipboard_items_fts WHERE sync_key=OLD.sync_key; INSERT INTO clipboard_items_fts(sync_key,search_text,note) SELECT NEW.sync_key,COALESCE(NEW.search_text,''),COALESCE(NEW.note,'') WHERE NEW.deleted_at IS NULL; END""",
        """CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ad AFTER DELETE ON clipboard_items BEGIN DELETE FROM clipboard_items_fts WHERE sync_key=OLD.sync_key; END""",
        """INSERT INTO clipboard_items_fts(sync_key,search_text,note) SELECT i.sync_key,COALESCE(i.search_text,''),COALESCE(i.note,'') FROM clipboard_items i WHERE i.deleted_at IS NULL AND NOT EXISTS(SELECT 1 FROM clipboard_items_fts f WHERE f.sync_key=i.sync_key)""",
    )
}
