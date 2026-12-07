package com.purepaste.app.storage

import androidx.room.ColumnInfo
import androidx.room.Entity
import androidx.room.ForeignKey
import androidx.room.Index
import androidx.room.PrimaryKey
import com.purepaste.app.sync.CardStatusInput
import com.purepaste.app.sync.CardStatusProjection
import com.purepaste.app.sync.CardSyncAction
import com.purepaste.app.sync.CardSyncStatus
import com.purepaste.app.sync.LiveTransferState

@Entity(tableName = "clipboard_apps")
data class ClipboardAppEntity(
    @PrimaryKey val id: String,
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
    @PrimaryKey val id: String,
    val name: String,
    val icon: String,
    @ColumnInfo(name = "is_hidden") val isHidden: Boolean = false,
    @ColumnInfo(name = "sort_order") val sortOrder: Int = 0,
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "clipboard_items",
    indices = [
        Index(value = ["sync_key"], unique = true),
        Index(value = ["is_pinned", "updated_at", "id"]),
        Index(value = ["is_pinned", "created_at", "id"]),
        Index(value = ["is_pinned", "use_count", "id"]),
        Index(value = ["kind", "is_favorite"]),
        Index(value = ["group_id"]),
        Index(value = ["source_app_id"]),
        Index(value = ["content_hash"]),
    ],
    foreignKeys = [
        ForeignKey(ClipboardAppEntity::class, ["id"], ["source_app_id"], onDelete = ForeignKey.SET_NULL),
    ],
)
data class ClipboardItemEntity(
    @PrimaryKey val id: String,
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
    @ColumnInfo(name = "text_char_count") val textCharCount: Int = 0,
    @ColumnInfo(name = "search_text") val searchText: String? = null,
    @ColumnInfo(name = "file_types") val fileTypes: String? = null,
    @ColumnInfo(name = "size_bytes") val sizeBytes: Long = 0,
    val width: Int? = null,
    val height: Int? = null,
    @ColumnInfo(name = "thumbnail_file") val thumbnailFile: String? = null,
    @ColumnInfo(name = "use_count") val useCount: Int = 0,
    @ColumnInfo(name = "is_favorite") val isFavorite: Boolean = false,
    @ColumnInfo(name = "is_pinned") val isPinned: Boolean = false,
    @ColumnInfo(name = "is_sensitive") val isSensitive: Boolean = false,
    val note: String? = null,
    @ColumnInfo(name = "remote_file_state") val remoteFileState: String? = null,
    val platform: String = "android",
    @ColumnInfo(name = "created_at") val createdAt: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
    @ColumnInfo(name = "meta_updated_at") val metaUpdatedAt: String,
)

// --- 同步空间与已配对设备 ---

@Entity(tableName = "sync_state")
data class SyncStateEntity(
    @PrimaryKey @ColumnInfo(name = "singleton_id") val singletonId: Int = 1,
    @ColumnInfo(name = "space_id") val spaceId: String = "",
    @ColumnInfo(name = "space_name") val spaceName: String = "",
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long = 0,
    @ColumnInfo(name = "lamport_high_water") val lamportHighWater: Long = 0,
    @ColumnInfo(name = "local_seq_high_water") val localSeqHighWater: Long = 0,
    @ColumnInfo(name = "space_reset_generation") val spaceResetGeneration: Long = 0,
    @ColumnInfo(name = "storage_generation") val storageGeneration: Long = 1,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "sync_peers")
data class SyncPeerEntity(
    @PrimaryKey @ColumnInfo(name = "device_id") val deviceId: String,
    @ColumnInfo(name = "device_name") val deviceName: String,
    val platform: String,
    @ColumnInfo(name = "tls_spki_sha256") val tlsSpkiSha256: String,
    @ColumnInfo(name = "authenticated_epoch") val authenticatedEpoch: Long,
    @ColumnInfo(name = "lan_host") val lanHost: String? = null,
    @ColumnInfo(name = "lan_port") val lanPort: Int? = null,
    @ColumnInfo(name = "last_seen_at") val lastSeenAt: String? = null,
)

// --- Protocol Suite v3 · 7 张权威同步事实表 ---

