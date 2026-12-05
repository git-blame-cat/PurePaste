package com.purepaste.app.storage

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.ForeignKey
import androidx.room.Index

@Entity(tableName = "clipboard_apps")
data class ClipboardAppEntity(
    @androidx.room.PrimaryKey val id: String,
    val name: String,
    @ColumnInfo(name = "icon_hash") val iconHash: String? = null,
    @ColumnInfo(name = "accent_start") val accentStart: String? = null,
    @ColumnInfo(name = "accent_end") val accentEnd: String? = null,
    val platform: String,
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "clipboard_groups")
data class ClipboardGroupEntity(
    @androidx.room.PrimaryKey val id: String,
    val name: String,
    val icon: String,
    @ColumnInfo(name = "is_hidden") val isHidden: Boolean = false,
    @ColumnInfo(name = "sort_order") val sortOrder: Int = 0,
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
    @ColumnInfo(name = "deleted_at") val deletedAt: String? = null,
)

@Entity(
    tableName = "clipboard_items",
    indices = [
        Index(value = ["sync_key"], unique = true),
        Index(value = ["deleted_at", "is_pinned", "updated_at", "id"]),
        Index(value = ["deleted_at", "is_pinned", "created_at", "id"]),
        Index(value = ["deleted_at", "is_pinned", "use_count", "id"]),
        Index(value = ["deleted_at", "kind", "is_favorite"]),
        Index(value = ["deleted_at", "group_id"]),
        Index(value = ["group_id"]),
        Index(value = ["source_app_id"]),
        Index(value = ["content_hash"]),
        Index(value = ["blob_id"]),
    ],
    foreignKeys = [
        ForeignKey(ClipboardGroupEntity::class, ["id"], ["group_id"], onDelete = ForeignKey.SET_NULL),
        ForeignKey(ClipboardAppEntity::class, ["id"], ["source_app_id"], onDelete = ForeignKey.SET_NULL),
    ],
)
data class ClipboardItemEntity(
    @androidx.room.PrimaryKey val id: String,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    val kind: String,
    @ColumnInfo(name = "sub_kind") val subKind: String? = null,
    @ColumnInfo(name = "group_id") val groupId: String? = null,
    @ColumnInfo(name = "source_app_id") val sourceAppId: String? = null,
    @ColumnInfo(name = "source_revision") val sourceRevision: String,
    @ColumnInfo(name = "content_device_id") val contentDeviceId: String,
    @ColumnInfo(name = "content_device_name") val contentDeviceName: String,
    @ColumnInfo(name = "updated_by_device_id") val updatedByDeviceId: String,
    val content: String,
    @ColumnInfo(name = "rich_content") val richContent: String? = null,
    @ColumnInfo(name = "content_hash") val contentHash: String,
    @ColumnInfo(name = "perceptual_hash") val perceptualHash: String? = null,
    val summary: String? = null,
    @ColumnInfo(name = "text_char_count") val textCharCount: Int? = null,
    @ColumnInfo(name = "search_text") val searchText: String? = null,
    @ColumnInfo(name = "file_types") val fileTypes: String? = null,
    @ColumnInfo(name = "size_bytes") val sizeBytes: Long? = null,
    val width: Int? = null,
    val height: Int? = null,
    @ColumnInfo(name = "thumbnail_file") val thumbnailFile: String? = null,
    @ColumnInfo(name = "use_count") val useCount: Int = 0,
    @ColumnInfo(name = "is_favorite") val isFavorite: Boolean = false,
    @ColumnInfo(name = "is_pinned") val isPinned: Boolean = false,
    @ColumnInfo(name = "is_sensitive") val isSensitive: Boolean = false,
    val note: String? = null,
    @ColumnInfo(name = "blob_id") val blobId: String? = null,
    @ColumnInfo(name = "remote_file_state") val remoteFileState: String? = null,
    val platform: String = "android",
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
    @ColumnInfo(name = "meta_updated_at") val metaUpdatedAt: String,
    @ColumnInfo(name = "deleted_at") val deletedAt: String? = null,
)

