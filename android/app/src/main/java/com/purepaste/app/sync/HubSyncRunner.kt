package com.purepaste.app.sync

import android.util.Log
import com.purepaste.app.BuildConfig
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncItemBlobDetail
import com.purepaste.app.storage.SyncItemEntity
import com.purepaste.app.storage.SyncItemTargetEntity
import com.purepaste.app.storage.SyncStateEntity
import com.purepaste.app.storage.SyncTargetCursorEntity
import com.purepaste.app.storage.inImmediateTransaction
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Go Hub v3 双向同步与纯 Blob 上传执行器（从 PurePasteRuntime 拆出）。 */
internal class HubSyncRunner(
    private val database: PurePasteDatabase,
    private val syncRepository: SyncRepository,
    private val blobEngine: BlobTransferEngine,
    private val hub: HubClient,
    private val hubManagement: HubManagementClient,
    private val deviceId: String,
    private val deviceNameProvider: () -> String,
    private val localSpkiProvider: () -> String,
    private val hubConfigProvider: (SyncStateEntity) -> HubConfig?,
    private val allowSensitiveProvider: () -> Boolean,
    private val autoUploadLimitBytesProvider: () -> Long,
    private val autoDownloadLimitBytesProvider: () -> Long,
    private val onRemoteItemMerged: suspend (RemoteMergeOutcome) -> Unit,
    private val onLocalDeviceRevoked: suspend () -> Unit,
    private val onHubEpochStale: suspend () -> Unit = {},
    private val wakeHub: () -> Unit,
    private val wakeLan: () -> Unit,
    private val wakeBlobs: () -> Unit,
    private val onShareRelaySweep: () -> Unit = {},
) {
    private val hubSyncMutex = Mutex()
    @Volatile private var lastObservedRemovedAtMs: Long = 0L

    fun resetObservedRemovedCursor() {
        lastObservedRemovedAtMs = 0L
    }

    suspend fun handleHubHello(hello: HubHelloInfo) {
        val localMaxRemoved = database.syncDao().listRemovedPeers()
            .maxOfOrNull { maxOf(it.removedAtMs, it.restoredAtMs ?: 0L) } ?: 0L
        if (localMaxRemoved > lastObservedRemovedAtMs) {
            lastObservedRemovedAtMs = localMaxRemoved
        }
        val state = syncRepository.activeState()
        if (hello.spaceResetGeneration > state.spaceResetGeneration) {
            syncRepository.applyCloudSpaceReset(
                newResetGeneration = hello.spaceResetGeneration,
                latestSeq = hello.latestSeq,
                prunedThroughSeq = hello.prunedThroughSeq,
            )
        } else {
            // 若云端换库/重建导致 latestSeq 低于本地游标，先复位游标再唤醒 HTTP 补拉全量云端记录
            hubSyncMutex.withLock {
                val cursorRow = database.syncDao().cursor("hub")
                val cursor = SyncWindowCursor(
                    syncedSeq = cursorRow?.syncedSeq ?: 0L,
                    windowHigh = cursorRow?.windowHigh ?: 0L,
                    catchupBefore = cursorRow?.catchupBefore,
                )
                if (cursor.rewindIfRegressed(hello.latestSeq, hello.prunedThroughSeq)) {
                    database.syncDao().upsertCursor(
                        SyncTargetCursorEntity(
                            targetId = "hub",
                            syncedSeq = cursor.syncedSeq,
                            windowHigh = cursor.windowHigh,
                            catchupBefore = cursor.catchupBefore,
                            updatedAt = ProtocolTime.now(),
                        ),
                    )
                }
            }
        }
        // 每次 WS 握手/重连都重探 /v3/health 刷新服务端能力位（对齐 Windows / macOS，防止服务端原地升级后能力位长期滞后）
        runCatching { hub.health() }
        runCatching { hubManagement.refreshCurrentDevice(deviceNameProvider(), BuildConfig.VERSION_NAME) }
            .onFailure { err ->
                when ((err as? ProtocolFailure)?.code) {
                    "device_revoked" -> {
                        onLocalDeviceRevoked()
                        return
                    }
                    "key_epoch_mismatch" -> {
                        onHubEpochStale()
                        return
                    }
                }
            }
        wakeHub()
        wakeBlobs()
    }

    suspend fun handleHubWsChange(change: HubWsChange) = hubSyncMutex.withLock {
        val cursorRow = database.syncDao().cursor("hub")
        val cursor = SyncWindowCursor(
            syncedSeq = cursorRow?.syncedSeq ?: 0L,
            windowHigh = cursorRow?.windowHigh ?: 0L,
            catchupBefore = cursorRow?.catchupBefore,
        )
        val autoDownLimit = autoDownloadLimitBytesProvider()
        var maxInlineSeq: Long? = null
        var needRepushAny = false
        val inlineMembers = mutableListOf<HubSyncPulledItem>()
        for (pulled in change.inlineItems) {
            if (pulled.entityKind == "member") {
                inlineMembers += pulled
                continue
            }
            runCatching {
                val outcome = syncRepository.mergePulledWire(pulled, "hub", includeHubRev = true, autoDownloadLimitBytes = autoDownLimit)
                if (outcome != null) {
                    if (outcome.needRepush) needRepushAny = true
                    onRemoteItemMerged(outcome)
                }
                maxInlineSeq = maxOf(maxInlineSeq ?: 0L, pulled.seq)
            }
        }
        if (inlineMembers.isNotEmpty()) {
            inlineMembers.sortBy { it.seq }
            applyMemberFixedPoint(inlineMembers) { pulled ->
                runCatching {
                    val outcome = syncRepository.mergePulledWire(pulled, "hub", includeHubRev = true, autoDownloadLimitBytes = autoDownLimit)
                    maxInlineSeq = maxOf(maxInlineSeq ?: 0L, pulled.seq)
                    if (outcome != null && outcome.changed) {
                        onRemoteItemMerged(outcome)
                        true
                    } else {
                        false
                    }
                }.getOrDefault(false)
            }
        }
        val needPull = cursor.applyWsInlineChange(change.cursorFromSeq, change.latestSeq, change.prunedThroughSeq, maxInlineSeq)
        database.syncDao().upsertCursor(
            SyncTargetCursorEntity(
                targetId = "hub",
                syncedSeq = cursor.syncedSeq,
                windowHigh = cursor.windowHigh,
                catchupBefore = cursor.catchupBefore,
                updatedAt = ProtocolTime.now(),
            ),
        )
        if (needPull || needRepushAny || change.latestRemovedAtMs > lastObservedRemovedAtMs) wakeHub()
        if (needRepushAny) wakeLan()
        wakeBlobs()
    }

    suspend fun syncHubOnce() = hubSyncMutex.withLock {
        val state = syncRepository.activeState()
        if (hubConfigProvider(state) == null) return
        val keys = syncRepository.currentKeys() ?: return
        syncRepository.sealPendingItems(limit = 64)

        val allowSensitive = allowSensitiveProvider()
        val autoDownLimit = autoDownloadLimitBytesProvider()
        val includeMembers = hub.supportsMemberEntity()
        for (round in 0 until 20) {
            val curState = syncRepository.activeState()
            val now = ProtocolTime.now()
            val cursorRow = database.syncDao().cursor("hub")
            val cursor = SyncWindowCursor(
                syncedSeq = cursorRow?.syncedSeq ?: 0L,
                windowHigh = cursorRow?.windowHigh ?: 0L,
                catchupBefore = cursorRow?.catchupBefore,
            )

            val toPush = database.syncDao().itemsToPush("hub", curState.keyEpoch, allowSensitive, now, limit = 100, includeMembers = includeMembers)
            val pushByItemKey = LinkedHashMap<String, Pair<SyncItemEntity, List<SyncItemBlobDetail>>>()
            val pushWires = mutableListOf<HubSyncPushItem>()
            for (si in toPush) {
                val payload = database.syncDao().payload(si.syncKey) ?: continue
                val itemKey = si.itemKey ?: ProtocolCrypto.itemKey(si.syncKey, keys.itemKeySecret)
                val blobs = database.syncDao().blobsForItem(si.syncKey)
                pushByItemKey[itemKey] = si to blobs
                pushWires += HubSyncPushItem(
                    itemKey = itemKey,
                    entityKind = si.entityKind,
                    keyEpoch = curState.keyEpoch.toInt(),
                    expectedHubRev = si.hubRev,
                    deleted = payload.sealedDeleted,
                    protected = payload.sealedProtected,
                    blobIds = if (payload.sealedDeleted) emptyList() else blobs.map { it.blobId }.sorted(),
                    requiredBlobIds = if (payload.sealedDeleted) emptyList() else blobs.filter { !it.optional }.map { it.blobId }.sorted(),
                    envelope = ProtocolCrypto.base64Url(payload.envelope),
                    envelopeSha256 = payload.envelopeSha256,
                )
            }

            val removedWires = database.syncDao().listRemovedPeers().map {
                HubRemovedPeerWire(it.deviceId, it.tlsSpkiSha256, it.removedAtMs, it.restoredAtMs)
            }

            val resp = try {
                hub.sync(
                    HubSyncRequest(
                        protocolVersion = 3,
                        cryptoProfile = 1,
                        spaceId = curState.spaceId,
                        keyEpoch = curState.keyEpoch.toInt(),
                        deviceId = deviceId,
                        deviceName = deviceNameProvider(),
                        platform = "android",
                        appVersion = BuildConfig.VERSION_NAME,
                        tlsSpkiSha256 = localSpkiProvider(),
                        spaceResetGeneration = curState.spaceResetGeneration,
                        pushItems = pushWires,
                        pull = SyncPullWindow(
                            afterSeq = cursor.syncedSeq,
                            beforeSeq = cursor.catchupBefore,
                            limit = 100,
                        ),
                        removedDevices = removedWires,
                    ),
                )
            } catch (err: ProtocolFailure) {
                when (err.code) {
                    "device_revoked" -> {
                        onLocalDeviceRevoked()
                        return
                    }
                    "key_epoch_mismatch" -> {
                        onHubEpochStale()
                        return
                    }
                    "invalid_hub_token", "invalid_hub_identity" -> return
                }
                throw err
            }

            if (resp.resetRequired || resp.spaceResetGeneration > curState.spaceResetGeneration) {
                syncRepository.applyCloudSpaceReset(
                    newResetGeneration = resp.spaceResetGeneration,
                    latestSeq = resp.latestSeq,
                    prunedThroughSeq = resp.prunedThroughSeq,
                )
                return
            }

            // 1. 处理 accepted / rejected
            database.inImmediateTransaction {
                val dao = database.syncDao()
                val ts = ProtocolTime.now()
                for (acc in resp.accepted) {
                    val (si, blobs) = pushByItemKey[acc.itemKey] ?: continue
                    val availableSet = acc.availableBlobIds.toSet()
                    blobs.forEach { b ->
                        val nowAvail = b.blobId in availableSet
                        dao.setBlobCloudAvailable(b.blobId, nowAvail, ts)
                        if (b.cloudAvailable && !nowAvail) {
                            dao.downgradeCloudEvictedBlob(b.blobId, ts)
                        }
                    }
                    val reqBlobs = blobs.filter { !it.optional }
                    val confirmed = if (!si.isPresent || reqBlobs.isEmpty() || reqBlobs.all { it.blobId in availableSet }) {
                        "complete"
                    } else {
                        "metadata"
                    }
                    // Hub 权威 hub_rev 直接覆写（不做 maxOf），避免云端重置或淘汰重建后卡死
                    dao.upsertSyncItem(si.copy(hubRev = acc.hubRev, updatedAt = ts))
                    val oldT = dao.target(si.syncKey, "hub")
                    dao.upsertTarget(
                        SyncItemTargetEntity(
                            syncKey = si.syncKey,
                            targetId = "hub",
                            confirmedContent = confirmed,
                            pushedLocalSeq = maxOf(oldT?.pushedLocalSeq ?: 0L, si.localSeq),
                            remoteSeq = maxOf(oldT?.remoteSeq ?: 0L, acc.seq),
                            lastError = null,
                            attempts = 0,
                            nextRetryAt = null,
                            updatedAt = ts,
                        ),
                    )
                    if (confirmed == "complete") onShareRelaySweep()
                }
                for (rej in resp.rejected) {
                    val (si, _) = pushByItemKey[rej.itemKey] ?: continue
                    if (rej.code in PERMANENT_REJECT_CODES) {
                        // 永久性 4xx 直接将单条隔离至 prep_state='failed'，退出推送循环避免死重试
                        dao.upsertSyncItem(
                            si.copy(
                                prepState = "failed",
                                prepError = rej.code,
                                updatedAt = ts,
                            ),
                        )
                        continue
                    }
                    val oldT = dao.target(si.syncKey, "hub")
                    val attempts = (oldT?.attempts ?: 0) + 1
                    val backoffs = longArrayOf(2, 5, 15, 30, 60, 300)
                    val retryAt = ProtocolTime.plusSeconds(ts, backoffs[minOf(attempts - 1, backoffs.lastIndex)])
                    dao.upsertTarget(
                        (oldT ?: SyncItemTargetEntity(si.syncKey, "hub", updatedAt = ts)).copy(
                            lastError = rej.code,
                            attempts = attempts,
                            nextRetryAt = retryAt,
                            updatedAt = ts,
                        ),
                    )
                }
            }

            // 2. 处理 CAS 冲突
            var needRepushFromInbound = false
            var decodeFailedAny = false
            for (conflict in resp.conflicts) {
                runCatching {
                    val outcome = syncRepository.mergePulledWire(conflict.current, "hub", includeHubRev = true, autoDownloadLimitBytes = autoDownLimit)
                    if (outcome != null) {
                        if (outcome.needRepush) needRepushFromInbound = true
                        onRemoteItemMerged(outcome)
                    }
                }.onFailure { decodeFailedAny = true }
            }

            // 3. 处理拉取条目（同批 member 按 seq 升序做轻量不动点收敛，防止多跳背书倒序漏加）
            val pulledMembers = mutableListOf<HubSyncPulledItem>()
            for (pulled in resp.pullItems) {
                if (pulled.entityKind == "member") {
                    pulledMembers += pulled
                    continue
                }
                runCatching {
                    val outcome = syncRepository.mergePulledWire(pulled, "hub", includeHubRev = true, autoDownloadLimitBytes = autoDownLimit)
                    if (outcome != null) {
                        if (outcome.needRepush) needRepushFromInbound = true
                        onRemoteItemMerged(outcome)
                    }
                }.onFailure { err ->
                    Log.w("PurePasteSync", "Hub pull item ${pulled.itemKey} skipped: ${err.message}")
                }
            }
            if (pulledMembers.isNotEmpty()) {
                pulledMembers.sortBy { it.seq }
                applyMemberFixedPoint(pulledMembers) { pulled ->
                    runCatching {
                        val outcome = syncRepository.mergePulledWire(pulled, "hub", includeHubRev = true, autoDownloadLimitBytes = autoDownLimit)
                        if (outcome != null && outcome.changed) {
                            onRemoteItemMerged(outcome)
                            true
                        } else {
                            false
                        }
                    }.onFailure { err ->
                        Log.w("PurePasteSync", "Hub pull member ${pulled.itemKey} skipped: ${err.message}")
                    }.getOrDefault(false)
                }
            }

            // 4. 合并设备撤销 CRDT + 推进三元拉取窗口
            if (resp.removedDevices.isNotEmpty() && syncRepository.mergeRemovedPeers(resp.removedDevices)) {
                onLocalDeviceRevoked()
                return
            }
            val observedRemoved = maxOf(
                resp.latestRemovedAtMs,
                resp.removedDevices.maxOfOrNull { maxOf(it.removedAtMs, it.restoredAtMs ?: 0L) } ?: 0L,
            )
            if (observedRemoved > lastObservedRemovedAtMs) {
                lastObservedRemovedAtMs = observedRemoved
            }
            val rewound = cursor.applyPullResponse(resp.preWriteLatestSeq, resp.prunedThroughSeq, resp.hasMore, resp.nextBeforeSeq, resp.latestSeq)
            database.syncDao().upsertCursor(
                SyncTargetCursorEntity(
                    targetId = "hub",
                    syncedSeq = cursor.syncedSeq,
                    windowHigh = cursor.windowHigh,
                    catchupBefore = cursor.catchupBefore,
                    updatedAt = ProtocolTime.now(),
                ),
            )

            if (resp.conflicts.isNotEmpty() || needRepushFromInbound) {
                syncRepository.sealPendingItems(limit = 64)
            }
            if (needRepushFromInbound) wakeLan()
            wakeBlobs()
            if (decodeFailedAny) break
            val hasMorePush = database.syncDao().itemsToPush("hub", curState.keyEpoch, allowSensitive, ProtocolTime.now(), limit = 1, includeMembers = includeMembers).isNotEmpty()
            if (!rewound && !resp.hasMore && cursor.catchupBefore == null && cursor.syncedSeq >= resp.latestSeq && resp.conflicts.isEmpty() && !needRepushFromInbound && !hasMorePush) break
        }
    }

    /** 纯 Blob 队列上传（直接从 sync_item_blobs JOIN sync_items 筛选，彻底消除纯文本条目的饥饿问题）。 */
    suspend fun processHubBlobUploads() {
        val state = syncRepository.activeState()
        if (hubConfigProvider(state) == null) return
        val keys = syncRepository.currentKeys() ?: return
        val allowSensitive = allowSensitiveProvider()
        val autoLimitBytes = autoUploadLimitBytesProvider()

        val rawPending = database.syncDao().pendingHubBlobUploads(allowSensitive, limit = 32)
        if (rawPending.isEmpty()) return

        val candidateBlobs = mutableListOf<SyncItemBlobDetail>()
        val missingBlobs = mutableListOf<SyncItemBlobDetail>()
        val touchedSyncKeys = linkedSetOf<String>()
        for (b in rawPending) {
            val si = database.syncDao().syncItem(b.syncKey) ?: continue
            val shouldUpload = si.cloudBlobPolicy == "requested" ||
                b.role == "source_icon" ||
                (b.role == "image" && b.plaintextBytes <= INLINE_BLOB_LIMIT_BYTES) ||
                (si.cloudBlobPolicy == "auto" && autoLimitBytes > 0L && b.plaintextBytes <= autoLimitBytes)
            if (shouldUpload) {
                if (blobEngine.isLocalBlobReadable(b)) {
                    candidateBlobs += b
                    touchedSyncKeys += b.syncKey
                } else {
                    missingBlobs += b
                }
            }
        }
        if (missingBlobs.isNotEmpty()) blobEngine.markBlobsLocalUnavailable(missingBlobs)
        if (candidateBlobs.isEmpty()) return

        val (present, missing) = runCatching { hub.checkBlobs(candidateBlobs.map { it.blobId }.distinct()) }
            .getOrElse { emptySet<String>() to candidateBlobs.map { it.blobId }.toSet() }
        val now = ProtocolTime.now()
        for (id in present) database.syncDao().setBlobCloudAvailable(id, true, now)
        for (b in candidateBlobs) {
            if (b.blobId in missing) {
                val res = runCatching { blobEngine.uploadBlobToHub(b, keys, hub) }
                val err = res.exceptionOrNull()
                if (err != null) {
                    when ((err as? ProtocolFailure)?.code) {
                        "device_revoked" -> {
                            onLocalDeviceRevoked()
                            return
                        }
                        "key_epoch_mismatch" -> {
                            onHubEpochStale()
                            return
                        }
                        "blob_source_missing" -> blobEngine.markBlobsLocalUnavailable(listOf(b))
                        else -> Log.w("PurePasteBlob", "Hub upload failed ${b.blobId}: ${err.message}")
                    }
                    continue
                }
                val bumpedSeq = res.getOrDefault(0L)
                if (bumpedSeq > 0L) {
                    hubSyncMutex.withLock {
                        val cur = database.syncDao().cursor("hub")
                        // 仅当窗口闭合且 bumpedSeq 紧邻当前 syncedSeq（无夹杂他端写入）时顺手推进，严禁跳号丢数据
                        if (cur != null && cur.catchupBefore == null && bumpedSeq == cur.syncedSeq + 1L) {
                            database.syncDao().upsertCursor(
                                cur.copy(
                                    syncedSeq = bumpedSeq,
                                    windowHigh = maxOf(cur.windowHigh, bumpedSeq),
                                    updatedAt = ProtocolTime.now(),
                                ),
                            )
                        }
                    }
                }
            }
        }
        var anyHubCompleted = false
        for (syncKey in touchedSyncKeys) {
            val reqBlobs = database.syncDao().blobsForItem(syncKey).filter { !it.optional }
            if (reqBlobs.isNotEmpty() && reqBlobs.all { it.cloudAvailable }) {
                val old = database.syncDao().target(syncKey, "hub")
                if (old != null && old.confirmedContent != "complete") {
                    database.syncDao().upsertTarget(old.copy(confirmedContent = "complete", lastError = null, updatedAt = ProtocolTime.now()))
                    anyHubCompleted = true
                }
            }
        }
        if (anyHubCompleted) onShareRelaySweep()
    }

    companion object {
        private val PERMANENT_REJECT_CODES = setOf(
            "payload_too_large", "invalid_envelope", "invalid_item_key",
            "invalid_entity_kind", "invalid_hub_rev", "invalid_group_protection",
            "invalid_blob_list", "invalid_blob_id", "invalid_envelope_sha256",
            "invalid_envelope_header", "envelope_sha256_mismatch",
        )
    }
}