@Entity(
    tableName = "sync_items",
    indices = [
        Index(value = ["item_key"], unique = true),
        Index(value = ["prep_state", "history_backfill", "local_seq"]),
        Index(value = ["entity_kind", "item_id"]),
        Index(value = ["is_present", "needs_blob_pull", "updated_at"]),
    ],
)
data class SyncItemEntity(
    @PrimaryKey @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "entity_kind") val entityKind: String, // item | group
    @ColumnInfo(name = "item_id") val itemId: String? = null,
    @ColumnInfo(name = "item_key") val itemKey: String? = null,
    val origin: String = "local", // local | remote
    @ColumnInfo(name = "is_present") val isPresent: Boolean = true,
    @ColumnInfo(name = "is_sensitive") val isSensitive: Boolean = false,
    @ColumnInfo(name = "sync_eligible", defaultValue = "1") val syncEligible: Boolean = true,
    @ColumnInfo(name = "is_protected") val isProtected: Boolean = false,
    @ColumnInfo(name = "content_ver_seq") val contentVerSeq: Long = 0,
    @ColumnInfo(name = "content_ver_device") val contentVerDevice: String = "",
    @ColumnInfo(name = "presence_ver_seq") val presenceVerSeq: Long = 0,
    @ColumnInfo(name = "presence_ver_device") val presenceVerDevice: String = "",
    @ColumnInfo(name = "favorite_ver_seq") val favoriteVerSeq: Long = 0,
    @ColumnInfo(name = "favorite_ver_device") val favoriteVerDevice: String = "",
    @ColumnInfo(name = "pinned_ver_seq") val pinnedVerSeq: Long = 0,
    @ColumnInfo(name = "pinned_ver_device") val pinnedVerDevice: String = "",
    @ColumnInfo(name = "note_ver_seq") val noteVerSeq: Long = 0,
    @ColumnInfo(name = "note_ver_device") val noteVerDevice: String = "",
    @ColumnInfo(name = "group_ref_ver_seq") val groupRefVerSeq: Long = 0,
    @ColumnInfo(name = "group_ref_ver_device") val groupRefVerDevice: String = "",
    @ColumnInfo(name = "sensitive_ver_seq") val sensitiveVerSeq: Long = 0,
    @ColumnInfo(name = "sensitive_ver_device") val sensitiveVerDevice: String = "",
    @ColumnInfo(name = "local_seq") val localSeq: Long = 0,
    @ColumnInfo(name = "hub_rev") val hubRev: Long = 0,
    @ColumnInfo(name = "payload_updated_at_ms") val payloadUpdatedAtMs: Long = 0,
    @ColumnInfo(name = "prep_state") val prepState: String = "pending_state", // pending_content | pending_state | ready | failed
    @ColumnInfo(name = "prep_error") val prepError: String? = null,
    @ColumnInfo(name = "history_backfill") val historyBackfill: Boolean = false,
    @ColumnInfo(name = "cloud_blob_policy") val cloudBlobPolicy: String = "auto",
    @ColumnInfo(name = "local_state") val localState: String = "managed",
    @ColumnInfo(name = "needs_blob_pull") val needsBlobPull: Boolean = false,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "sync_item_payloads",
    foreignKeys = [ForeignKey(SyncItemEntity::class, ["sync_key"], ["sync_key"], onDelete = ForeignKey.CASCADE)],
)
data class SyncItemPayloadEntity(
    @PrimaryKey @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "key_epoch") val keyEpoch: Long,
    @ColumnInfo(name = "sealed_deleted") val sealedDeleted: Boolean,
    @ColumnInfo(name = "sealed_protected") val sealedProtected: Boolean,
    val envelope: ByteArray,
    @ColumnInfo(name = "envelope_sha256") val envelopeSha256: String,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "sync_blobs")