data class ClipboardListItem(
    val id: String,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    val kind: String,
    @ColumnInfo(name = "sub_kind") val subKind: String?,
    @ColumnInfo(name = "group_id") val groupId: String?,
    @ColumnInfo(name = "source_revision") val sourceRevision: String,
    @ColumnInfo(name = "content_device_name") val contentDeviceName: String,
    @ColumnInfo(name = "source_app_id") val sourceAppId: String?,
    @ColumnInfo(name = "source_app_name") val sourceAppName: String?,
    val summary: String?,
    val note: String?,
    @ColumnInfo(name = "text_char_count") val textCharCount: Int?,
    @ColumnInfo(name = "size_bytes") val sizeBytes: Long?,
    val width: Int?,
    val height: Int?,
    @ColumnInfo(name = "file_types") val fileTypes: String?,
    @ColumnInfo(name = "remote_file_state") val remoteFileState: String?,
    @ColumnInfo(name = "use_count") val useCount: Int,
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
    @ColumnInfo(name = "is_favorite") val isFavorite: Boolean,
    @ColumnInfo(name = "is_pinned") val isPinned: Boolean,
    @ColumnInfo(name = "is_sensitive") val isSensitive: Boolean,
    @ColumnInfo(name = "thumbnail_file") val thumbnailFile: String?,
    @ColumnInfo(name = "icon_hash") val iconHash: String?,
    @ColumnInfo(name = "accent_start") val accentStart: String?,
    @ColumnInfo(name = "accent_end") val accentEnd: String?,
    @ColumnInfo(name = "lan_acked") val lanAcked: Boolean,
    @ColumnInfo(name = "hub_acked_seq") val hubAckedSeq: Long?,
)

@Entity(tableName = "sync_state")
data class SyncStateEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "singleton_id") val singletonId: Int = 1,
    @ColumnInfo(name = "space_id") val spaceId: String = "",
    @ColumnInfo(name = "space_name") val spaceName: String = "",
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long = 0,
    @ColumnInfo(name = "sender_seq_high_water") val senderSeqHighWater: Long = 0,
    @ColumnInfo(name = "hub_observed_latest_seq") val hubObservedLatestSeq: Long = 0,
    @ColumnInfo(name = "hub_applied_seq") val hubAppliedSeq: Long = 0,
    @ColumnInfo(name = "hub_min_available_seq") val hubMinAvailableSeq: Long = 0,
    @ColumnInfo(name = "storage_generation") val storageGeneration: Long = 1,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "sync_peers")
data class SyncPeerEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "device_id") val deviceId: String,
    @ColumnInfo(name = "device_name") val deviceName: String,
    val platform: String,
    @ColumnInfo(name = "tls_spki_sha256") val tlsSpkiSha256: String,
    @ColumnInfo(name = "authenticated_epoch") val authenticatedEpoch: Long,
    @ColumnInfo(name = "lan_host") val lanHost: String? = null,
    @ColumnInfo(name = "lan_port") val lanPort: Int? = null,
    @ColumnInfo(name = "last_seen_at") val lastSeenAt: String? = null,
    @ColumnInfo(name = "last_lan_cursor") val lastLanCursor: Long = 0,
    @ColumnInfo(name = "revoked_at") val revokedAt: String? = null,
)

@Entity(
    tableName = "sync_outbox",
    indices = [Index(value = ["event_id"], unique = true), Index(value = ["sender_seq"], unique = true), Index(value = ["space_id", "sync_key", "sender_seq"])],
)
data class SyncOutboxEntity(
    @androidx.room.PrimaryKey(autoGenerate = true) val id: Long = 0,
    @ColumnInfo(name = "event_id") val eventId: String,
    @ColumnInfo(name = "space_id") val spaceId: String,
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long,
    @ColumnInfo(name = "sender_seq") val senderSeq: Long,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    val lane: String,
    @ColumnInfo(name = "op_type") val opType: String,
    val envelope: ByteArray,
    @ColumnInfo(name = "envelope_sha256") val envelopeSha256: String,
    @ColumnInfo(name = "source_revision") val sourceRevision: String,
    @ColumnInfo(name = "created_at") val createdAt: String,
)

