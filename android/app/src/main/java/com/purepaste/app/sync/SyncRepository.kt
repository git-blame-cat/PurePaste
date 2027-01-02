package com.purepaste.app.sync

import com.purepaste.app.crypto.CompressionKind
import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.crypto.TlsIdentityStore
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.storage.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import java.io.File

data class RemoteMergeOutcome(
    val syncKey: String,
    val entityKind: String,
    val changed: Boolean,
    val contentChanged: Boolean,
    val isPresent: Boolean,
    val item: ClipboardItemEntity?,
    val needsBlobPull: Boolean,
    val needRepush: Boolean = false,
)

/**
 * Protocol Suite v3 Per-Item State 同步仓库：
 * - 单事务维护业务表 + 7 张权威同步表（零合成 Outbox、物理删除 + 独立墓碑、7 字段 CRDT 无损合并）；
 * - 负责将待封包条目（pending_state）用当前 key_epoch 加密落入 sync_item_payloads，并支持 Epoch Cutover 全量重封与云端空间重置。
 */
class SyncRepository(
    private val db: PurePasteDatabase,
    private val secrets: KeystoreSecretStore,
    private val tlsIdentity: TlsIdentityStore,
    private val deviceId: String,
    private val filesRoot: File,
    private val blobEngine: BlobTransferEngine,
    private val autoUploadLimitBytes: () -> Long,
    private val allowSensitiveSync: () -> Boolean = { false },
) {
    private val syncDao = db.syncDao()
    private val clipboardDao = db.clipboardDao()

    /** 初始化本地空间；若检测到既有空间主密钥丢失/不可解密，则清理旧密文并无损切至新独立空间，返回 true。 */
    suspend fun initialize(): Boolean {
        // 正常冷启动快路径：先在写事务外校验状态与密钥，避免占用 SQLite 唯一写连接执行 StrongBox 解密并阻塞首屏查询
        val existing = syncDao.state()
        if (existing != null && existing.spaceId.isNotBlank() && existing.keyEpoch >= 1L) {
            if (secrets.get(existing.spaceId, existing.keyEpoch, SecretPurpose.GROUP_KEY) != null) return false
        }
        val needsFreshSpace = db.inImmediateTransaction {
            val now = ProtocolTime.now()
            syncDao.initializeState(SyncStateEntity(updatedAt = now))
            val state = requireNotNull(syncDao.state())
            if (state.spaceId.isBlank() || state.keyEpoch < 1L) {
                val spaceId = UuidV7.create()
                val groupKey = ProtocolCrypto.generateGroupKey()
                secrets.putEpochSecrets(spaceId, 1L, groupKey, null)
                syncDao.switchSpaceState(spaceId, "我的同步空间", 1L, null, now)
                false
            } else {
                // 已有空间但密钥已丢失时，绝不在原 space_id 下静默生成不匹配密钥，交给 switchSpace 切至全新独立空间
                secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.GROUP_KEY) == null
            }
        }
        if (needsFreshSpace) {
            secrets.clearAllSecrets()
            switchSpace(UuidV7.create(), "我的同步空间", 1L, ProtocolCrypto.generateGroupKey(), null)
            return true
        }
        return false
    }

    suspend fun activeState(): SyncStateEntity = syncDao.state() ?: throw ProtocolFailure("space_not_initialized")

    suspend fun currentKeys(): DerivedKeys? {
        val state = syncDao.state() ?: return null
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return null
        return secrets.derivedKeys(state.spaceId, state.keyEpoch)
    }

    private suspend fun nextLamport(now: String): Long {
        syncDao.bumpLamport(now)
        return requireNotNull(syncDao.state()).lamportHighWater
    }

    private suspend fun nextLocalSeq(now: String): Long {
        syncDao.bumpLocalSeq(now)
        return requireNotNull(syncDao.state()).localSeqHighWater
    }

    private suspend fun upsertBlobDetailInTx(detail: SyncItemBlobDetail, authoritativeCloud: Boolean) {
        val existing = syncDao.blobMeta(detail.blobId)
        val wasCloudAvailable = existing?.cloudAvailable == true
        val resolvedCloud = if (authoritativeCloud) detail.cloudAvailable else (detail.cloudAvailable || wasCloudAvailable)
        val resolvedChunkHashes = if (detail.chunkHashesJson != "[]") detail.chunkHashesJson else (existing?.chunkHashesJson ?: "[]")
        val resolvedCipherBytes = if (detail.ciphertextBytes > 0L) detail.ciphertextBytes else (existing?.ciphertextBytes ?: 0L)
        syncDao.upsertBlobMeta(
            SyncBlobEntity(
                blobId = detail.blobId,
                plaintextSha256 = detail.plaintextSha256,
                chunkHashesJson = resolvedChunkHashes,
                plaintextBytes = detail.plaintextBytes,
                ciphertextBytes = resolvedCipherBytes,
                chunkSize = detail.chunkSize,
                chunkCount = detail.chunkCount,
                cloudAvailable = resolvedCloud,
                updatedAt = detail.updatedAt,
            ),
        )
        syncDao.upsertItemBlob(detail.toItemBlobEntity())
        if (authoritativeCloud && wasCloudAvailable && !detail.cloudAvailable) {
            syncDao.downgradeCloudEvictedBlob(detail.blobId, detail.updatedAt)
        }
    }

    /** 分享大文件时先秒插 pending_content 占位卡片（不参与同步队列），后台流式准备完成后原子转正。 */
    suspend fun insertPendingShareDraft(item: ClipboardItemEntity, sourceApp: ClipboardAppEntity? = null) {
        val now = ProtocolTime.now()
        val nowMs = System.currentTimeMillis()
        db.inImmediateTransaction {
            sourceApp?.let { clipboardDao.upsertApp(it) }
            item.sourceAppId?.let { appId ->
                if (clipboardDao.app(appId) == null) {
                    clipboardDao.upsertApp(ClipboardAppEntity(appId, appId, platform = "android", createdAt = now, updatedAt = now))
                }
            }
            clipboardDao.upsert(item)
            syncDao.upsertSyncItem(
                SyncItemEntity(
                    syncKey = item.syncKey,
                    entityKind = "item",
                    itemId = item.id,
                    itemKey = null,
                    origin = "local",
                    isPresent = true,
                    isSensitive = false,
                    syncEligible = false,
                    isProtected = false,
                    localSeq = 0L,
                    hubRev = 0L,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_content",
                    prepError = null,
                    historyBackfill = false,
                    cloudBlobPolicy = "defer",
                    localState = "managed",
                    needsBlobPull = false,
                    updatedAt = now,
                ),
            )
        }
    }

    suspend fun removePendingShareDraft(draftId: String) {
        val pendingKey = "pending-$draftId"
        db.inImmediateTransaction {
            syncDao.deleteSyncItem(pendingKey)
            clipboardDao.deleteBySyncKey(pendingKey)
        }
    }

    suspend fun cleanupStalePendingDrafts() {
        val stale = syncDao.listStalePendingDraftSyncKeys()
        if (stale.isEmpty()) return
        db.inImmediateTransaction {
            stale.forEach { key ->
                syncDao.deleteSyncItem(key)
                clipboardDao.deleteBySyncKey(key)
            }
        }
    }

    /** 本地采集保存（同内容 UUIDv5 自动去重/HTML富文本无损升级/墓碑复活清元数据）。 */
    suspend fun saveLocalCapture(
        item: ClipboardItemEntity,
        sourceApp: ClipboardAppEntity? = null,
        contentFile: File? = null,
        externalUri: android.net.Uri? = null,
        liveFdPath: String? = null,
        isZip: Boolean = false,
        preComputedHash: com.purepaste.app.clipboard.PreComputedFileHash? = null,
        placeholderDraftId: String? = null,
        sourceIconFile: File? = null,
        allowAutoUpload: Boolean = true,
    ): ClipboardItemEntity {
        val keys = currentKeys()
        val now = ProtocolTime.now()
        val nowMs = System.currentTimeMillis()
        val targetLocalState = if (externalUri != null) "external" else "managed"

        // 预先在事务外索引大文件/图片/来源图标分块（单文件分享命中 preComputedHash 时零重读直接建索引）
        val preIndexedBlobs = mutableListOf<SyncItemBlobDetail>()
        if (keys != null) {
            if (preComputedHash != null && (externalUri != null || liveFdPath != null || (contentFile != null && contentFile.isFile))) {
                val role = if (item.kind == "image") "image" else "file"
                val resolvedPath = externalUri?.toString() ?: liveFdPath ?: contentFile!!.absolutePath
                val blobId = ProtocolCrypto.blobId(keys.blobIdKey, preComputedHash.plaintextSha256)
                preIndexedBlobs += SyncItemBlobDetail(
                    syncKey = item.syncKey,
                    blobId = blobId,
                    role = role,
                    optional = false,
                    plaintextSha256 = preComputedHash.plaintextSha256,
                    chunkHashesJson = preComputedHash.chunkHashesJson,
                    plaintextBytes = preComputedHash.plaintextBytes,
                    ciphertextBytes = 0L,
                    chunkSize = BLOB_CHUNK_BYTES,
                    chunkCount = preComputedHash.chunkCount,
                    isZip = isZip,
                    fileName = if (item.kind == "files") item.summary else contentFile?.name,
                    localPath = resolvedPath,
                    cloudAvailable = false,
                    localAvailable = true,
                    updatedAt = now,
                )
            } else if (externalUri != null) {
                preIndexedBlobs += blobEngine.indexContentUri(
                    syncKey = item.syncKey,
                    uri = externalUri,
                    role = "file",
                    optional = false,
                    isZip = false,
                    fileName = item.summary,
                    keys = keys,
                )
            } else if (contentFile != null && contentFile.isFile) {
                val role = if (item.kind == "image") "image" else "file"
                preIndexedBlobs += blobEngine.indexLocalFile(
                    syncKey = item.syncKey,
                    file = contentFile,
                    role = role,
                    optional = false,
                    isZip = isZip,
                    fileName = if (item.kind == "files") item.summary else contentFile.name,
                    keys = keys,
                )
            }
            if (sourceIconFile != null && sourceIconFile.isFile) {
                preIndexedBlobs += blobEngine.indexLocalFile(
                    syncKey = item.syncKey,
                    file = sourceIconFile,
                    role = "source_icon",
                    optional = true,
                    isZip = false,
                    fileName = sourceIconFile.name,
                    keys = keys,
                )
            }
        }

        val primaryBytes = preIndexedBlobs.firstOrNull { !it.optional }?.plaintextBytes ?: item.sizeBytes
        val limit = autoUploadLimitBytes()
        val cloudPolicy = when {
            preIndexedBlobs.none { !it.optional } -> "auto"
            item.kind == "image" && primaryBytes <= INLINE_BLOB_LIMIT_BYTES -> "auto"
            !allowAutoUpload || limit <= 0L || primaryBytes > limit -> "defer"
            else -> "auto"
        }

        val saved = db.inImmediateTransaction {
            if (placeholderDraftId != null) {
                val pendingKey = "pending-$placeholderDraftId"
                syncDao.deleteSyncItem(pendingKey)
                clipboardDao.deleteBySyncKey(pendingKey)
            }
            sourceApp?.let { clipboardDao.upsertApp(it) }
            item.sourceAppId?.let { appId ->
                if (clipboardDao.app(appId) == null) {
                    clipboardDao.upsertApp(ClipboardAppEntity(appId, appId, platform = "android", createdAt = now, updatedAt = now))
                }
            }

            val existing = clipboardDao.getBySyncKey(item.syncKey)
            val existingSync = syncDao.syncItem(item.syncKey)
            val lamport = nextLamport(now)
            val localSeq = nextLocalSeq(now)

            val finalEntity: ClipboardItemEntity
            val nextSync: SyncItemEntity

            if (existing != null && existingSync != null && existingSync.isPresent) {
                // 存活同内容去重：保留本地行 id、收藏/置顶/备注/画板，升级富文本并刷新重用时间
                val keepRich = (existing.subKind == "html" || existing.subKind == "rtf") && !existing.richContent.isNullOrEmpty()
                val newRich = (item.subKind == "html" || item.subKind == "rtf") && !item.richContent.isNullOrEmpty()
                finalEntity = existing.copy(
                    subKind = if (newRich) item.subKind else if (keepRich) existing.subKind else (item.subKind ?: existing.subKind),
                    richContent = if (newRich) item.richContent else existing.richContent,
                    sourceAppId = item.sourceAppId ?: existing.sourceAppId,
                    useCount = existing.useCount + 1,
                    updatedAt = now,
                    remoteFileState = null,
                )
                clipboardDao.upsert(finalEntity)
                val isProt = finalEntity.isFavorite || finalEntity.isPinned
                val nextEligible = existingSync.syncEligible && (!finalEntity.isSensitive || allowSensitiveSync())
                nextSync = existingSync.copy(
                    itemId = finalEntity.id,
                    isPresent = true,
                    isSensitive = finalEntity.isSensitive,
                    syncEligible = nextEligible,
                    isProtected = isProt,
                    contentVerSeq = lamport,
                    contentVerDevice = deviceId,
                    localSeq = localSeq,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = false,
                    cloudBlobPolicy = if (existingSync.cloudBlobPolicy == "requested") "requested" else cloudPolicy,
                    localState = targetLocalState,
                    updatedAt = now,
                )
            } else {
                // 新条目 或 墓碑复活（全量推进 7 组 CRDT 向量并清空旧收藏/置顶/备注/画板）
                finalEntity = item.copy(
                    remoteFileState = null,
                    isFavorite = false,
                    isPinned = false,
                    note = null,
                    groupId = null,
                )
                clipboardDao.upsert(finalEntity)
                val eligible = !finalEntity.isSensitive || allowSensitiveSync()
                nextSync = SyncItemEntity(
                    syncKey = finalEntity.syncKey,
                    entityKind = "item",
                    itemId = finalEntity.id,
                    itemKey = keys?.let { ProtocolCrypto.itemKey(finalEntity.syncKey, it.itemKeySecret) },
                    origin = "local",
                    isPresent = true,
                    isSensitive = finalEntity.isSensitive,
                    syncEligible = eligible,
                    isProtected = false,
                    contentVerSeq = lamport, contentVerDevice = deviceId,
                    presenceVerSeq = lamport, presenceVerDevice = deviceId,
                    favoriteVerSeq = lamport, favoriteVerDevice = deviceId,
                    pinnedVerSeq = lamport, pinnedVerDevice = deviceId,
                    noteVerSeq = lamport, noteVerDevice = deviceId,
                    groupRefVerSeq = lamport, groupRefVerDevice = deviceId,
                    sensitiveVerSeq = lamport, sensitiveVerDevice = deviceId,
                    localSeq = localSeq,
                    hubRev = existingSync?.hubRev ?: 0L,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = false,
                    cloudBlobPolicy = cloudPolicy,
                    localState = targetLocalState,
                    needsBlobPull = false,
                    updatedAt = now,
                )
            }

            syncDao.upsertSyncItem(nextSync)
            val newPrimaryPath = preIndexedBlobs.firstOrNull { !it.optional }?.localPath
            if (newPrimaryPath != null) {
                syncDao.blobsForItem(finalEntity.syncKey).forEach { oldBlob ->
                    val oldPath = oldBlob.localPath
                    if (!oldBlob.optional && oldPath != null && oldPath != newPrimaryPath && LiveShareFdStore.isLivePath(oldPath)) {
                        LiveShareFdStore.close(oldPath)
                    }
                }
            }
            preIndexedBlobs.forEach { upsertBlobDetailInTx(it, authoritativeCloud = false) }
            finalEntity
        }

        sealPendingItems(limit = 16)
        return saved
    }

    /** 记录重用：若启用 UPDATE_ON_REUSE 则推进 content_ver 与 local_seq 触发跨端同步，否则仅自增本地使用次数。 */
    suspend fun recordReuse(id: String, refreshUpdatedAt: Boolean): Boolean {
        if (!refreshUpdatedAt) {
            clipboardDao.incrementUseCount(id)
            return false
        }
        val bumped = db.inImmediateTransaction {
            val cur = clipboardDao.get(id) ?: return@inImmediateTransaction false
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            clipboardDao.incrementUseCountAndTime(id, now, deviceId)
            val lamport = nextLamport(now)
            val localSeq = nextLocalSeq(now)
            val old = syncDao.syncItem(cur.syncKey) ?: SyncItemEntity(
                syncKey = cur.syncKey, entityKind = "item", itemId = cur.id, origin = "local",
                contentVerSeq = 1, contentVerDevice = cur.contentDeviceId,
                presenceVerSeq = 1, presenceVerDevice = cur.contentDeviceId,
                updatedAt = now,
            )
            syncDao.upsertSyncItem(
                old.copy(
                    itemId = cur.id,
                    isPresent = true,
                    contentVerSeq = lamport,
                    contentVerDevice = deviceId,
                    localSeq = localSeq,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = false,
                    updatedAt = now,
                ),
            )
            true
        }
        if (bumped) sealPendingItems(limit = 4)
        return bumped
    }

    suspend fun toggleFavorite(id: String) = mutateMetadata(id) { cur, si, lamport, now ->
        val nextFav = !cur.isFavorite
        cur.copy(isFavorite = nextFav, updatedByDeviceId = deviceId, metaUpdatedAt = now) to
            si.copy(favoriteVerSeq = lamport, favoriteVerDevice = deviceId)
    }

    suspend fun togglePinned(id: String) = mutateMetadata(id) { cur, si, lamport, now ->
        val nextPin = !cur.isPinned
        cur.copy(isPinned = nextPin, updatedByDeviceId = deviceId, metaUpdatedAt = now) to
            si.copy(pinnedVerSeq = lamport, pinnedVerDevice = deviceId)
    }

    suspend fun updateNote(id: String, note: String?, autoFavorite: Boolean = false) {
        val normalized = note?.trim()?.takeIf(String::isNotEmpty)
        require((normalized?.toByteArray()?.size ?: 0) <= MAX_TEXT_FIELD_BYTES) { "note_too_large" }
        mutateMetadata(id) { cur, si, lamport, now ->
            val setFav = autoFavorite && normalized != null && !cur.isFavorite
            cur.copy(
                note = normalized,
                isFavorite = if (setFav) true else cur.isFavorite,
                updatedByDeviceId = deviceId,
                metaUpdatedAt = now,
            ) to si.copy(
                noteVerSeq = lamport,
                noteVerDevice = deviceId,
                favoriteVerSeq = if (setFav) lamport else si.favoriteVerSeq,
                favoriteVerDevice = if (setFav) deviceId else si.favoriteVerDevice,
            )
        }
    }

    suspend fun assignGroup(id: String, groupId: String?) = mutateMetadata(id) { cur, si, lamport, now ->
        cur.copy(groupId = groupId, updatedByDeviceId = deviceId, metaUpdatedAt = now) to
            si.copy(groupRefVerSeq = lamport, groupRefVerDevice = deviceId)
    }

    private suspend fun mutateMetadata(
        id: String,
        transform: (ClipboardItemEntity, SyncItemEntity, Long, String) -> Pair<ClipboardItemEntity, SyncItemEntity>,
    ) {
        db.inImmediateTransaction {
            val cur = clipboardDao.get(id) ?: throw ProtocolFailure("item_not_found")
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val lamport = nextLamport(now)
            val localSeq = nextLocalSeq(now)
            val existingSync = syncDao.syncItem(cur.syncKey) ?: SyncItemEntity(
                syncKey = cur.syncKey, entityKind = "item", itemId = cur.id, origin = "local",
                contentVerSeq = 1, contentVerDevice = cur.contentDeviceId,
                presenceVerSeq = 1, presenceVerDevice = cur.contentDeviceId,
                updatedAt = now,
            )
            val (updatedItem, updatedSyncBase) = transform(cur, existingSync, lamport, now)
            clipboardDao.upsert(updatedItem)
            val isProt = updatedItem.isFavorite || updatedItem.isPinned
            syncDao.upsertSyncItem(
                updatedSyncBase.copy(
                    itemId = updatedItem.id,
                    isPresent = true,
                    isProtected = isProt,
                    isSensitive = updatedItem.isSensitive,
                    localSeq = localSeq,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = false,
                    updatedAt = now,
                ),
            )
        }
        sealPendingItems(limit = 8)
    }

    suspend fun deleteItem(item: ClipboardListItem, policy: DeletePolicy, isFavoriteGroup: Boolean): Boolean {
        if (!policy.canDelete(item, isFavoriteGroup)) return false
        val cleanupWork = db.inImmediateTransaction {
            val cur = clipboardDao.get(item.id) ?: return@inImmediateTransaction null
            val work = tombstoneItemInTx(cur, ProtocolTime.now(), System.currentTimeMillis())
            syncDao.pruneUnreferencedBlobs()
            work
        } ?: return false
        StorageFiles.cleanupItemFiles(filesRoot, clipboardDao, cleanupWork.first, cleanupWork.second, cleanupWork.third)
        sealPendingItems(limit = 8)
        return true
    }

    suspend fun clearItems(favoriteOnly: Boolean, includePinned: Boolean = false): Int {
        val (count, cleanups) = db.inImmediateTransaction {
            val targets = if (favoriteOnly) clipboardDao.favoriteClearCandidates() else clipboardDao.normalClearCandidates()
            val filtered = targets.filter { includePinned || !it.isPinned }
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val work = filtered.map { tombstoneItemInTx(it, now, nowMs) }
            if (filtered.isNotEmpty()) syncDao.pruneUnreferencedBlobs()
            filtered.size to work
        }
        cleanups.forEach { StorageFiles.cleanupItemFiles(filesRoot, clipboardDao, it.first, it.second, it.third) }
        sealPendingItems(limit = 64)
        return count
    }

    private suspend fun tombstoneItemInTx(
        cur: ClipboardItemEntity,
        now: String,
        nowMs: Long,
    ): Triple<String, List<SyncItemBlobDetail>, String?> {
        val lamport = nextLamport(now)
        val localSeq = nextLocalSeq(now)
        val blobs = syncDao.blobsForItem(cur.syncKey)
        val extraImage = if (cur.kind == "image") File(filesRoot, cur.content).absolutePath else null
        clipboardDao.deleteById(cur.id)
        val old = syncDao.syncItem(cur.syncKey)
        syncDao.upsertSyncItem(
            (old ?: SyncItemEntity(syncKey = cur.syncKey, entityKind = "item", updatedAt = now)).copy(
                itemId = null,
                isPresent = false,
                isProtected = false,
                presenceVerSeq = lamport,
                presenceVerDevice = deviceId,
                localSeq = localSeq,
                payloadUpdatedAtMs = nowMs,
                prepState = "pending_state",
                prepError = null,
                historyBackfill = false,
                needsBlobPull = false,
                updatedAt = now,
            ),
        )
        syncDao.deleteItemBlobs(cur.syncKey)
        return Triple(cur.syncKey, blobs, extraImage)
    }

    suspend fun upsertGroup(group: ClipboardGroupEntity) {
        db.inImmediateTransaction {
            clipboardDao.upsertGroup(group)
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val lamport = nextLamport(now)
            val localSeq = nextLocalSeq(now)
            val old = syncDao.syncItem(group.id)
            syncDao.upsertSyncItem(
                (old ?: SyncItemEntity(syncKey = group.id, entityKind = "group", updatedAt = now)).copy(
                    itemId = group.id,
                    isPresent = true,
                    isProtected = true,
                    contentVerSeq = lamport,
                    contentVerDevice = deviceId,
                    presenceVerSeq = if (old == null || !old.isPresent) lamport else old.presenceVerSeq,
                    presenceVerDevice = if (old == null || !old.isPresent) deviceId else old.presenceVerDevice,
                    localSeq = localSeq,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = false,
                    updatedAt = now,
                ),
            )
        }
        sealPendingItems(limit = 8)
    }

    suspend fun deleteGroup(groupId: String) {
        db.inImmediateTransaction {
            clipboardDao.deleteGroupById(groupId)
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val lamport = nextLamport(now)
            val localSeq = nextLocalSeq(now)
            val old = syncDao.syncItem(groupId)
            syncDao.upsertSyncItem(
                (old ?: SyncItemEntity(syncKey = groupId, entityKind = "group", updatedAt = now)).copy(
                    itemId = null,
                    isPresent = false,
                    isProtected = true,
                    presenceVerSeq = lamport,
                    presenceVerDevice = deviceId,
                    localSeq = localSeq,
                    payloadUpdatedAtMs = nowMs,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = false,
                    updatedAt = now,
                ),
            )
        }
        sealPendingItems(limit = 8)
    }

    /** 更新当前同步空间显示名并写入 `entity_kind = 'space'` 端到端加密快照元数据。 */
    suspend fun updateSpaceName(rawName: String): String {
        val effective = rawName.trim().take(80).ifEmpty { "我的同步空间" }
        val keys = currentKeys()
        db.inImmediateTransaction {
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val state = syncDao.state() ?: return@inImmediateTransaction
            syncDao.updateSpaceName(effective, now)
            val sid = state.spaceId.lowercase()
            if (sid.isNotBlank()) {
                val syncKey = ProtocolCrypto.spaceSyncKey(sid)
                val lamport = nextLamport(now)
                val localSeq = nextLocalSeq(now)
                val old = syncDao.syncItem(syncKey)
                syncDao.upsertSyncItem(
                    (old ?: SyncItemEntity(syncKey = syncKey, entityKind = "space", origin = "local", updatedAt = now)).copy(
                        entityKind = "space",
                        itemId = sid,
                        itemKey = keys?.let { ProtocolCrypto.itemKey(syncKey, it.itemKeySecret) } ?: old?.itemKey,
                        isPresent = true,
                        isSensitive = false,
                        syncEligible = true,
                        isProtected = true,
                        contentVerSeq = lamport,
                        contentVerDevice = deviceId,
                        presenceVerSeq = lamport,
                        presenceVerDevice = deviceId,
                        localSeq = localSeq,
                        payloadUpdatedAtMs = nowMs,
                        prepState = "pending_state",
                        prepError = null,
                        historyBackfill = false,
                        updatedAt = now,
                    ),
                )
            }
        }
        sealPendingItems(limit = 4)
        return effective
    }

    /** 将所有 pending_state 的 sync_items 加密封包到 sync_item_payloads（单条超限仅标记该条失败，不堵死队列）。 */
    suspend fun sealPendingItems(limit: Int = 64): Int {
        val keys = currentKeys() ?: return 0
        val pending = syncDao.pendingStateItems(limit)
        if (pending.isEmpty()) return 0
        var sealedCount = 0
        for (si in pending) {
            val now = ProtocolTime.now()
            try {
                val itemKey = ProtocolCrypto.itemKey(si.syncKey, keys.itemKeySecret)
                val localSeq = if (si.localSeq > 0L) si.localSeq else db.inImmediateTransaction { nextLocalSeq(now) }
                val plainBytes: ByteArray
                val sealedDeleted: Boolean
                val sealedProtected: Boolean

                if (si.entityKind == "member") {
                    val state = syncDao.state() ?: throw ProtocolFailure("space_not_initialized")
                    val targetId = si.itemId?.trim()?.lowercase().orEmpty()
                    val peer = if (targetId.isNotEmpty()) syncDao.activePeer(targetId) else null
                    if (peer == null || peer.deviceId.equals(deviceId, ignoreCase = true)) {
                        syncDao.deleteSyncItem(si.syncKey)
                        continue
                    }
                    val signed = buildSignedMemberRecord(
                        spaceId = state.spaceId,
                        keyEpoch = state.keyEpoch,
                        targetDeviceId = peer.deviceId,
                        targetDeviceName = peer.deviceName,
                        targetPlatform = peer.platform,
                        targetSpkiPin = peer.tlsSpkiSha256,
                        now = now,
                    )
                    val payload = MemberSnapshotPayload(
                        payloadVersion = 3,
                        entityKind = "member",
                        syncKey = si.syncKey,
                        isPresent = true,
                        versions = CrdtGroupVersions(
                            content = CrdtVersion(si.contentVerSeq, si.contentVerDevice),
                            presence = CrdtVersion(si.presenceVerSeq, si.presenceVerDevice),
                        ),
                        member = signed,
                        blobs = emptyList(),
                    )
                    plainBytes = ProtocolJson.codec.encodeToString(payload).toByteArray(Charsets.UTF_8)
                    sealedDeleted = false
                    sealedProtected = true
                } else if (si.entityKind == "space") {
                    val state = syncDao.state() ?: throw ProtocolFailure("space_not_initialized")
                    val sid = state.spaceId.lowercase()
                    require(sid.isNotBlank() && si.syncKey.equals(ProtocolCrypto.spaceSyncKey(sid), ignoreCase = true)) {
                        "space_sync_key_mismatch"
                    }
                    val effectiveName = state.spaceName.trim().take(80).ifEmpty { "我的同步空间" }
                    val payload = SpaceSnapshotPayload(
                        payloadVersion = 3,
                        entityKind = "space",
                        syncKey = si.syncKey,
                        isPresent = true,
                        versions = CrdtGroupVersions(
                            content = CrdtVersion(si.contentVerSeq, si.contentVerDevice),
                            presence = CrdtVersion(si.presenceVerSeq, si.presenceVerDevice),
                        ),
                        space = SnapshotSpaceBody(spaceId = sid, name = effectiveName, updatedAt = now),
                        blobs = emptyList(),
                    )
                    plainBytes = ProtocolJson.codec.encodeToString(payload).toByteArray(Charsets.UTF_8)
                    sealedDeleted = false
                    sealedProtected = true
                } else if (si.entityKind == "group") {
                    val grp = if (si.isPresent) clipboardDao.group(si.syncKey) else null
                    val present = si.isPresent && grp != null
                    val payload = GroupSnapshotPayload(
                        payloadVersion = 3,
                        entityKind = "group",
                        syncKey = si.syncKey,
                        isPresent = present,
                        versions = CrdtGroupVersions(
                            content = CrdtVersion(si.contentVerSeq, si.contentVerDevice),
                            presence = CrdtVersion(si.presenceVerSeq, si.presenceVerDevice),
                        ),
                        group = grp?.let { SnapshotGroupBody(it.id, it.name, it.icon, it.isHidden, it.sortOrder, it.createdAt, it.updatedAt) },
                    )
                    plainBytes = ProtocolJson.codec.encodeToString(payload).toByteArray(Charsets.UTF_8)
                    sealedDeleted = !present
                    sealedProtected = true
                } else {
                    val row = if (si.isPresent) clipboardDao.getBySyncKey(si.syncKey) else null
                    // 若已曾同步过的条目切换为不可同步敏感项，向远端封墓碑（保留本地卡片）
                    val remoteTombstoneForSensitive = si.isPresent && !si.syncEligible && syncDao.hasEverSynced(si.syncKey)
                    val present = si.isPresent && row != null && !remoteTombstoneForSensitive
                    val payload = buildItemSnapshotPayload(
                        syncKey = si.syncKey,
                        si = si,
                        present = present,
                        row = if (present) row else null,
                        blobs = if (present) syncDao.blobsForItem(si.syncKey) else emptyList(),
                    )
                    plainBytes = ProtocolJson.codec.encodeToString(payload).toByteArray(Charsets.UTF_8)
                    sealedDeleted = !present
                    sealedProtected = present && si.isProtected
                }

                if (plainBytes.size > MAX_SNAPSHOT_PLAINTEXT_BYTES) {
                    syncDao.upsertSyncItem(
                        si.copy(
                            itemKey = itemKey,
                            localSeq = localSeq,
                            prepState = "failed",
                            prepError = "payload_too_large",
                            updatedAt = now,
                        ),
                    )
                    continue
                }
                val (prepared, flags) = ProtocolCrypto.preparePayload(plainBytes, CompressionKind.TEXT)
                val aad = ProtocolCrypto.itemSnapshotAad(keys.spaceId, keys.keyEpoch, itemKey, si.entityKind, sealedDeleted, sealedProtected, flags)
                val envelope = ProtocolCrypto.seal(prepared, keys.encKey, aad, flags)
                val sha = ProtocolCrypto.sha256Hex(envelope)

                db.inImmediateTransaction {
                    syncDao.upsertSyncItem(
                        si.copy(
                            itemKey = itemKey,
                            localSeq = localSeq,
                            prepState = "ready",
                            prepError = null,
                            updatedAt = now,
                        ),
                    )
                    syncDao.upsertPayload(
                        SyncItemPayloadEntity(
                            syncKey = si.syncKey,
                            keyEpoch = keys.keyEpoch,
                            sealedDeleted = sealedDeleted,
                            sealedProtected = sealedProtected,
                            envelope = envelope,
                            envelopeSha256 = sha,
                            updatedAt = now,
                        ),
                    )
                }
                sealedCount += 1
            } catch (err: Throwable) {
                val reason = err.message?.trim()?.take(200)?.ifEmpty { null } ?: "seal_failed"
                syncDao.upsertSyncItem(si.copy(prepState = "failed", prepError = reason, updatedAt = now))
            }
        }
        return sealedCount
    }

    /** 统一解码 Base64URL Wire DTO 并合入本地 CRDT（Hub WS/冲突/拉取与 LAN 推拉共用）。 */
    suspend fun mergePulledWire(
        wire: HubSyncPulledItem,
        sourceTargetId: String,
        includeHubRev: Boolean,
        autoDownloadLimitBytes: Long,
    ): RemoteMergeOutcome? = mergeRemoteEnvelope(
        entityKind = wire.entityKind,
        itemKey = wire.itemKey,
        isDeleted = wire.deleted,
        isProtected = wire.protected,
        envelope = ProtocolCrypto.decodeBase64Url(wire.envelope),
        sourceTargetId = sourceTargetId,
        remoteSeq = wire.seq,
        hubRev = if (includeHubRev) wire.hubRev else null,
        availableBlobs = wire.availableBlobIds.toSet(),
        autoDownloadLimitBytes = autoDownloadLimitBytes,
    )

    suspend fun mergePushWire(
        wire: HubSyncPushItem,
        sourceTargetId: String,
        autoDownloadLimitBytes: Long,
    ): RemoteMergeOutcome? = mergeRemoteEnvelope(
        entityKind = wire.entityKind,
        itemKey = wire.itemKey,
        isDeleted = wire.deleted,
        isProtected = wire.protected,
        envelope = ProtocolCrypto.decodeBase64Url(wire.envelope),
        sourceTargetId = sourceTargetId,
        remoteSeq = 0L,
        hubRev = null,
        availableBlobs = wire.availableBlobIds.toSet(),
        autoDownloadLimitBytes = autoDownloadLimitBytes,
    )

    /** 解密并按 7 字段 CRDT 合并来自 Hub 或 LAN 的远端快照。 */
    suspend fun mergeRemoteEnvelope(
        entityKind: String,
        itemKey: String,
        isDeleted: Boolean,
        isProtected: Boolean,
        envelope: ByteArray,
        sourceTargetId: String,
        remoteSeq: Long,
        hubRev: Long?,
        availableBlobs: Set<String> = emptySet(),
        autoDownloadLimitBytes: Long = Long.MAX_VALUE,
    ): RemoteMergeOutcome? {
        val keys = currentKeys() ?: return null
        val (raw, flags) = ProtocolCrypto.open(envelope, keys.encKey) { f ->
            ProtocolCrypto.itemSnapshotAad(keys.spaceId, keys.keyEpoch, itemKey, entityKind, isDeleted, isProtected, f)
        }
        val plain = ProtocolCrypto.restorePayload(raw, flags, MAX_SNAPSHOT_PLAINTEXT_BYTES)
        val now = ProtocolTime.now()
        val nowMs = System.currentTimeMillis()

        if (entityKind == "member") {
            require(!isDeleted && isProtected) { "invalid_member_flags" }
            val remote = ProtocolJson.codec.decodeFromString<MemberSnapshotPayload>(plain.decodeToString())
            require(remote.isPresent) { "member_tombstone_forbidden" }
            val expectedSyncKey = ProtocolCrypto.memberSyncKey(keys.spaceId, remote.member.deviceId, remote.member.approverDeviceId)
            require(remote.syncKey.equals(expectedSyncKey, ignoreCase = true)) { "member_sync_key_mismatch" }
            require(ProtocolCrypto.itemKey(remote.syncKey, keys.itemKeySecret) == itemKey) { "item_key_mismatch" }
            db.inImmediateTransaction {
                syncDao.observeLamport(remote.versions.maxSeq, now)
                if (sourceTargetId == "hub" && hubRev != null && hubRev > 0L) {
                    // 若本机持有同 sync_key 的成员背书（如撤销后恢复重签导致 Hub CAS 冲突），同步推进 hub_rev 避免死循环
                    syncDao.adoptMemberHubRev(remote.syncKey, hubRev, now)
                }
            }
            val applied = verifyAndApplySignedMember(remote.member, allowOverwriteDifferentPin = false)
            return RemoteMergeOutcome(
                syncKey = remote.syncKey,
                entityKind = "member",
                changed = applied != null,
                contentChanged = applied != null,
                isPresent = true,
                item = null,
                needsBlobPull = false,
                needRepush = false,
            )
        }

        if (entityKind == "space") {
            require(!isDeleted && isProtected) { "invalid_space_flags" }
            val remote = ProtocolJson.codec.decodeFromString<SpaceSnapshotPayload>(plain.decodeToString())
            require(remote.isPresent) { "space_tombstone_forbidden" }
            require(remote.space.spaceId.equals(keys.spaceId, ignoreCase = true)) { "space_id_mismatch" }
            require(remote.syncKey.equals(ProtocolCrypto.spaceSyncKey(keys.spaceId), ignoreCase = true)) { "space_sync_key_mismatch" }
            require(ProtocolCrypto.itemKey(remote.syncKey, keys.itemKeySecret) == itemKey) { "item_key_mismatch" }
            val cleanName = remote.space.name.trim()
            require(cleanName.isNotEmpty() && cleanName.length <= 80) { "invalid_space_name" }
            val spaceOutcome = db.inImmediateTransaction {
                syncDao.observeLamport(remote.versions.maxSeq, now)
                val old = syncDao.syncItem(remote.syncKey)
                val curState = syncDao.state()
                val localContentVer = CrdtVersion(old?.contentVerSeq ?: 0L, old?.contentVerDevice ?: "")
                val localPresenceVer = CrdtVersion(old?.presenceVerSeq ?: 0L, old?.presenceVerDevice ?: "")
                val cmp = remote.versions.content.compareTo(localContentVer)
                val remoteWins = when {
                    old == null -> true
                    cmp > 0 -> true
                    cmp < 0 -> false
                    else -> ProtocolCrypto.compareUnsignedUtf8(curState?.spaceName.orEmpty(), cleanName) <= 0
                }
                val finalContentVer = if (remote.versions.content >= localContentVer) remote.versions.content else localContentVer
                val finalPresenceVer = if (remote.versions.presence >= localPresenceVer) remote.versions.presence else localPresenceVer
                val nameChanged = remoteWins && curState != null && curState.spaceName != cleanName
                if (nameChanged) {
                    syncDao.updateSpaceName(cleanName, now)
                }
                val remoteDiffers = old != null && (
                    !remoteWins ||
                        finalContentVer > remote.versions.content ||
                        finalPresenceVer > remote.versions.presence
                    )
                val localChanged = old == null || nameChanged ||
                    finalContentVer > localContentVer ||
                    finalPresenceVer > localPresenceVer
                val canReuseSealedLocal = !localChanged && old != null && old.prepState == "ready" && old.localSeq > 0L &&
                    syncDao.payload(remote.syncKey)?.keyEpoch == keys.keyEpoch
                val needsReseal = remoteDiffers && !canReuseSealedLocal
                val nextSeq = if (needsReseal || old == null) nextLocalSeq(now) else old.localSeq
                val resolvedHubRev = if (sourceTargetId == "hub") (hubRev ?: 0L) else (old?.hubRev ?: 0L)
                syncDao.upsertSyncItem(
                    (old ?: SyncItemEntity(syncKey = remote.syncKey, entityKind = "space", origin = "remote", updatedAt = now)).copy(
                        entityKind = "space",
                        itemId = keys.spaceId.lowercase(),
                        itemKey = itemKey,
                        isPresent = true,
                        isSensitive = false,
                        syncEligible = true,
                        isProtected = true,
                        contentVerSeq = finalContentVer.seq, contentVerDevice = finalContentVer.deviceId,
                        presenceVerSeq = finalPresenceVer.seq, presenceVerDevice = finalPresenceVer.deviceId,
                        localSeq = nextSeq,
                        hubRev = resolvedHubRev,
                        payloadUpdatedAtMs = nowMs,
                        prepState = if (needsReseal) "pending_state" else "ready",
                        prepError = null,
                        historyBackfill = false,
                        updatedAt = now,
                    ),
                )
                if (!remoteDiffers) {
                    syncDao.upsertPayload(SyncItemPayloadEntity(remote.syncKey, keys.keyEpoch, false, true, envelope, ProtocolCrypto.sha256Hex(envelope), now))
                }
                val existingTarget = syncDao.target(remote.syncKey, sourceTargetId)
                syncDao.upsertTarget(
                    SyncItemTargetEntity(
                        syncKey = remote.syncKey,
                        targetId = sourceTargetId,
                        confirmedContent = "complete",
                        pushedLocalSeq = if (remoteDiffers) 0L else nextSeq,
                        remoteSeq = maxOf(existingTarget?.remoteSeq ?: 0L, remoteSeq),
                        updatedAt = now,
                    ),
                )
                Triple(
                    RemoteMergeOutcome(remote.syncKey, "space", nameChanged, nameChanged, true, null, false, needRepush = remoteDiffers),
                    needsReseal,
                    Unit,
                )
            }
            if (spaceOutcome.second) sealPendingItems(limit = 4)
            return spaceOutcome.first
        }

        if (entityKind == "group") {
            val remote = ProtocolJson.codec.decodeFromString<GroupSnapshotPayload>(plain.decodeToString())
            require(ProtocolCrypto.itemKey(remote.syncKey, keys.itemKeySecret) == itemKey) { "item_key_mismatch" }
            val groupOutcome = db.inImmediateTransaction {
                syncDao.observeLamport(remote.versions.maxSeq, now)
                val old = syncDao.syncItem(remote.syncKey)
                val localGroup = clipboardDao.group(remote.syncKey)
                val localPresent = old?.isPresent ?: (localGroup != null)
                val (present, presVer) = CrdtMerge.mergePresence(
                    localPresent, CrdtVersion(old?.presenceVerSeq ?: 0, old?.presenceVerDevice ?: ""),
                    remote.isPresent, remote.versions.presence,
                )
                val localContentVer = CrdtVersion(old?.contentVerSeq ?: 0, old?.contentVerDevice ?: "")
                val contentWins = remote.versions.content >= localContentVer
                val finalContentVer = if (contentWins) remote.versions.content else localContentVer
                if (present && remote.group != null && (localGroup == null || contentWins)) {
                    val g = remote.group
                    clipboardDao.upsertGroup(ClipboardGroupEntity(g.id, g.name, g.icon, g.isHidden, g.sortOrder, g.createdAt, g.updatedAt))
                } else if (!present) {
                    clipboardDao.deleteGroupById(remote.syncKey)
                }
                // 区分“仅来源端落后”与“本地状态真实变化”：收到旧快照时不递增共享 local_seq，绝不误伤其他已同步通道
                val remoteDiffers = old != null && (
                    present != remote.isPresent ||
                        presVer > remote.versions.presence ||
                        finalContentVer > remote.versions.content
                    )
                val localChanged = old == null ||
                    present != localPresent ||
                    presVer > CrdtVersion(old.presenceVerSeq, old.presenceVerDevice) ||
                    finalContentVer > localContentVer ||
                    (present && localGroup == null)
                val canReuseSealedLocal = !localChanged && old != null && old.prepState == "ready" && old.localSeq > 0L &&
                    syncDao.payload(remote.syncKey)?.keyEpoch == keys.keyEpoch
                val needsReseal = remoteDiffers && !canReuseSealedLocal
                val nextSeq = if (needsReseal || old == null) nextLocalSeq(now) else old.localSeq
                val resolvedHubRev = if (sourceTargetId == "hub") (hubRev ?: 0L) else (old?.hubRev ?: 0L)
                syncDao.upsertSyncItem(
                    (old ?: SyncItemEntity(syncKey = remote.syncKey, entityKind = "group", origin = "remote", updatedAt = now)).copy(
                        itemId = if (present) remote.syncKey else null,
                        itemKey = itemKey,
                        isPresent = present,
                        isProtected = true,
                        contentVerSeq = finalContentVer.seq, contentVerDevice = finalContentVer.deviceId,
                        presenceVerSeq = presVer.seq, presenceVerDevice = presVer.deviceId,
                        localSeq = nextSeq,
                        hubRev = resolvedHubRev,
                        payloadUpdatedAtMs = nowMs,
                        prepState = if (needsReseal) "pending_state" else "ready",
                        prepError = null,
                        updatedAt = now,
                    ),
                )
                if (!remoteDiffers) {
                    syncDao.upsertPayload(SyncItemPayloadEntity(remote.syncKey, keys.keyEpoch, !present, true, envelope, ProtocolCrypto.sha256Hex(envelope), now))
                }
                val existingTarget = syncDao.target(remote.syncKey, sourceTargetId)
                syncDao.upsertTarget(
                    SyncItemTargetEntity(
                        syncKey = remote.syncKey,
                        targetId = sourceTargetId,
                        confirmedContent = "complete",
                        pushedLocalSeq = if (remoteDiffers) 0L else nextSeq,
                        remoteSeq = maxOf(existingTarget?.remoteSeq ?: 0L, remoteSeq),
                        updatedAt = now,
                    ),
                )
                RemoteMergeOutcome(remote.syncKey, "group", true, contentWins, present, null, false, needRepush = remoteDiffers) to needsReseal
            }
            if (groupOutcome.second) sealPendingItems(limit = 4)
            return groupOutcome.first
        }

        val remote = ProtocolJson.codec.decodeFromString<ItemSnapshotPayload>(plain.decodeToString())
        require(ProtocolCrypto.itemKey(remote.syncKey, keys.itemKeySecret) == itemKey) { "item_key_mismatch" }

        val outcome = db.inImmediateTransaction {
            syncDao.observeLamport(remote.versions.maxSeq, now)
            val oldSync = syncDao.syncItem(remote.syncKey)
            val oldRow = clipboardDao.getBySyncKey(remote.syncKey)
            val oldBlobs = syncDao.blobsForItem(remote.syncKey)
            val localSnap = buildLocalSnapshot(remote.syncKey, oldSync, oldRow, oldBlobs)
            // 自身转敏外发墓碑回声自保护：避免 Hub 回读或 LAN 折返平局删除本机应保留的敏感卡片
            if (oldSync != null && oldSync.isPresent && oldSync.isSensitive && !oldSync.syncEligible &&
                !remote.isPresent && localSnap != null && remote.versions.presence == localSnap.versions.presence
            ) {
                if (sourceTargetId == "hub" && hubRev != null) {
                    syncDao.upsertSyncItem(oldSync.copy(hubRev = hubRev, updatedAt = now))
                }
                val existingTarget = syncDao.target(remote.syncKey, sourceTargetId)
                syncDao.upsertTarget(
                    SyncItemTargetEntity(
                        syncKey = remote.syncKey,
                        targetId = sourceTargetId,
                        confirmedContent = "complete",
                        pushedLocalSeq = maxOf(existingTarget?.pushedLocalSeq ?: 0L, oldSync.localSeq),
                        remoteSeq = maxOf(existingTarget?.remoteSeq ?: 0L, remoteSeq),
                        updatedAt = now,
                    ),
                )
                return@inImmediateTransaction RemoteMergeOutcome(remote.syncKey, "item", false, false, true, oldRow, false, needRepush = false) to false
            }
            val merged = if (localSnap != null) CrdtMerge.mergeItemSnapshots(localSnap, remote) else remote

            val mergedBody = merged.item
            val wasPresent = oldRow != null
            val primaryBlobDesc = if (merged.isPresent && mergedBody != null) merged.blobs.firstOrNull { !it.optional } else null
            val existingPrimary = primaryBlobDesc?.let { desc -> oldBlobs.firstOrNull { it.blobId == desc.blobId } }
            val preservedExternal = oldSync?.localState == "external" && existingPrimary?.localPath?.startsWith("content://") == true
            val localBlobReady = primaryBlobDesc == null || preservedExternal ||
                (existingPrimary?.localAvailable == true && existingPrimary.localPath?.let { File(it).isFile } == true)
            // 非文本快照 mergedBody.content 恒为 ""，绝不可与本地路径比较，仅比较主 Blob 标识是否变更
            val contentChanged = merged.isPresent && mergedBody != null && (
                !wasPresent ||
                    if (mergedBody.kind == "text") {
                        oldRow!!.content != mergedBody.content ||
                            oldRow.richContent != mergedBody.richContent ||
                            oldRow.subKind != mergedBody.subKind
                    } else {
                        oldBlobs.firstOrNull { !it.optional }?.blobId != primaryBlobDesc?.blobId
                    }
                )

            var finalRow: ClipboardItemEntity? = null
            var hasPendingRemoteBlob = false
            var needsBlobPull = false

            if (merged.isPresent && mergedBody != null) {
                mergedBody.sourceApp?.let { app ->
                    // 同一图标保留本机重算的颜色，避免旧快照覆盖。
                    val saved = clipboardDao.app(app.id)
                    val hash = app.iconHash ?: saved?.iconHash
                    val local = saved?.takeIf { hash != null && it.iconHash == hash }
                    clipboardDao.upsertApp(ClipboardAppEntity(
                        app.id, app.name, hash,
                        local?.accentStart?.ifBlank { null } ?: app.accentStart,
                        local?.accentEnd?.ifBlank { null } ?: app.accentEnd,
                        app.platform, saved?.createdAt ?: now, now,
                    ))
                }
                hasPendingRemoteBlob = primaryBlobDesc != null && !localBlobReady
                val eligibleAutoPull = primaryBlobDesc != null && (
                    (primaryBlobDesc.role == "image" && primaryBlobDesc.plaintextBytes <= INLINE_BLOB_LIMIT_BYTES) ||
                        (autoDownloadLimitBytes > 0L && primaryBlobDesc.plaintextBytes <= autoDownloadLimitBytes)
                    )
                // 仅当本次来源确实持有主 Blob 时才置 needs_blob_pull，避免 Hub 淘汰广播(available=[])复活下载循环
                needsBlobPull = hasPendingRemoteBlob && eligibleAutoPull && (primaryBlobDesc!!.blobId in availableBlobs)

                val fallbackImageExt = primaryBlobDesc?.fileName?.substringAfterLast('.', "")
                    ?.lowercase()?.takeIf { it in setOf("png", "jpg", "jpeg", "webp", "gif", "heic") } ?: "png"
                val resolvedContent = when {
                    mergedBody.kind == "text" -> mergedBody.content
                    mergedBody.kind == "image" -> existingPrimary?.localPath?.let { runCatching { File(it).relativeTo(filesRoot).path }.getOrNull() } ?: oldRow?.content ?: "clipboard-content/${remote.syncKey}.$fallbackImageExt"
                    else -> if (localBlobReady && oldRow != null && oldRow.content.isNotBlank()) oldRow.content else mergedBody.content.ifBlank { oldRow?.content ?: mergedBody.summary }
                }
                finalRow = ClipboardItemEntity(
                    id = oldRow?.id ?: UuidV7.create(),
                    syncKey = remote.syncKey,
                    kind = mergedBody.kind,
                    subKind = mergedBody.subKind,
                    groupId = mergedBody.groupId,
                    sourceAppId = mergedBody.sourceApp?.id,
                    sourceRevision = oldRow?.sourceRevision ?: UuidV7.create(),
                    contentDeviceId = mergedBody.contentDeviceId,
                    contentDeviceName = mergedBody.contentDeviceName,
                    updatedByDeviceId = mergedBody.updatedByDeviceId,
                    content = resolvedContent,
                    richContent = mergedBody.richContent,
                    contentHash = mergedBody.contentHash,
                    perceptualHash = oldRow?.perceptualHash,
                    summary = mergedBody.summary,
                    textCharCount = mergedBody.textCharCount,
                    searchText = mergedBody.searchText,
                    fileTypes = mergedBody.fileTypes,
                    sizeBytes = mergedBody.sizeBytes,
                    width = mergedBody.width,
                    height = mergedBody.height,
                    thumbnailFile = oldRow?.thumbnailFile,
                    useCount = mergedBody.useCount,
                    isFavorite = mergedBody.isFavorite,
                    isPinned = mergedBody.isPinned,
                    isSensitive = mergedBody.isSensitive,
                    note = mergedBody.note,
                    remoteFileState = if (hasPendingRemoteBlob) {
                        oldRow?.remoteFileState?.takeIf { it == "available" || it == "failed" } ?: "available"
                    } else null,
                    platform = mergedBody.platform,
                    createdAt = mergedBody.createdAt,
                    updatedAt = mergedBody.updatedAt,
                    metaUpdatedAt = mergedBody.metaUpdatedAt,
                )
                clipboardDao.upsert(finalRow)
            } else {
                clipboardDao.deleteBySyncKey(remote.syncKey)
            }

            val mergedDiffersFromRemote = localSnap != null && snapshotNeedsRepush(merged, remote)
            val localChanged = localSnap == null || snapshotNeedsRepush(merged, localSnap)
            val canReuseSealedLocal = !localChanged && oldSync != null && oldSync.prepState == "ready" && oldSync.localSeq > 0L &&
                syncDao.payload(remote.syncKey)?.keyEpoch == keys.keyEpoch
            val needsReseal = mergedDiffersFromRemote && !canReuseSealedLocal
            val nextSeq = if (needsReseal || oldSync == null) nextLocalSeq(now) else oldSync.localSeq
            val isProt = merged.isPresent && (mergedBody?.isFavorite == true || mergedBody?.isPinned == true)
            val isHubSource = sourceTargetId == "hub"
            // 先写父表 sync_items，再写子表 sync_blobs / sync_item_blobs / sync_item_payloads / sync_item_targets，避免外键约束失败
            syncDao.upsertSyncItem(
                SyncItemEntity(
                    syncKey = remote.syncKey,
                    entityKind = "item",
                    itemId = finalRow?.id,
                    itemKey = itemKey,
                    origin = oldSync?.origin ?: "remote",
                    isPresent = merged.isPresent,
                    isSensitive = mergedBody?.isSensitive ?: false,
                    syncEligible = oldSync?.syncEligible ?: true,
                    isProtected = isProt,
                    contentVerSeq = merged.versions.content.seq, contentVerDevice = merged.versions.content.deviceId,
                    presenceVerSeq = merged.versions.presence.seq, presenceVerDevice = merged.versions.presence.deviceId,
                    favoriteVerSeq = merged.versions.favorite.seq, favoriteVerDevice = merged.versions.favorite.deviceId,
                    pinnedVerSeq = merged.versions.pinned.seq, pinnedVerDevice = merged.versions.pinned.deviceId,
                    noteVerSeq = merged.versions.note.seq, noteVerDevice = merged.versions.note.deviceId,
                    groupRefVerSeq = merged.versions.groupRef.seq, groupRefVerDevice = merged.versions.groupRef.deviceId,
                    sensitiveVerSeq = merged.versions.sensitive.seq, sensitiveVerDevice = merged.versions.sensitive.deviceId,
                    localSeq = nextSeq,
                    hubRev = if (isHubSource) (hubRev ?: 0L) else (oldSync?.hubRev ?: 0L),
                    payloadUpdatedAtMs = nowMs,
                    prepState = if (needsReseal) "pending_state" else "ready",
                    prepError = null,
                    historyBackfill = false,
                    cloudBlobPolicy = oldSync?.cloudBlobPolicy ?: "defer",
                    localState = when {
                        !merged.isPresent -> "managed"
                        preservedExternal -> "external"
                        !hasPendingRemoteBlob -> "managed"
                        else -> "metadata"
                    },
                    needsBlobPull = if (!merged.isPresent || !hasPendingRemoteBlob) false else ((oldSync?.needsBlobPull == true) || needsBlobPull),
                    updatedAt = now,
                ),
            )
            if (merged.isPresent && mergedBody != null) {
                merged.blobs.forEach { desc ->
                    val prev = oldBlobs.firstOrNull { it.blobId == desc.blobId }
                    var localReady = prev?.localAvailable == true
                    var localPath = prev?.localPath
                    if (!localReady && desc.role == "source_icon") {
                        // 复用本机已缓存的同 sha256 来源应用图标，避免重复跨网拉取
                        val cachedIcon = File(filesRoot, "app-icons/${desc.plaintextSha256.lowercase()}.png")
                        if (cachedIcon.isFile) {
                            localReady = true
                            localPath = cachedIcon.absolutePath
                        }
                    }
                    upsertBlobDetailInTx(
                        SyncItemBlobDetail(
                            syncKey = remote.syncKey,
                            blobId = desc.blobId,
                            role = desc.role,
                            optional = desc.optional,
                            plaintextSha256 = desc.plaintextSha256,
                            chunkHashesJson = prev?.chunkHashesJson ?: "[]",
                            plaintextBytes = desc.plaintextBytes,
                            ciphertextBytes = desc.ciphertextBytes,
                            chunkSize = desc.chunkSize,
                            chunkCount = desc.chunkCount,
                            isZip = desc.isZip,
                            fileName = desc.fileName,
                            localPath = localPath,
                            cloudAvailable = if (isHubSource) (desc.blobId in availableBlobs) else (prev?.cloudAvailable == true),
                            localAvailable = localReady,
                            updatedAt = now,
                        ),
                        authoritativeCloud = isHubSource,
                    )
                }
            } else {
                syncDao.deleteItemBlobs(remote.syncKey)
                syncDao.pruneUnreferencedBlobs()
            }
            if (!mergedDiffersFromRemote) {
                syncDao.upsertPayload(SyncItemPayloadEntity(remote.syncKey, keys.keyEpoch, !merged.isPresent, isProt, envelope, ProtocolCrypto.sha256Hex(envelope), now))
            }
            val existingTarget = syncDao.target(remote.syncKey, sourceTargetId)
            val reqBlobs = merged.blobs.filter { !it.optional }
            val confirmed = when {
                !merged.isPresent -> "complete"
                reqBlobs.isEmpty() -> "complete"
                reqBlobs.all { it.blobId in availableBlobs } -> "complete"
                else -> "metadata"
            }
            syncDao.upsertTarget(
                SyncItemTargetEntity(
                    syncKey = remote.syncKey,
                    targetId = sourceTargetId,
                    confirmedContent = confirmed,
                    pushedLocalSeq = if (mergedDiffersFromRemote) 0L else nextSeq,
                    remoteSeq = maxOf(existingTarget?.remoteSeq ?: 0L, remoteSeq),
                    updatedAt = now,
                ),
            )
            RemoteMergeOutcome(remote.syncKey, "item", true, contentChanged, merged.isPresent, finalRow, needsBlobPull, needRepush = mergedDiffersFromRemote) to needsReseal
        }

        if (outcome.second) sealPendingItems(limit = 4)
        return outcome.first
    }

    private suspend fun buildLocalSnapshot(
        syncKey: String,
        si: SyncItemEntity?,
        row: ClipboardItemEntity?,
        blobs: List<SyncItemBlobDetail>,
    ): ItemSnapshotPayload? {
        if (si == null) return null
        return buildItemSnapshotPayload(syncKey, si, si.isPresent && row != null, row, blobs)
    }

    private suspend fun buildItemSnapshotPayload(
        syncKey: String,
        si: SyncItemEntity,
        present: Boolean,
        row: ClipboardItemEntity?,
        blobs: List<SyncItemBlobDetail>,
    ): ItemSnapshotPayload {
        val body = row?.let { r ->
            val app = r.sourceAppId?.let { clipboardDao.app(it) }
            SnapshotItemBody(
                kind = r.kind, subKind = r.subKind, groupId = r.groupId,
                sourceApp = app?.let { SnapshotSourceApp(it.id, it.name, it.platform, it.iconHash, it.accentStart ?: "#5B8DEF", it.accentEnd ?: "#3D6CE0") },
                contentDeviceId = r.contentDeviceId, contentDeviceName = r.contentDeviceName, updatedByDeviceId = r.updatedByDeviceId,
                content = if (r.kind == "text") r.content else "",
                searchText = r.searchText, richContent = r.richContent, contentHash = r.contentHash,
                summary = r.summary.orEmpty(), textCharCount = r.textCharCount, fileTypes = r.fileTypes,
                sizeBytes = r.sizeBytes, width = r.width, height = r.height, useCount = r.useCount,
                isFavorite = r.isFavorite, isPinned = r.isPinned, isSensitive = r.isSensitive, note = r.note,
                platform = r.platform, createdAt = r.createdAt, updatedAt = r.updatedAt, metaUpdatedAt = r.metaUpdatedAt,
            )
        }
        return ItemSnapshotPayload(
            payloadVersion = 3,
            entityKind = "item",
            syncKey = syncKey,
            isPresent = present,
            versions = CrdtItemVersions(
                content = CrdtVersion(si.contentVerSeq, si.contentVerDevice),
                presence = CrdtVersion(si.presenceVerSeq, si.presenceVerDevice),
                favorite = CrdtVersion(si.favoriteVerSeq, si.favoriteVerDevice),
                pinned = CrdtVersion(si.pinnedVerSeq, si.pinnedVerDevice),
                note = CrdtVersion(si.noteVerSeq, si.noteVerDevice),
                groupRef = CrdtVersion(si.groupRefVerSeq, si.groupRefVerDevice),
                sensitive = CrdtVersion(si.sensitiveVerSeq, si.sensitiveVerDevice),
            ),
            item = body,
            blobs = blobs.map { b ->
                SnapshotBlobDescriptor(
                    b.blobId, b.role, b.optional, b.plaintextSha256, b.plaintextBytes,
                    b.ciphertextBytes, b.chunkSize, b.chunkCount, b.isZip, b.fileName,
                )
            }.sortedBy { it.blobId },
        )
    }

    /** 仅当 CRDT 合并产物确实携带 remote 缺失的语义状态时才触发重封重推，彻底杜绝跨端平局乒乓。 */
    private fun snapshotNeedsRepush(merged: ItemSnapshotPayload, remote: ItemSnapshotPayload): Boolean {
        if (merged.isPresent != remote.isPresent || merged.versions != remote.versions) return true
        if (merged.blobs.map { it.blobId } != remote.blobs.map { it.blobId }) return true
        if (!merged.isPresent) return false
        val m = merged.item ?: return false
        val r = remote.item ?: return true
        if (m.isFavorite != r.isFavorite || m.isPinned != r.isPinned || m.note != r.note ||
            m.groupId != r.groupId || m.isSensitive != r.isSensitive
        ) return true
        if (m.kind == "text" && (m.content != r.content || m.richContent != r.richContent || m.subKind != r.subKind)) {
            return true
        }
        return false
    }

    /** 统一空间/代次单事务索引重建：清空旧空间目标/游标/密文/旧墓碑，并用新密钥重算全部 item_key 与 blob_id。 */
    suspend fun rebuildSpaceIndexInTx(newKeys: DerivedKeys, clearPeers: Boolean, now: String) {
        if (clearPeers) {
            syncDao.deleteSpaceSyncItems()
            syncDao.clearPeers()
            syncDao.clearRemovedPeers()
        }
        syncDao.deleteMemberSyncItems()
        syncDao.clearAllTargets()
        syncDao.clearAllCursors()
        syncDao.clearPayloads()
        syncDao.deleteNonPresentSyncItems()

        val liveItems = syncDao.listAllPresentSyncItems()
        for (si in liveItems) {
            val newItemKey = ProtocolCrypto.itemKey(si.syncKey, newKeys.itemKeySecret)
            syncDao.upsertSyncItem(
                si.copy(
                    itemKey = newItemKey,
                    hubRev = 0L,
                    prepState = "pending_state",
                    prepError = null,
                    historyBackfill = si.entityKind == "item",
                    updatedAt = now,
                ),
            )
        }

        val allBlobs = syncDao.listAllBlobs()
        if (allBlobs.isNotEmpty()) {
            // 先写新代次 sync_blobs，再重写 sync_item_blobs，最后清除旧代次孤立 sync_blobs
            val newBlobMetaById = LinkedHashMap<String, SyncBlobEntity>()
            val newItemBlobs = ArrayList<SyncItemBlobEntity>(allBlobs.size)
            for (b in allBlobs) {
                val newBlobId = ProtocolCrypto.blobId(newKeys.blobIdKey, b.plaintextSha256)
                newBlobMetaById.putIfAbsent(
                    newBlobId,
                    SyncBlobEntity(
                        blobId = newBlobId,
                        plaintextSha256 = b.plaintextSha256,
                        chunkHashesJson = b.chunkHashesJson,
                        plaintextBytes = b.plaintextBytes,
                        ciphertextBytes = b.ciphertextBytes,
                        chunkSize = b.chunkSize,
                        chunkCount = b.chunkCount,
                        cloudAvailable = false,
                        updatedAt = now,
                    ),
                )
                newItemBlobs += SyncItemBlobEntity(
                    syncKey = b.syncKey,
                    blobId = newBlobId,
                    role = b.role,
                    optional = b.optional,
                    isZip = b.isZip,
                    fileName = b.fileName,
                    localPath = b.localPath,
                    localAvailable = b.localAvailable,
                    updatedAt = now,
                )
            }
            syncDao.clearAllItemBlobs()
            newBlobMetaById.values.forEach { syncDao.upsertBlobMeta(it) }
            newItemBlobs.forEach { syncDao.upsertItemBlob(it) }
        }
        syncDao.pruneUnreferencedBlobs()
    }

    fun buildSignedMemberRecord(
        spaceId: String,
        keyEpoch: Long,
        targetDeviceId: String,
        targetDeviceName: String,
        targetPlatform: String,
        targetSpkiPin: String,
        now: String = ProtocolTime.now(),
    ): SignedMemberRecord {
        val normSpace = spaceId.trim().lowercase()
        val normTarget = targetDeviceId.trim().lowercase()
        val normSelf = deviceId.trim().lowercase()
        val cleanName = targetDeviceName.trim().take(80).ifEmpty { normTarget.take(8) }
        val plat = if (targetPlatform in setOf("macos", "windows", "android")) targetPlatform else "android"
        val spkiDer = tlsIdentity.spkiDer()
        val approverPin = ProtocolCrypto.base64Url(ProtocolCrypto.sha256(spkiDer))
        val msg = ProtocolCrypto.memberAdmissionSigningInput(
            spaceId = normSpace,
            keyEpoch = keyEpoch,
            targetDeviceId = normTarget,
            targetTlsSpkiSha256 = targetSpkiPin,
            approverDeviceId = normSelf,
            approverTlsSpkiSha256 = approverPin,
        )
        val sigDer = tlsIdentity.signEcdsaSha256(msg)
        return SignedMemberRecord(
            spaceId = normSpace,
            keyEpoch = keyEpoch,
            deviceId = normTarget,
            deviceName = cleanName,
            platform = plat,
            tlsSpkiSha256 = targetSpkiPin,
            approverDeviceId = normSelf,
            approverSpkiDer = ProtocolCrypto.base64Url(spkiDer),
            signature = ProtocolCrypto.base64Url(sigDer),
            updatedAt = now,
        )
    }

    /** 为本机所有有效 sync_peers 确保存在当前纪元的 entity_kind='member' 背书记录，并清理已撤销/不存在的旧背书。 */
    suspend fun ensureLocalMemberAttestations(): Boolean {
        val state = syncDao.state() ?: return false
        val keys = currentKeys() ?: return false
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return false

        val normSpace = state.spaceId.lowercase()
        val normSelf = deviceId.lowercase()
        val now = ProtocolTime.now()
        val nowMs = System.currentTimeMillis()
        val expectedKeys = HashSet<String>()

        val anyQueued = db.inImmediateTransaction {
            var queued = false
            val activePeers = syncDao.activePeers()
            for (peer in activePeers) {
                if (peer.deviceId.equals(normSelf, ignoreCase = true)) continue
                val syncKey = ProtocolCrypto.memberSyncKey(normSpace, peer.deviceId, normSelf)
                expectedKeys += syncKey
                val existing = syncDao.syncItem(syncKey)
                val existingPayload = if (existing != null) syncDao.payload(syncKey) else null
                if (existing != null && existing.prepState == "ready" && existingPayload?.keyEpoch == state.keyEpoch) {
                    continue
                }
                val lamport = nextLamport(now)
                val localSeq = nextLocalSeq(now)
                val itemKey = ProtocolCrypto.itemKey(syncKey, keys.itemKeySecret)
                syncDao.upsertSyncItem(
                    (existing ?: SyncItemEntity(syncKey = syncKey, entityKind = "member", origin = "local", updatedAt = now)).copy(
                        entityKind = "member",
                        itemId = peer.deviceId.lowercase(),
                        itemKey = itemKey,
                        isPresent = true,
                        isSensitive = false,
                        isProtected = true,
                        syncEligible = true,
                        contentVerSeq = lamport,
                        contentVerDevice = normSelf,
                        presenceVerSeq = lamport,
                        presenceVerDevice = normSelf,
                        localSeq = localSeq,
                        payloadUpdatedAtMs = nowMs,
                        prepState = "pending_state",
                        prepError = null,
                        historyBackfill = false,
                        updatedAt = now,
                    ),
                )
                queued = true
            }
            for (sk in syncDao.listMemberSyncKeys()) {
                if (sk !in expectedKeys) syncDao.deleteSyncItem(sk)
            }
            queued
        }
        if (anyQueued) sealPendingItems(limit = 32)
        return anyQueued
    }

    /** 唯一成员背书验签与落库入口（同时供 entity_kind='member' 入站同步、bootstrap.members 与 X-Member-Ticket 调用）。 */
    suspend fun verifyAndApplySignedMember(
        record: SignedMemberRecord,
        allowOverwriteDifferentPin: Boolean = false,
    ): SyncPeerEntity? {
        val state = syncDao.state() ?: return null
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return null
        val normSpace = state.spaceId.lowercase()
        val normTarget = record.deviceId.trim().lowercase()
        val normApprover = record.approverDeviceId.trim().lowercase()
        val normSelf = deviceId.trim().lowercase()
        if (!record.spaceId.trim().equals(normSpace, ignoreCase = true) ||
            record.keyEpoch != state.keyEpoch ||
            !ProtocolValidation.canonicalUuid(normTarget) ||
            !ProtocolValidation.canonicalUuid(normApprover) ||
            normTarget == normApprover ||
            normTarget == normSelf
        ) {
            return null
        }
        val targetPinBytes = runCatching { ProtocolCrypto.decodeBase64Url(record.tlsSpkiSha256) }.getOrNull() ?: return null
        if (targetPinBytes.size != 32) return null

        val approver = syncDao.activePeer(normApprover) ?: return null
        if (!ProtocolCrypto.verifyMemberAdmission(
                spaceId = normSpace,
                keyEpoch = state.keyEpoch,
                targetDeviceId = normTarget,
                targetTlsSpkiSha256 = record.tlsSpkiSha256,
                approverDeviceId = normApprover,
                expectedApproverPin = approver.tlsSpkiSha256,
                approverSpkiDerB64 = record.approverSpkiDer,
                signatureB64 = record.signature,
            )
        ) {
            return null
        }

        val cleanName = record.deviceName.trim().take(80).ifEmpty { normTarget.take(8) }
        val plat = if (record.platform in setOf("macos", "windows", "android")) record.platform else "android"
        val applied = db.inImmediateTransaction {
            val rem = syncDao.removedPeer(normTarget)
            if (rem != null && rem.removedAtMs > 0L && (rem.restoredAtMs == null || rem.removedAtMs > rem.restoredAtMs)) {
                return@inImmediateTransaction null
            }
            val existing = syncDao.peer(normTarget)
            if (existing != null) {
                val samePin = ProtocolCrypto.constantTimeEquals(
                    ProtocolCrypto.decodeBase64Url(existing.tlsSpkiSha256),
                    targetPinBytes,
                )
                if (!samePin && !allowOverwriteDifferentPin) {
                    return@inImmediateTransaction null
                }
                // 已存在、未撤销且指纹与代次均已对齐：跳过冗余写库，避免旧背书覆盖最新设备名或触发无效重刷
                if (samePin && existing.authenticatedEpoch >= state.keyEpoch) {
                    return@inImmediateTransaction null
                }
            }
            val nextPeer = SyncPeerEntity(
                deviceId = normTarget,
                deviceName = cleanName,
                platform = plat,
                tlsSpkiSha256 = record.tlsSpkiSha256,
                authenticatedEpoch = state.keyEpoch,
                lanHost = existing?.lanHost,
                lanPort = existing?.lanPort,
                lastSeenAt = existing?.lastSeenAt,
            )
            syncDao.upsertPeer(nextPeer)
            syncDao.activePeer(normTarget)
        }
        if (applied != null) ensureLocalMemberAttestations()
        return applied
    }

    /** 切换同步空间或同空间重配（100% 保留本地剪贴板历史；跨空间清旧成员，同空间重配保留其他有效成员）。 */
    suspend fun switchSpace(
        spaceId: String,
        spaceName: String,
        keyEpoch: Long,
        groupKey: ByteArray,
        hubToken: String?,
        initialPeer: SyncPeerEntity? = null,
        bootstrapMembers: List<SignedMemberRecord> = emptyList(),
        selfTicketJson: String? = null,
        removedDevices: List<HubRemovedPeerWire> = emptyList(),
    ) {
        require(ProtocolValidation.canonicalUuid(spaceId) && keyEpoch in 1..Int.MAX_VALUE && groupKey.size == 32)
        val normalizedSpaceId = spaceId.lowercase()
        secrets.putEpochSecrets(normalizedSpaceId, keyEpoch, groupKey, hubToken)
        val newKeys = ProtocolCrypto.deriveKeys(groupKey, normalizedSpaceId, keyEpoch)
        db.inImmediateTransaction {
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val existing = syncDao.state()
            val isSameSpace = existing != null && existing.spaceId.equals(normalizedSpaceId, ignoreCase = true)
            if (!isSameSpace) {
                syncDao.switchSpaceState(normalizedSpaceId, spaceName.take(80), keyEpoch, selfTicketJson, now)
                rebuildSpaceIndexInTx(newKeys, clearPeers = true, now = now)
            } else {
                // 同空间重新配对绝不清空其他有效成员与既有同步进度
                if (keyEpoch > existing.keyEpoch) {
                    syncDao.rotateKeyEpoch(normalizedSpaceId, existing.keyEpoch, keyEpoch, now)
                    syncDao.rotatePeerEpochs(existing.keyEpoch, keyEpoch)
                    rebuildSpaceIndexInTx(newKeys, clearPeers = false, now = now)
                }
                if (selfTicketJson != null) {
                    syncDao.setAdmissionTicket(selfTicketJson, now)
                }
            }
            if (initialPeer != null) {
                syncDao.upsertPeer(initialPeer)
                syncDao.restoreRemovedPeer(initialPeer.deviceId.lowercase(), nowMs, now)
            }
        }
        if (removedDevices.isNotEmpty()) {
            val filteredRemoved = removedDevices.filterNot { r ->
                r.deviceId.equals(deviceId, ignoreCase = true) &&
                    (r.restoredAtMs == null || r.removedAtMs > r.restoredAtMs)
            }
            if (filteredRemoved.isNotEmpty()) {
                mergeRemovedPeers(filteredRemoved)
            }
        }
        for (member in bootstrapMembers) {
            verifyAndApplySignedMember(member, allowOverwriteDifferentPin = false)
        }
        ensureLocalMemberAttestations()
    }

    /** 应用云端空间重置屏障：清除云端进度，把当前所有本地条目的 pushed_local_seq 对齐到 local_seq，并将 hub 游标推进到 max(latestSeq, prunedThroughSeq)。 */
    suspend fun applyCloudSpaceReset(
        newResetGeneration: Long,
        latestSeq: Long = 0L,
        prunedThroughSeq: Long = 0L,
    ) = db.inImmediateTransaction {
        val now = ProtocolTime.now()
        val floorSeq = maxOf(latestSeq, prunedThroughSeq)
        syncDao.setSpaceResetGeneration(newResetGeneration, now)
        syncDao.resetAllHubRevs()
        syncDao.markAllHubTargetsReset(now)
        syncDao.resetAllCloudBlobAvailability(now)
        syncDao.upsertCursor(
            SyncTargetCursorEntity(
                targetId = "hub",
                syncedSeq = floorSeq,
                windowHigh = floorSeq,
                catchupBefore = null,
                updatedAt = now,
            ),
        )
    }

    /** 手动触发单通道同步/上传/重试（单通道正交隔离：不推进共享 local_seq，绝不污染另一通道绿标）。 */
    suspend fun requestManualSync(syncKey: String, channel: String) {
        var needsReseal = false
        db.inImmediateTransaction {
            val now = ProtocolTime.now()
            val si = syncDao.syncItem(syncKey) ?: return@inImmediateTransaction
            needsReseal = si.prepState == "failed" || !si.syncEligible
            val effectiveSeq = if (si.localSeq > 0L) si.localSeq else nextLocalSeq(now)
            val nextPrepState = if (needsReseal) "pending_state" else si.prepState
            if (channel == "hub") {
                syncDao.upsertSyncItem(
                    si.copy(
                        localSeq = effectiveSeq,
                        syncEligible = true,
                        cloudBlobPolicy = "requested",
                        prepState = nextPrepState,
                        prepError = null,
                        updatedAt = now,
                    ),
                )
                val oldTarget = syncDao.target(syncKey, "hub")
                val needMetadataRepush = needsReseal || oldTarget == null || oldTarget.confirmedContent == "none" || !oldTarget.lastError.isNullOrEmpty()
                syncDao.upsertTarget(
                    (oldTarget ?: SyncItemTargetEntity(syncKey = syncKey, targetId = "hub", updatedAt = now)).copy(
                        pushedLocalSeq = if (needMetadataRepush) 0L else oldTarget!!.pushedLocalSeq,
                        lastError = null,
                        nextRetryAt = null,
                        updatedAt = now,
                    ),
                )
            } else {
                syncDao.upsertSyncItem(
                    si.copy(
                        localSeq = effectiveSeq,
                        syncEligible = true,
                        prepState = nextPrepState,
                        prepError = null,
                        updatedAt = now,
                    ),
                )
                syncDao.activePeers().forEach { p ->
                    val tid = "peer:${p.deviceId}"
                    val oldTarget = syncDao.target(syncKey, tid)
                    syncDao.upsertTarget(
                        (oldTarget ?: SyncItemTargetEntity(syncKey = syncKey, targetId = tid, updatedAt = now)).copy(
                            pushedLocalSeq = 0L,
                            lastError = null,
                            nextRetryAt = null,
                            updatedAt = now,
                        ),
                    )
                }
            }
        }
        if (needsReseal) sealPendingItems(limit = 4)
    }

    /** 合并全空间设备撤销 CRDT（sync_removed_peers）；返回 true 表示本机已被撤销。 */
    suspend fun mergeRemovedPeers(remoteList: List<HubRemovedPeerWire>): Boolean = db.inImmediateTransaction {
        val now = ProtocolTime.now()
        var localRevoked = false
        for (r in remoteList) {
            val devId = r.deviceId.lowercase()
            val existing = syncDao.removedPeer(devId)
            val mergedRemoved = maxOf(existing?.removedAtMs ?: 0L, r.removedAtMs)
            val mergedRestored = listOfNotNull(existing?.restoredAtMs, r.restoredAtMs).maxOrNull()
            val entity = SyncRemovedPeerEntity(
                deviceId = devId,
                tlsSpkiSha256 = r.tlsSpkiSha256 ?: existing?.tlsSpkiSha256,
                removedAtMs = mergedRemoved,
                restoredAtMs = mergedRestored,
                updatedAt = now,
            )
            syncDao.upsertRemovedPeer(entity)
            if (devId == deviceId.lowercase() && entity.isActivelyRevoked) {
                localRevoked = true
            }
        }
        localRevoked
    }

    suspend fun revokePeer(deviceId: String) {
        db.inImmediateTransaction {
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val existing = syncDao.removedPeer(deviceId)
            val peer = syncDao.peer(deviceId)
            syncDao.upsertRemovedPeer(
                SyncRemovedPeerEntity(
                    deviceId = deviceId,
                    tlsSpkiSha256 = peer?.tlsSpkiSha256 ?: existing?.tlsSpkiSha256,
                    removedAtMs = maxOf(nowMs, (existing?.restoredAtMs ?: 0L) + 1L),
                    restoredAtMs = existing?.restoredAtMs,
                    updatedAt = now,
                ),
            )
        }
        ensureLocalMemberAttestations()
    }

    suspend fun restorePeer(deviceId: String) {
        db.inImmediateTransaction {
            val now = ProtocolTime.now()
            val nowMs = System.currentTimeMillis()
            val existing = syncDao.removedPeer(deviceId) ?: return@inImmediateTransaction
            syncDao.upsertRemovedPeer(
                existing.copy(
                    restoredAtMs = maxOf(nowMs, existing.removedAtMs + 1L),
                    updatedAt = now,
                ),
            )
        }
        ensureLocalMemberAttestations()
    }
}