data class SyncBlobEntity(
    @PrimaryKey @ColumnInfo(name = "blob_id") val blobId: String,
    @ColumnInfo(name = "plaintext_sha256") val plaintextSha256: String,
    @ColumnInfo(name = "chunk_hashes_json") val chunkHashesJson: String = "[]",
    @ColumnInfo(name = "plaintext_bytes") val plaintextBytes: Long,
    @ColumnInfo(name = "ciphertext_bytes") val ciphertextBytes: Long = 0,
    @ColumnInfo(name = "chunk_size") val chunkSize: Int = 4 * 1024 * 1024,
    @ColumnInfo(name = "chunk_count") val chunkCount: Int = 1,
    @ColumnInfo(name = "cloud_available") val cloudAvailable: Boolean = false,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(
    tableName = "sync_item_blobs",
    primaryKeys = ["sync_key", "blob_id"],
    indices = [Index(value = ["blob_id"])],
    foreignKeys = [
        ForeignKey(SyncItemEntity::class, ["sync_key"], ["sync_key"], onDelete = ForeignKey.CASCADE),
        ForeignKey(SyncBlobEntity::class, ["blob_id"], ["blob_id"], onDelete = ForeignKey.NO_ACTION),
    ],
)
data class SyncItemBlobEntity(
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "blob_id") val blobId: String,
    val role: String, // image | file | source_icon
    val optional: Boolean = false,
    @ColumnInfo(name = "is_zip") val isZip: Boolean = false,
    @ColumnInfo(name = "file_name") val fileName: String? = null,
    @ColumnInfo(name = "local_path") val localPath: String? = null,
    @ColumnInfo(name = "local_available") val localAvailable: Boolean = false,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

/** sync_item_blobs JOIN sync_blobs 的完整视图（跨卡片引用 + 全局内容事实）。 */
data class SyncItemBlobDetail(
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "blob_id") val blobId: String,
    val role: String,
    val optional: Boolean = false,
    @ColumnInfo(name = "plaintext_sha256") val plaintextSha256: String,
    @ColumnInfo(name = "chunk_hashes_json") val chunkHashesJson: String = "[]",
    @ColumnInfo(name = "plaintext_bytes") val plaintextBytes: Long,
    @ColumnInfo(name = "ciphertext_bytes") val ciphertextBytes: Long = 0,
    @ColumnInfo(name = "chunk_size") val chunkSize: Int = 4 * 1024 * 1024,
    @ColumnInfo(name = "chunk_count") val chunkCount: Int = 1,
    @ColumnInfo(name = "is_zip") val isZip: Boolean = false,
    @ColumnInfo(name = "file_name") val fileName: String? = null,
    @ColumnInfo(name = "local_path") val localPath: String? = null,
    @ColumnInfo(name = "cloud_available") val cloudAvailable: Boolean = false,
    @ColumnInfo(name = "local_available") val localAvailable: Boolean = false,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
) {
    fun toBlobEntity(): SyncBlobEntity = SyncBlobEntity(
        blobId = blobId,
        plaintextSha256 = plaintextSha256,
        chunkHashesJson = chunkHashesJson,
        plaintextBytes = plaintextBytes,
        ciphertextBytes = ciphertextBytes,
        chunkSize = chunkSize,
        chunkCount = chunkCount,
        cloudAvailable = cloudAvailable,
        updatedAt = updatedAt,
    )

    fun toItemBlobEntity(): SyncItemBlobEntity = SyncItemBlobEntity(
        syncKey = syncKey,
        blobId = blobId,
        role = role,
        optional = optional,
        isZip = isZip,
        fileName = fileName,
        localPath = localPath,
        localAvailable = localAvailable,
        updatedAt = updatedAt,
    )
}

@Entity(
    tableName = "sync_item_targets",
    primaryKeys = ["sync_key", "target_id"],
    indices = [Index(value = ["target_id", "pushed_local_seq"])],
    foreignKeys = [ForeignKey(SyncItemEntity::class, ["sync_key"], ["sync_key"], onDelete = ForeignKey.CASCADE)],
)
data class SyncItemTargetEntity(
    @ColumnInfo(name = "sync_key") val syncKey: String,
    @ColumnInfo(name = "target_id") val targetId: String,
    @ColumnInfo(name = "confirmed_content") val confirmedContent: String = "none",
    @ColumnInfo(name = "pushed_local_seq") val pushedLocalSeq: Long = 0,
    @ColumnInfo(name = "remote_seq") val remoteSeq: Long = 0,
    @ColumnInfo(name = "pending_complete_ack") val pendingCompleteAck: Boolean = false,
    @ColumnInfo(name = "last_error") val lastError: String? = null,
    val attempts: Int = 0,
    @ColumnInfo(name = "next_retry_at") val nextRetryAt: String? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "sync_target_cursors")