@Entity(
    tableName = "sync_outbox_deliveries",
    primaryKeys = ["outbox_id", "target_scope"],
    foreignKeys = [ForeignKey(SyncOutboxEntity::class, ["id"], ["outbox_id"], onDelete = ForeignKey.CASCADE)],
    indices = [Index("outbox_id"), Index(value = ["state", "next_retry_at", "outbox_id"])],
)
data class SyncOutboxDeliveryEntity(
    @ColumnInfo(name = "outbox_id") val outboxId: Long,
    @ColumnInfo(name = "target_scope") val targetScope: String,
    val state: String = "pending",
    val attempts: Int = 0,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String? = null,
    @ColumnInfo(name = "last_attempt_at") val lastAttemptAt: String? = null,
    @ColumnInfo(name = "ack_reference") val ackReference: String? = null,
    @ColumnInfo(name = "acked_at") val ackedAt: String? = null,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "sync_inbound_receipts",
    primaryKeys = ["space_id", "sender_device_id", "sender_seq"],
    indices = [Index(value = ["space_id", "event_id"], unique = true)],
)
data class SyncInboundReceiptEntity(
    @ColumnInfo(name = "space_id") val spaceId: String,
    @ColumnInfo(name = "sender_device_id") val senderDeviceId: String,
    @ColumnInfo(name = "sender_seq") val senderSeq: Long,
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long,
    @ColumnInfo(name = "event_id") val eventId: String,
    @ColumnInfo(name = "envelope_sha256") val envelopeSha256: String,
    @ColumnInfo(name = "committed_at") val committedAt: String,
)

@Entity(tableName = "sync_item_facts", primaryKeys = ["space_id", "key_epoch", "sync_key"])
data class SyncItemFactEntity(
    @ColumnInfo(name = "space_id") val spaceId: String,
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "hub_acked_seq") val hubAckedSeq: Long? = null,
    @ColumnInfo(name = "blob_local_ready") val blobLocalReady: Boolean = false,
    @ColumnInfo(name = "blob_hub_ready") val blobHubReady: Boolean = false,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "sync_item_peer_facts",
    primaryKeys = ["space_id", "key_epoch", "sync_key", "peer_device_id"],
    indices = [Index(value = ["space_id", "key_epoch", "sync_key"])],
    foreignKeys = [ForeignKey(
        entity = SyncItemFactEntity::class,
        parentColumns = ["space_id", "key_epoch", "sync_key"],
        childColumns = ["space_id", "key_epoch", "sync_key"],
        onDelete = ForeignKey.CASCADE,
    )],
)
data class SyncItemPeerFactEntity(
    @ColumnInfo(name = "space_id") val spaceId: String,
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "peer_device_id") val peerDeviceId: String,
    @ColumnInfo(name = "lan_acked_sender_seq") val lanAckedSenderSeq: Long? = null,
    @ColumnInfo(name = "hub_applied_sender_seq") val hubAppliedSenderSeq: Long? = null,
    @ColumnInfo(name = "hub_applied_hub_seq") val hubAppliedHubSeq: Long? = null,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "sync_blob_transfers",
    indices = [Index(value = ["space_id", "key_epoch", "sync_key", "state"]), Index(value = ["space_id", "key_epoch", "blob_id", "state"])],
)
data class SyncBlobTransferEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "transfer_id") val transferId: String,
    @ColumnInfo(name = "space_id") val spaceId: String,
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "blob_id") val blobId: String,
    @ColumnInfo(name = "plaintext_sha256") val plaintextSha256: String,
    val direction: String,
    @ColumnInfo(name = "source_kind") val sourceKind: String,
    @ColumnInfo(name = "snapshot_file") val snapshotFile: String? = null,
    @ColumnInfo(name = "quota_lease_id") val quotaLeaseId: String? = null,
    @ColumnInfo(name = "plaintext_bytes") val plaintextBytes: Long,
    @ColumnInfo(name = "ciphertext_bytes") val ciphertextBytes: Long,
    @ColumnInfo(name = "chunk_size") val chunkSize: Int,
    @ColumnInfo(name = "chunk_count") val chunkCount: Int,
    @ColumnInfo(name = "verified_ranges") val verifiedRanges: String = "",
    @ColumnInfo(name = "attempt_generation") val attemptGeneration: Int = 1,
    val state: String,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "android_backfill_routes",
    primaryKeys = ["outbox_id", "peer_device_id"],
    foreignKeys = [ForeignKey(SyncOutboxEntity::class, ["id"], ["outbox_id"], onDelete = ForeignKey.CASCADE)],
    indices = [Index("outbox_id"), Index(value = ["state", "next_retry_at", "outbox_id"])],
)
data class AndroidBackfillRouteEntity(
    @ColumnInfo(name = "outbox_id") val outboxId: Long,
    @ColumnInfo(name = "peer_device_id") val peerDeviceId: String,
    val state: String = "pending",
    val attempts: Int = 0,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String? = null,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

data class BackfillProgress(
    val pending: Int,
    @ColumnInfo(name = "in_flight") val inFlight: Int,
    val acked: Int,
    val cancelled: Int,
) {
    val total: Int get() = pending + inFlight + acked + cancelled
}

@Entity(
    tableName = "android_transfer_retries",
    foreignKeys = [ForeignKey(SyncBlobTransferEntity::class, ["transfer_id"], ["transfer_id"], onDelete = ForeignKey.CASCADE)],
    indices = [Index(value = ["next_retry_at"])],
)
data class AndroidTransferRetryEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "transfer_id") val transferId: String,
    val attempts: Int,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String,
    @ColumnInfo(name = "last_error") val lastError: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "android_source_icon_tasks", indices = [Index(value = ["state", "next_retry_at", "updated_at"])])
data class AndroidSourceIconTaskEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "icon_hash") val iconHash: String,
    @ColumnInfo(name = "local_file") val localFile: String? = null,
    val state: String = "pending",
    val attempts: Int = 0,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String? = null,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "android_blob_routes",
    primaryKeys = ["transfer_id", "target_scope"],
    foreignKeys = [ForeignKey(SyncBlobTransferEntity::class, ["transfer_id"], ["transfer_id"], onDelete = ForeignKey.CASCADE)],
    indices = [Index("transfer_id"), Index(value = ["state", "next_retry_at", "updated_at"])],
)
data class AndroidBlobRouteEntity(
    @ColumnInfo(name = "transfer_id") val transferId: String,
    @ColumnInfo(name = "target_scope") val targetScope: String,
    val state: String = "pending",
    val attempts: Int = 0,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String? = null,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "android_content_resources", indices = [Index(value = ["sync_key", "source_revision"], unique = true), Index("quota_lease_id")])
data class AndroidContentResourceEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "resource_id") val resourceId: String,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "source_revision") val sourceRevision: String,
    @ColumnInfo(name = "snapshot_file") val snapshotFile: String,
    @ColumnInfo(name = "is_zip") val isZip: Boolean,
    @ColumnInfo(name = "quota_lease_id") val quotaLeaseId: String,
    @ColumnInfo(name = "reserved_bytes") val reservedBytes: Long,
    @ColumnInfo(name = "ref_count") val refCount: Int = 1,
    val state: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "android_hub_ack_retries", indices = [Index(value = ["next_retry_at", "hub_seq"])])
data class AndroidHubAckRetryEntity(
    @androidx.room.PrimaryKey @ColumnInfo(name = "event_id") val eventId: String,
    @ColumnInfo(name = "hub_seq") val hubSeq: Long,
    @ColumnInfo(name = "ack_json") val ackJson: String,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "content_changed") val contentChanged: Boolean,
    val attempts: Int,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String,
    @ColumnInfo(name = "last_error") val lastError: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

data class PendingDelivery(
    @ColumnInfo(name = "outbox_id") val outboxId: Long,
    @ColumnInfo(name = "target_scope") val targetScope: String,
    val attempts: Int,
    val lane: String,
    val envelope: ByteArray,
    @ColumnInfo(name = "event_id") val eventId: String,
    @ColumnInfo(name = "sender_seq") val senderSeq: Long,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "source_revision") val sourceRevision: String,
    @ColumnInfo(name = "queue_kind") val queueKind: String,
)
