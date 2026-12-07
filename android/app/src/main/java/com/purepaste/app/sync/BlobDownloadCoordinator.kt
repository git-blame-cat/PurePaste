package com.purepaste.app.sync

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Log
import com.purepaste.app.clipboard.ClipboardCaptureController
import com.purepaste.app.clipboard.ClipboardPolicy
import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncItemBlobDetail
import com.purepaste.app.storage.SyncItemTargetEntity
import com.purepaste.app.storage.SyncStateEntity
import com.purepaste.app.storage.ThumbnailStore
import com.purepaste.app.storage.inImmediateTransaction
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.ConcurrentHashMap

/** 大文件 / 图片 / 来源图标 Blob 拉取、SAF 零拷贝直写、404 源降级与取消重试协调器（从 PurePasteRuntime 拆出）。 */
internal class BlobDownloadCoordinator(
    private val context: Context,
    private val scope: CoroutineScope,
    private val database: PurePasteDatabase,
    private val syncRepository: SyncRepository,
    private val blobEngine: BlobTransferEngine,
    private val hub: HubClient,
    private val hubRunnerProvider: () -> HubSyncRunner,
    private val lanRunnerProvider: () -> LanSyncRunner,
    private val pinnedLan: PinnedLanClient,
    private val peerDirectory: PeerDirectory,
    private val thumbnailStore: ThumbnailStore,
    private val clipboardProvider: () -> ClipboardCaptureController,
    private val policyProvider: () -> ClipboardPolicy,
    private val deviceId: String,
    private val boundLanPortProvider: () -> Int,
    private val lanEnabledProvider: () -> Boolean,
    private val hubEpochStaleProvider: () -> Boolean,
    private val hubConfigProvider: (SyncStateEntity) -> HubConfig?,
    private val autoDownloadLimitBytesProvider: () -> Long,
    private val isFreshRemoteItem: (ClipboardItemEntity) -> Boolean,
    private val onSyncSingleItemNow: suspend (String, String) -> Pair<Boolean, String>,
    private val wakeLan: () -> Unit,
    private val scheduleCleanup: (forceMeasure: Boolean) -> Unit,
) {
    private val blobPullMutex = Mutex()
    private val activeBlobJobs = ConcurrentHashMap<String, Job>()
    private val optionalIconAttempts = ConcurrentHashMap<String, Int>()

    fun cancelAllJobs() {
        activeBlobJobs.values.forEach { it.cancel() }
        activeBlobJobs.clear()
    }

    fun clearOptionalIconAttempts() = optionalIconAttempts.clear()

    fun clearCompletedTransfers(): Int {
        val before = blobEngine.transfers.value.count { it.state == "completed" }
        blobEngine.clearCompleted()
        return before
    }

    fun isOverAutoDownloadLimit(sizeBytes: Long?): Boolean {
        val size = sizeBytes ?: return false
        val limit = autoDownloadLimitBytesProvider()
        return limit <= 0L || size > limit
    }

    suspend fun remotePrimaryBlobMeta(syncKey: String): SyncItemBlobDetail? =
        database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }

    suspend fun requestRemoteFile(syncKey: String) {
        val si = database.syncDao().syncItem(syncKey) ?: return
        database.syncDao().upsertSyncItem(si.copy(needsBlobPull = true, updatedAt = ProtocolTime.now()))
        database.clipboardDao().updateRemoteFileState(syncKey, "available")
        val job = scope.launch(Dispatchers.IO) {
            runCatching { downloadItemBlobs(syncKey, forceDownload = true) }
                .onFailure {
                    if (it is CancellationException) return@onFailure
                    Log.w("PurePasteBlob", "Manual download failed for $syncKey: ${it.message}")
                    database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                }
        }
        activeBlobJobs[syncKey] = job
    }

    fun cancelTransfer(transferId: String) {
        val target = blobEngine.transfers.value.firstOrNull { it.transferId == transferId } ?: return
        cancelActiveTransferForItem(target.syncKey)
    }

    fun cancelActiveTransferForItem(syncKey: String) {
        activeBlobJobs.remove(syncKey)?.cancel()
        blobEngine.cancelBySyncKey(syncKey)
        // 清零 needs_blob_pull，避免后台队列立刻复活重下
        scope.launch(Dispatchers.IO) {
            runCatching {
                database.syncDao().syncItem(syncKey)?.let { si ->
                    if (si.needsBlobPull) {
                        database.syncDao().upsertSyncItem(si.copy(needsBlobPull = false, updatedAt = ProtocolTime.now()))
                    }
                }
            }
        }
    }

    suspend fun retryTransfer(transferId: String) {
        val target = blobEngine.transfers.value.firstOrNull { it.transferId == transferId } ?: return
        if (target.direction == "download") {
            requestRemoteFile(target.syncKey)
        } else {
            onSyncSingleItemNow(target.syncKey, if (target.sourceKind == "hub") "hub" else "lan")
        }
    }

    /** 定位本地内容文件或外部 SAF URI：若外置文件已被用户在外部删除，自动降级为 external_missing 并恢复可重新下载态。 */
    suspend fun localContentInfo(syncKey: String): LocalContentInfo? {
        val primaryBlob = database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }
        val localPath = primaryBlob?.localPath
        if (primaryBlob != null && primaryBlob.localAvailable && localPath != null && !localPath.startsWith("content://")) {
            if (primaryBlob.isZip) {
                val extracted = BlobTransferEngine.extractedDirForZipBlob(localPath)
                if (extracted.isDirectory) return LocalContentInfo(file = extracted, isZip = true)
            }
            val f = File(localPath)
            if (f.exists()) return LocalContentInfo(file = f, isZip = primaryBlob.isZip)
        }
        val syncItem = database.syncDao().syncItem(syncKey)
        if (syncItem?.localState == "external" && localPath?.startsWith("content://") == true) {
            val uri = Uri.parse(localPath)
            val isTree = DocumentsContract.isTreeUri(uri)
            if (SafFileHelper.isExternalUriReadable(context, uri, isTree)) {
                return LocalContentInfo(file = null, isZip = primaryBlob?.isZip == true, externalUri = uri, isExternalTree = isTree)
            }
            val now = ProtocolTime.now()
            database.inImmediateTransaction {
                val dao = database.syncDao()
                dao.syncItem(syncKey)?.let { si ->
                    dao.upsertSyncItem(si.copy(localState = "external_missing", needsBlobPull = false, updatedAt = now))
                }
                dao.markItemBlobsLocalUnavailable(syncKey, now)
                database.clipboardDao().updateRemoteFileState(syncKey, "available")
            }
            return null
        }
        val item = database.clipboardDao().getBySyncKey(syncKey) ?: return null
        if (item.kind == "image") {
            val imgFile = File(context.filesDir, item.content)
            if (imgFile.isFile) return LocalContentInfo(file = imgFile, isZip = false)
        }
        return null
    }

    /** 将超出阈值的远端大文件直接写入用户通过 SAF 选定的磁盘位置：单文件优先 ParcelFileDescriptor 并发直写（零临时文件、零占用应用空间）。 */
    suspend fun downloadRemoteFileToSaf(syncKey: String, targetUri: Uri, isTree: Boolean): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        val state = syncRepository.activeState()
        val keys = syncRepository.currentKeys() ?: return@withContext false to "空间密钥不可用"
        val blob = database.syncDao().blobsForItem(syncKey).firstOrNull { !it.optional }
            ?: return@withContext false to "未找到远端附件信息"

        if (database.clipboardDao().getBySyncKey(syncKey)?.remoteFileState == "failed") {
            database.clipboardDao().updateRemoteFileState(syncKey, "available")
        }

        if (!isTree && !blob.isZip) {
            val directPfd = runCatching { context.contentResolver.openFileDescriptor(targetUri, "rw") }.getOrNull()
            if (directPfd != null) {
                var succeeded = false
                try {
                    directPfd.use { pfd ->
                        FileOutputStream(pfd.fileDescriptor).channel.use { fc ->
                            val downloaded = downloadBlobFromBestSource(
                                syncKey = syncKey, blob = blob, state = state, keys = keys,
                                forceDownload = true, requireCompleteLanTarget = false,
                            ) { sourceKind, fetchChunk ->
                                blobEngine.downloadBlobDirectToChannel(blob, keys, sourceKind, fc, fetchChunk)
                            } ?: run {
                                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                                return@withContext false to "远端来源暂不可达，请确认对端在线或已上云"
                            }
                            succeeded = true
                            markExternalSafSaved(syncKey, blob.blobId, targetUri, downloaded.second?.let { "peer:$it" })
                            return@withContext true to "已直写保存到所选位置"
                        }
                    }
                } catch (_: CancellationException) {
                    return@withContext false to "已取消下载"
                } catch (err: Throwable) {
                    database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                    return@withContext false to "下载保存失败：${err.message.orEmpty()}"
                } finally {
                    if (!succeeded) runCatching { DocumentsContract.deleteDocument(context.contentResolver, targetUri) }
                }
            }
        }

        var stagedFile: File? = null
        try {
            val downloaded = downloadBlobFromBestSource(
                syncKey = syncKey, blob = blob, state = state, keys = keys,
                forceDownload = true, requireCompleteLanTarget = false,
            ) { sourceKind, fetchChunk ->
                blobEngine.downloadBlob(blob, keys, sourceKind, stageOnly = true, fetchChunk = fetchChunk)
            } ?: run {
                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
                return@withContext false to "远端来源暂不可达，请确认对端在线或已上云"
            }
            stagedFile = downloaded.first
            val result = if (isTree || blob.isZip) {
                SafFileHelper.exportZipToTree(context, stagedFile, targetUri)
            } else {
                SafFileHelper.exportFileToUri(context, stagedFile, targetUri)
            }
            if (result.first) {
                markExternalSafSaved(syncKey, blob.blobId, targetUri, downloaded.second?.let { "peer:$it" })
            } else {
                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
            }
            result
        } catch (_: CancellationException) {
            false to "已取消下载"
        } catch (err: Throwable) {
            database.clipboardDao().updateRemoteFileState(syncKey, "failed")
            false to "下载保存失败：${err.message.orEmpty()}"
        } finally {
            stagedFile?.delete()
        }
    }

    suspend fun processBlobQueues() = blobPullMutex.withLock {
        if (!hubEpochStaleProvider()) {
            hubRunnerProvider().processHubBlobUploads()
        }
        val needPullItems = database.syncDao().itemsNeedingBlobPull(limit = 32)
        for (si in needPullItems) {
            runCatching { downloadItemBlobs(si.syncKey, forceDownload = false) }
        }
        // 装饰性可选来源图标独立后台尽力补图：每 blobId 最多尝试 2 次，绝不触发自动写回或修改主条目状态
        processOptionalIconDownloads()
    }

    suspend fun finalizeDownloadedItemIfReady(syncKey: String, autoWriteIfEnabled: Boolean) {
        val reqBlobs = database.syncDao().blobsForItem(syncKey).filter { !it.optional }
        if (reqBlobs.isNotEmpty() && reqBlobs.any { !it.localAvailable }) return
        val item = database.clipboardDao().getBySyncKey(syncKey) ?: return
        val primary = reqBlobs.firstOrNull()
        val now = ProtocolTime.now()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            dao.syncItem(syncKey)?.let { si ->
                dao.upsertSyncItem(si.copy(needsBlobPull = false, localState = "managed", updatedAt = now))
            }
            if (item.kind == "image" && primary?.localPath != null) {
                val rel = File(primary.localPath).relativeTo(context.filesDir).path
                database.clipboardDao().updateLocalContentReady(syncKey, rel, item.fileTypes)
            } else {
                database.clipboardDao().updateRemoteFileState(syncKey, null)
            }
        }
        val refreshed = database.clipboardDao().getBySyncKey(syncKey) ?: return
        val canAutoWrite = autoWriteIfEnabled && isFreshRemoteItem(refreshed) && policyProvider().autoWriteClipboard
        if (refreshed.kind == "image") {
            val imgFile = File(context.filesDir, refreshed.content)
            if (imgFile.isFile) {
                runCatching { thumbnailStore.ensureImageThumbnail(refreshed, Uri.fromFile(imgFile)) }
                if (canAutoWrite) clipboardProvider().writeImage(refreshed)
            }
        } else if (refreshed.kind == "files" && canAutoWrite) {
            localContentInfo(syncKey)?.file?.takeIf(File::exists)?.let { clipboardProvider().writeFiles(refreshed, it) }
        }
        scheduleCleanup(true)
    }

    private suspend fun processOptionalIconDownloads() {
        val state = syncRepository.activeState()
        val keys = syncRepository.currentKeys() ?: return
        val icons = database.syncDao().pendingOptionalIconDownloads(limit = 8)
        for (blob in icons) {
            val tries = optionalIconAttempts[blob.blobId] ?: 0
            if (tries >= 2) continue
            optionalIconAttempts[blob.blobId] = tries + 1
            var ok = false
            if (lanEnabledProvider()) {
                val completeTargets = database.syncDao().completeTargetIds(blob.syncKey).toSet()
                for (peer in database.syncDao().activePeers()) {
                    if ("peer:${peer.deviceId}" !in completeTargets) continue
                    val (host, port) = peerDirectory.endpointFor(peer.deviceId) ?: continue
                    val res = runCatching {
                        blobEngine.downloadBlob(blob, keys, "lan") { idx, onDelta ->
                            fetchLanBlobChunk(host, port, peer.tlsSpkiSha256, state, keys, blob.syncKey, blob.blobId, idx, trackCall = false, onDelta = onDelta)
                        }
                    }
                    if (res.isSuccess) { ok = true; break }
                }
            }
            if (!ok && !hubEpochStaleProvider() && hubConfigProvider(state) != null && blob.cloudAvailable) {
                val res = runCatching {
                    blobEngine.downloadBlob(blob, keys, "hub") { idx, onDelta ->
                        hub.getBlobChunk(blob.blobId, idx, onBytesRead = onDelta)
                    }
                }
                if (res.isSuccess) {
                    ok = true
                } else if ((res.exceptionOrNull() as? ProtocolFailure)?.code == "blob_not_found") {
                    database.syncDao().setBlobCloudAvailable(blob.blobId, false, ProtocolTime.now())
                }
            }
            if (ok) optionalIconAttempts.remove(blob.blobId)
        }
    }

    private suspend fun downloadItemBlobs(syncKey: String, forceDownload: Boolean) {
        val state = syncRepository.activeState()
        val keys = syncRepository.currentKeys() ?: return
        val blobs = database.syncDao().blobsForItem(syncKey).filter { !it.optional }
        if (blobs.isEmpty()) return
        val autoDownLimit = autoDownloadLimitBytesProvider()
        var downloadedPrimary = false

        for (blob in blobs) {
            if (blob.localAvailable) continue
            val eligibleAuto = (blob.role == "image" && blob.plaintextBytes <= INLINE_BLOB_LIMIT_BYTES) ||
                (autoDownLimit > 0L && blob.plaintextBytes <= autoDownLimit)
            if (!forceDownload && !eligibleAuto) continue

            val downloaded = downloadBlobFromBestSource(
                syncKey = syncKey, blob = blob, state = state, keys = keys,
                forceDownload = forceDownload, requireCompleteLanTarget = !forceDownload,
            ) { sourceKind, fetchChunk ->
                blobEngine.downloadBlob(blob, keys, sourceKind, fetchChunk = fetchChunk)
            }
            if (downloaded != null) {
                downloadedPrimary = true
                downloaded.second?.let { peerId -> recordAndSendLanCompleteAck(syncKey, peerId) }
            } else {
                val curState = database.clipboardDao().getBySyncKey(syncKey)?.remoteFileState
                if (curState != "failed") {
                    database.clipboardDao().updateRemoteFileState(syncKey, if (forceDownload) "failed" else "available")
                }
            }
        }
        if (downloadedPrimary) finalizeDownloadedItemIfReady(syncKey, !forceDownload)
    }

    private suspend fun recordAndSendLanCompleteAck(syncKey: String, peerId: String) {
        val targetId = "peer:$peerId"
        val now = ProtocolTime.now()
        val dao = database.syncDao()
        val existing = dao.target(syncKey, targetId)
        val curLocalSeq = dao.syncItem(syncKey)?.localSeq ?: 0L
        dao.upsertTarget(
            existing?.copy(
                confirmedContent = "complete",
                pushedLocalSeq = maxOf(existing.pushedLocalSeq, curLocalSeq),
                pendingCompleteAck = true,
                updatedAt = now,
            ) ?: SyncItemTargetEntity(
                syncKey = syncKey,
                targetId = targetId,
                confirmedContent = "complete",
                pushedLocalSeq = curLocalSeq,
                remoteSeq = 0L,
                pendingCompleteAck = true,
                lastError = null,
                attempts = 0,
                nextRetryAt = null,
                updatedAt = now,
            ),
        )
        if (!lanRunnerProvider().sendCompleteAckNow(peerId, syncKey)) wakeLan()
    }

    private suspend fun markExternalSafSaved(syncKey: String, blobId: String, targetUri: Uri, lanPeerTargetId: String?) {
        runCatching { context.contentResolver.takePersistableUriPermission(targetUri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        val now = ProtocolTime.now()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            dao.syncItem(syncKey)?.let { si ->
                dao.upsertSyncItem(si.copy(needsBlobPull = false, localState = "external", updatedAt = now))
            }
            dao.setBlobExternalUri(syncKey, blobId, targetUri.toString(), now)
            database.clipboardDao().updateRemoteFileState(syncKey, null)
        }
        lanPeerTargetId?.removePrefix("peer:")?.takeIf(String::isNotBlank)?.let { peerId ->
            recordAndSendLanCompleteAck(syncKey, peerId)
        }
    }

    private suspend fun hasOtherAvailableCompleteSource(syncKey: String, blobId: String, excludeTargetId: String): Boolean {
        for (tid in database.syncDao().completeTargetIds(syncKey)) {
            if (tid == excludeTargetId) continue
            if (tid == "hub") {
                if (!hubEpochStaleProvider() && database.syncDao().blobMeta(blobId)?.cloudAvailable == true) return true
            } else if (tid.startsWith("peer:")) {
                if (peerDirectory.endpointFor(tid.removePrefix("peer:")) != null) return true
            }
        }
        return false
    }

    private fun fetchLanBlobChunk(
        host: String,
        port: Int,
        spki: String,
        state: SyncStateEntity,
        keys: DerivedKeys,
        syncKey: String,
        blobId: String,
        idx: Int,
        trackCall: Boolean = true,
        onDelta: (Int) -> Unit,
    ): DownloadedBlobChunk {
        val client = pinnedLan.client(host, spki)
        return pinnedLan.request(
            client, "GET", "https://$host:$port/lan/v3/blobs/$blobId/chunks/$idx",
            deviceId, state.spaceId, state.keyEpoch, keys, lanPort = boundLanPortProvider(),
            onCallCreated = if (trackCall) ({ call -> blobEngine.trackCall(syncKey, call) }) else null,
        ).use { resp ->
            if (resp.code == 404) throw ProtocolFailure("blob_not_found")
            if (!resp.isSuccessful) throw ProtocolFailure("lan_blob_get_${resp.code}")
            val declaredLen = resp.header("X-Chunk-Length")?.toIntOrNull()
            val stream = resp.body?.byteStream() ?: throw ProtocolFailure("empty_chunk")
            val bytes = BlobTransferEngine.readStreamWithProgress(stream, declaredLen ?: -1, onDelta)
            DownloadedBlobChunk(
                bytes = bytes,
                declaredLength = declaredLen ?: bytes.size,
                declaredSha256 = resp.header("X-Chunk-Sha256").orEmpty().lowercase(),
            )
        }
    }

    private suspend fun handleBlobSource404(syncKey: String, blobId: String, sourceTargetId: String) {
        val ts = ProtocolTime.now()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            if (sourceTargetId == "hub") {
                dao.setBlobCloudAvailable(blobId, false, ts)
                dao.downgradeCloudEvictedBlob(blobId, ts)
            }
            dao.target(syncKey, sourceTargetId)?.let { t ->
                dao.upsertTarget(t.copy(confirmedContent = "metadata", updatedAt = ts))
            }
            if (!hasOtherAvailableCompleteSource(syncKey, blobId, sourceTargetId)) {
                dao.syncItem(syncKey)?.let { si ->
                    dao.upsertSyncItem(si.copy(needsBlobPull = false, updatedAt = ts))
                }
                database.clipboardDao().updateRemoteFileState(syncKey, "failed")
            }
        }
    }

    private suspend fun <T> downloadBlobFromBestSource(
        syncKey: String,
        blob: SyncItemBlobDetail,
        state: SyncStateEntity,
        keys: DerivedKeys,
        forceDownload: Boolean,
        requireCompleteLanTarget: Boolean,
        execute: suspend (sourceKind: String, fetchChunk: suspend (Int, (Int) -> Unit) -> DownloadedBlobChunk) -> T,
    ): Pair<T, String?>? {
        if (lanEnabledProvider()) {
            val completeTargets = database.syncDao().completeTargetIds(syncKey).toSet()
            for (peer in database.syncDao().activePeers()) {
                val tid = "peer:${peer.deviceId}"
                if (requireCompleteLanTarget && tid !in completeTargets) continue
                if (!requireCompleteLanTarget && completeTargets.isNotEmpty() && tid !in completeTargets) continue
                val (host, port) = peerDirectory.endpointFor(peer.deviceId) ?: continue
                val res = runCatching {
                    execute("lan") { idx, onDelta ->
                        fetchLanBlobChunk(host, port, peer.tlsSpkiSha256, state, keys, syncKey, blob.blobId, idx, onDelta = onDelta)
                    }
                }
                val err = res.exceptionOrNull()
                if (err is CancellationException) throw err
                if (res.isSuccess) return res.getOrThrow() to peer.deviceId
                if ((err as? ProtocolFailure)?.code == "blob_not_found") {
                    handleBlobSource404(syncKey, blob.blobId, tid)
                }
            }
        }
        if (!hubEpochStaleProvider() && hubConfigProvider(state) != null && (blob.cloudAvailable || forceDownload)) {
            val res = runCatching {
                execute("hub") { idx, onDelta ->
                    hub.getBlobChunk(blob.blobId, idx, onCallCreated = { call -> blobEngine.trackCall(syncKey, call) }, onBytesRead = onDelta)
                }
            }
            val err = res.exceptionOrNull()
            if (err is CancellationException) throw err
            if (res.isSuccess) return res.getOrThrow() to null
            if ((err as? ProtocolFailure)?.code == "blob_not_found") {
                handleBlobSource404(syncKey, blob.blobId, "hub")
            }
            if (forceDownload && err != null) throw err
        }
        return null
    }
}