data class SyncTargetCursorEntity(
    @PrimaryKey @ColumnInfo(name = "target_id") val targetId: String,
    @ColumnInfo(name = "synced_seq") val syncedSeq: Long = 0,
    @ColumnInfo(name = "window_high") val windowHigh: Long = 0,
    @ColumnInfo(name = "catchup_before") val catchupBefore: Long? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
)

@Entity(tableName = "sync_removed_peers")
data class SyncRemovedPeerEntity(
    @PrimaryKey @ColumnInfo(name = "device_id") val deviceId: String,
    @ColumnInfo(name = "tls_spki_sha256") val tlsSpkiSha256: String? = null,
    @ColumnInfo(name = "removed_at_ms") val removedAtMs: Long,
    @ColumnInfo(name = "restored_at_ms") val restoredAtMs: Long? = null,
    @ColumnInfo(name = "updated_at") val updatedAt: String,
) {
    val isActivelyRevoked: Boolean
        get() = restoredAtMs == null || removedAtMs > restoredAtMs
}

data class PeerWithStatus(
    @ColumnInfo(name = "device_id") val deviceId: String,
    @ColumnInfo(name = "device_name") val deviceName: String,
    val platform: String,
    @ColumnInfo(name = "tls_spki_sha256") val tlsSpkiSha256: String,
    @ColumnInfo(name = "authenticated_epoch") val authenticatedEpoch: Long,
    @ColumnInfo(name = "lan_host") val lanHost: String?,
    @ColumnInfo(name = "lan_port") val lanPort: Int?,
    @ColumnInfo(name = "last_seen_at") val lastSeenAt: String?,
    @ColumnInfo(name = "removed_at_ms") val removedAtMs: Long?,
    @ColumnInfo(name = "restored_at_ms") val restoredAtMs: Long?,
) {
    val isActivelyRevoked: Boolean
        get() = removedAtMs != null && (restoredAtMs == null || removedAtMs > restoredAtMs)
}

// --- 列表投影视图模型 ---

enum class SyncChannelVisualState { IDLE, QUEUED, SYNCING, METADATA_ONLY, MANUAL_UPLOAD, COMPLETE, ERROR }
enum class SyncChannelAction { NONE, UPLOAD, DOWNLOAD, RETRY }

data class SyncChannelPresentation(
    val state: SyncChannelVisualState,
    val action: SyncChannelAction,
    val tooltip: String,
)

data class ClipboardListItem(
    val id: String,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    val kind: String,
    @ColumnInfo(name = "sub_kind") val subKind: String?,
    @ColumnInfo(name = "group_id") val groupId: String?,
    @ColumnInfo(name = "source_revision") val sourceRevision: String,
    @ColumnInfo(name = "content_device_id") val contentDeviceId: String,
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
    @ColumnInfo(name = "files_json") val filesJson: String? = null,
    @ColumnInfo(name = "image_rel_path") val imageRelPath: String? = null,
    @ColumnInfo(name = "primary_blob_local_path") val primaryBlobLocalPath: String? = null,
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
    // Stage 1 SQLite 持久同步事实
    @ColumnInfo(name = "sync_origin") val syncOrigin: String = "local",
    @ColumnInfo(name = "sync_eligible") val syncEligible: Boolean = true,
    @ColumnInfo(name = "sync_local_seq") val syncLocalSeq: Long = 0L,
    @ColumnInfo(name = "prep_state") val prepState: String = "ready",
    @ColumnInfo(name = "prep_error") val prepError: String? = null,
    @ColumnInfo(name = "local_state") val localState: String = "managed",
    @ColumnInfo(name = "cloud_blob_policy") val cloudBlobPolicy: String = "auto",
    @ColumnInfo(name = "has_required_blob") val hasRequiredBlob: Boolean = false,
    @ColumnInfo(name = "blob_local_available") val blobLocalAvailable: Boolean = true,
    @ColumnInfo(name = "blob_cloud_available") val blobCloudAvailable: Boolean = false,
    @ColumnInfo(name = "lan_confirmed_content") val lanConfirmedContent: String = "none",
    @ColumnInfo(name = "lan_pushed_up_to_date") val lanPushedUpToDate: Boolean = false,
    @ColumnInfo(name = "lan_all_complete") val lanAllComplete: Boolean = false,
    @ColumnInfo(name = "lan_last_error") val lanLastError: String? = null,
    @ColumnInfo(name = "hub_confirmed_content") val hubConfirmedContent: String = "none",
    @ColumnInfo(name = "hub_pushed_up_to_date") val hubPushedUpToDate: Boolean = false,
    @ColumnInfo(name = "hub_last_error") val hubLastError: String? = null,
) {
    fun isLocalOrigin(localDeviceId: String): Boolean =
        contentDeviceId.equals(localDeviceId, ignoreCase = true)

    val isRemoteBlobUnready: Boolean
        get() = hasRequiredBlob && !blobLocalAvailable && localState != "external"

    private fun mapOutput(out: com.purepaste.app.sync.CardStatusOutput): SyncChannelPresentation {
        val visual = when (out.status) {
            CardSyncStatus.IDLE -> SyncChannelVisualState.IDLE
            CardSyncStatus.QUEUED -> SyncChannelVisualState.QUEUED
            CardSyncStatus.SYNCING -> SyncChannelVisualState.SYNCING
            CardSyncStatus.METADATA -> if (out.action == CardSyncAction.UPLOAD) SyncChannelVisualState.MANUAL_UPLOAD else SyncChannelVisualState.METADATA_ONLY
            CardSyncStatus.PARTIAL -> SyncChannelVisualState.METADATA_ONLY
            CardSyncStatus.COMPLETE -> SyncChannelVisualState.COMPLETE
            CardSyncStatus.ERROR -> SyncChannelVisualState.ERROR
        }
        val act = when (out.action) {
            CardSyncAction.NONE -> SyncChannelAction.NONE
            CardSyncAction.UPLOAD -> SyncChannelAction.UPLOAD
            CardSyncAction.DOWNLOAD -> SyncChannelAction.DOWNLOAD
            CardSyncAction.RETRY -> SyncChannelAction.RETRY
        }
        return SyncChannelPresentation(visual, act, out.tooltip)
    }

    fun lanPresentation(
        onlinePeerCount: Int,
        lanEnabled: Boolean,
        syncSensitive: Boolean,
        liveTransfer: LiveTransferState? = null,
    ): SyncChannelPresentation {
        val active = liveTransfer?.takeIf { it.sourceKind == "lan" && (it.state == "running" || it.state == "pending") }
        val input = CardStatusInput(
            channelEnabled = lanEnabled,
            isEligible = syncEligible && (!isSensitive || syncSensitive),
            hasOnlinePeer = onlinePeerCount > 0,
            prepState = prepState,
            prepError = prepError,
            origin = syncOrigin,
            hasRequiredBlob = hasRequiredBlob,
            localAvailable = blobLocalAvailable,
            localState = localState,
            cloudBlobPolicy = cloudBlobPolicy,
            cloudBlobAvailable = blobCloudAvailable,
            pushedUpToDate = lanPushedUpToDate,
            confirmedContent = lanConfirmedContent,
            allOnlinePeersComplete = lanAllComplete,
            anyPeerError = lanLastError,
            activeTransferDirection = active?.direction,
            activeTransferProgress = active?.progress,
        )
        return mapOutput(CardStatusProjection.projectLan(input))
    }

    fun cloudPresentation(
        hubConfigured: Boolean,
        hubConnected: Boolean,
        syncSensitive: Boolean,
        liveTransfer: LiveTransferState? = null,
    ): SyncChannelPresentation {
        val active = liveTransfer?.takeIf { it.sourceKind == "hub" && (it.state == "running" || it.state == "pending") }
        val input = CardStatusInput(
            channelEnabled = hubConfigured,
            isEligible = syncEligible && (!isSensitive || syncSensitive),
            hasOnlinePeer = hubConnected,
            prepState = prepState,
            prepError = prepError,
            origin = syncOrigin,
            hasRequiredBlob = hasRequiredBlob,
            localAvailable = blobLocalAvailable,
            localState = localState,
            cloudBlobPolicy = cloudBlobPolicy,
            cloudBlobAvailable = blobCloudAvailable,
            pushedUpToDate = hubPushedUpToDate,
            confirmedContent = hubConfirmedContent,
            allOnlinePeersComplete = true,
            anyPeerError = hubLastError,
            activeTransferDirection = active?.direction,
            activeTransferProgress = active?.progress,
        )
        return mapOutput(CardStatusProjection.projectHub(input))
    }
}
