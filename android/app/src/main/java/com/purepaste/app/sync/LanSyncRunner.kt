package com.purepaste.app.sync

import android.util.Log
import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncItemEntity
import com.purepaste.app.storage.SyncItemTargetEntity
import com.purepaste.app.storage.SyncPeerEntity
import com.purepaste.app.storage.SyncTargetCursorEntity
import com.purepaste.app.storage.inImmediateTransaction
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap

/** LAN v3 HTTP/1.1 Keep-Alive 双向同步与被动分块服务执行器（从 PurePasteRuntime 拆出）。 */
internal class LanSyncRunner(
    private val database: PurePasteDatabase,
    private val syncRepository: SyncRepository,
    private val blobEngine: BlobTransferEngine,
    private val secrets: KeystoreSecretStore,
    private val pinnedLan: PinnedLanClient,
    private val peerDirectory: PeerDirectory,
    private val deviceId: String,
    private val deviceNameProvider: () -> String,
    private val boundLanPortProvider: () -> Int,
    private val allowSensitiveProvider: () -> Boolean,
    private val autoDownloadLimitBytesProvider: () -> Long,
    private val finalizeDownloadedItemIfReady: suspend (String, Boolean) -> Unit,
    private val onRemoteItemMerged: suspend (RemoteMergeOutcome) -> Unit,
    private val onLocalDeviceRevoked: suspend () -> Unit,
    private val wakeHub: () -> Unit,
    private val wakeLan: () -> Unit,
    private val wakeBlobs: () -> Unit,
    private val onShareRelaySweep: () -> Unit = {},
) {
    private val peerSyncLocks = ConcurrentHashMap<String, Mutex>()

    suspend fun handleLanAcksInbound(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        val ackReq = ProtocolJson.codec.decodeFromString<LanAcksRequest>(request.body.decodeToString())
        require(ackReq.protocolVersion == 3) { "unsupported_protocol_version" }
        val targetId = "peer:${peer.deviceId}"
        val ts = ProtocolTime.now()
        val completedSyncKeys = mutableListOf<String>()
        database.inImmediateTransaction {
            val dao = database.syncDao()
            for (ack in ackReq.acks) {
                val si = dao.syncItemByItemKey(ack.itemKey) ?: continue
                val old = dao.target(si.syncKey, targetId)
                val nextPushedSeq = if (ack.confirmedContent == "complete") {
                    maxOf(old?.pushedLocalSeq ?: 0L, si.localSeq)
                } else {
                    old?.pushedLocalSeq ?: 0L
                }
                dao.upsertTarget(
                    (old ?: SyncItemTargetEntity(si.syncKey, targetId, updatedAt = ts)).copy(
                        confirmedContent = ack.confirmedContent,
                        pushedLocalSeq = nextPushedSeq,
                        pendingCompleteAck = false,
                        lastError = null,
                        updatedAt = ts,
                    ),
                )
                if (ack.confirmedContent == "complete") {
                    completedSyncKeys += si.syncKey
                }
            }
        }
        completedSyncKeys.forEach { blobEngine.completeLanServe(it) }
        if (completedSyncKeys.isNotEmpty()) onShareRelaySweep()
        val body = JSONObject().put("protocol_version", 3).put("accepted", ackReq.acks.size).toString().toByteArray(Charsets.UTF_8)
        return LanHttpResponse(200, body)
    }

    suspend fun handleLanBlobRequest(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        val parts = request.path.removePrefix("/lan/v3/blobs/").split('/')
        if (request.method == "HEAD" && parts.size == 1) {
            val blobId = parts[0].lowercase()
            if (!ProtocolValidation.lowerHex(blobId, 32)) return ProtocolValidator.error(400, "invalid_blob_id")
            val blob = database.syncDao().findLocalBlob(blobId) ?: return ProtocolValidator.error(404, "blob_not_found")
            if (!blobEngine.isLocalBlobReadable(blob)) {
                blobEngine.markBlobsLocalUnavailable(listOf(blob))
                return ProtocolValidator.error(404, "blob_not_found")
            }
            return LanHttpResponse(
                status = 200,
                contentType = "application/octet-stream",
                headers = mapOf(
                    "X-Blob-Status" to "frozen",
                    "X-Chunk-Count" to blob.chunkCount.toString(),
                    "X-Key-Epoch" to peer.keyEpoch.toString(),
                ),
            )
        }
        if (parts.size != 3 || parts[1] != "chunks") return ProtocolValidator.error(404, "route_not_found")
        val blobId = parts[0].lowercase()
        val index = parts[2].toIntOrNull() ?: return ProtocolValidator.error(400, "invalid_chunk_index")
        if (!ProtocolValidation.lowerHex(blobId, 32)) return ProtocolValidator.error(400, "invalid_blob_id")
        val blob = database.syncDao().findLocalBlob(blobId) ?: return ProtocolValidator.error(404, "blob_not_found")
        val keys = secrets.derivedKeys(peer.spaceId, peer.keyEpoch) ?: return ProtocolValidator.error(503, "key_unavailable")
        val (cipher, sha) = try {
            blobEngine.sealChunkZeroCopy(blob, index, keys)
        } catch (err: ProtocolFailure) {
            if (err.code == "blob_source_missing") {
                blobEngine.markBlobsLocalUnavailable(listOf(blob))
                return ProtocolValidator.error(404, "blob_not_found")
            }
            throw err
        }
        blobEngine.beginLanChunkServe(blob, index)
        val chunkPlain = minOf(blob.chunkSize.toLong(), (blob.plaintextBytes - index.toLong() * blob.chunkSize.toLong()).coerceAtLeast(0L))
        val cipherTotal = maxOf(1L, cipher.size.toLong())
        var writtenCipher = 0L
        var accountedPlain = 0L
        return LanHttpResponse(
            status = 200,
            body = cipher,
            contentType = "application/octet-stream",
            headers = mapOf(
                "X-Chunk-Sha256" to sha,
                "X-Chunk-Length" to cipher.size.toString(),
                "X-Chunk-Count" to blob.chunkCount.toString(),
            ),
            onBytesWritten = { delta ->
                writtenCipher = minOf(cipherTotal, writtenCipher + delta.toLong())
                val targetPlain = (writtenCipher * chunkPlain) / cipherTotal
                val step = maxOf(0L, targetPlain - accountedPlain)
                accountedPlain += step
                if (step > 0L) {
                    blobEngine.recordLanBytesWritten(blob, index, step, chunkFinished = false)
                }
            },
            onBodySent = {
                val rem = maxOf(0L, chunkPlain - accountedPlain)
                accountedPlain = chunkPlain
                blobEngine.recordLanBytesWritten(blob, index, rem, chunkFinished = true)
            },
        )
    }

    suspend fun handleLanSyncInbound(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse {
        val keys = secrets.derivedKeys(peer.spaceId, peer.keyEpoch) ?: throw ProtocolFailure("key_unavailable")
        val contentType = request.header("Content-Type")?.lowercase().orEmpty()
        val reqJsonBytes: ByteArray
        val sidecarRawBlobs: List<ByteArray>
        if (contentType.startsWith(SYNC_BUNDLE_CONTENT_TYPE)) {
            require(request.body.size >= 4) { "invalid_bundle" }
            val jsonLen = ByteBuffer.wrap(request.body, 0, 4).int
            require(jsonLen >= 0 && 4 + jsonLen <= request.body.size) { "invalid_bundle" }
            reqJsonBytes = request.body.copyOfRange(4, 4 + jsonLen)
            val parsedMeta = ProtocolJson.codec.decodeFromString<LanSyncRequest>(reqJsonBytes.decodeToString())
            val (_, blobs) = SyncBundleCodec.decode(request.body, parsedMeta.inlineBlobs.map { it.ciphertextBytes })
            sidecarRawBlobs = blobs
        } else {
            reqJsonBytes = request.body
            sidecarRawBlobs = emptyList()
        }

        val req = ProtocolJson.codec.decodeFromString<LanSyncRequest>(reqJsonBytes.decodeToString())
        require(req.protocolVersion == 3) { "unsupported_protocol_version" }
        val peerSupportsMembers = hasProtocolCapability(request.header(CAPABILITIES_HEADER), MEMBER_ENTITY_CAPABILITY)
        peerDirectory.setMemberEntityCapable(peer.deviceId, peerSupportsMembers)
        val inboundPeerName = req.senderDeviceName.trim().take(80)
        if (inboundPeerName.isNotEmpty()) {
            database.syncDao().updatePeerDeviceName(peer.deviceId, inboundPeerName)
        }
        val preWriteLocalSeq = syncRepository.activeState().localSeqHighWater
        val targetId = "peer:${peer.deviceId}"
        val acks = mutableListOf<LanSyncAckItem>()
        val mergedOutcomes = mutableListOf<RemoteMergeOutcome>()
        val mergedSyncKeysByItemKey = HashMap<String, String>()

        if (req.removedDevices.isNotEmpty() && syncRepository.mergeRemovedPeers(req.removedDevices)) {
            return ProtocolValidator.error(403, "device_revoked").copy(afterFlush = { onLocalDeviceRevoked() })
        }
        if (req.acks.isNotEmpty()) {
            val ts = ProtocolTime.now()
            val inboundCompleted = mutableListOf<String>()
            database.inImmediateTransaction {
                val dao = database.syncDao()
                for (ack in req.acks) {
                    val si = dao.syncItemByItemKey(ack.itemKey) ?: continue
                    val old = dao.target(si.syncKey, targetId)
                    val nextPushedSeq = if (ack.confirmedContent == "complete") {
                        maxOf(old?.pushedLocalSeq ?: 0L, si.localSeq)
                    } else {
                        old?.pushedLocalSeq ?: 0L
                    }
                    dao.upsertTarget(
                        (old ?: SyncItemTargetEntity(si.syncKey, targetId, updatedAt = ts)).copy(
                            confirmedContent = ack.confirmedContent,
                            pushedLocalSeq = nextPushedSeq,
                            pendingCompleteAck = false,
                            lastError = null,
                            updatedAt = ts,
                        ),
                    )
                    if (ack.confirmedContent == "complete") {
                        inboundCompleted += si.syncKey
                    }
                }
            }
            inboundCompleted.forEach { blobEngine.completeLanServe(it) }
            if (inboundCompleted.isNotEmpty()) onShareRelaySweep()
        }

        val autoDownLimit = autoDownloadLimitBytesProvider()
        val pushedMembers = mutableListOf<HubSyncPushItem>()
        for (push in req.items) {
            if (push.entityKind == "member") {
                pushedMembers += push
                continue
            }
            runCatching {
                val outcome = syncRepository.mergePushWire(push, targetId, autoDownLimit)
                if (outcome != null) {
                    mergedOutcomes += outcome
                    mergedSyncKeysByItemKey[push.itemKey] = outcome.syncKey
                }
            }.onFailure { err ->
                Log.w("PurePasteLan", "LAN push item ${push.itemKey} skipped: ${err.message}")
            }
        }
        if (pushedMembers.isNotEmpty()) {
            applyMemberFixedPoint(pushedMembers) { push ->
                runCatching {
                    val outcome = syncRepository.mergePushWire(push, targetId, autoDownLimit)
                    if (outcome != null) {
                        mergedSyncKeysByItemKey[push.itemKey] = outcome.syncKey
                        if (outcome.changed) {
                            mergedOutcomes += outcome
                            return@runCatching true
                        }
                    }
                    false
                }.onFailure { err ->
                    Log.w("PurePasteLan", "LAN push member ${push.itemKey} skipped: ${err.message}")
                }.getOrDefault(false)
            }
        }

        val readySidecarSyncKeys = ingestSidecarBlobs(req.inlineBlobs, sidecarRawBlobs, keys)

        for (push in req.items) {
            val syncKey = mergedSyncKeysByItemKey[push.itemKey] ?: database.syncDao().syncItemByItemKey(push.itemKey)?.syncKey ?: continue
            val blobs = database.syncDao().blobsForItem(syncKey).filter { !it.optional }
            val si = database.syncDao().syncItem(syncKey)
            val complete = push.deleted || blobs.isEmpty() || blobs.all { it.localAvailable } || si?.localState == "external"
            acks += LanSyncAckItem(push.itemKey, if (complete) "complete" else "metadata")
        }

        syncRepository.sealPendingItems(limit = 32)
        val allowSensitive = allowSensitiveProvider()
        val state = syncRepository.activeState()
        val limit = req.pull.limit.coerceIn(1, 100)
        val upperBound = req.pull.beforeSeq?.let { minOf(it, preWriteLocalSeq + 1) } ?: (preWriteLocalSeq + 1)
        val pullEntities = database.syncDao().itemsForPeerPull(
            keyEpoch = state.keyEpoch,
            sinceSeq = req.pull.afterSeq,
            beforeSeq = upperBound,
            allowSensitive = allowSensitive,
            limit = limit + 1,
            includeMembers = peerSupportsMembers,
        )
        val hasMore = pullEntities.size > limit
        val pageEntities = if (hasMore) pullEntities.take(limit) else pullEntities
        val nextBefore = if (hasMore) pageEntities.lastOrNull()?.localSeq else null

        val (pullWires, outSidecarMeta, outSidecarBytes) = buildLanPullWireBatch(pageEntities, state.keyEpoch.toInt(), keys)
        val removedWires = database.syncDao().listRemovedPeers().map {
            HubRemovedPeerWire(it.deviceId, it.tlsSpkiSha256, it.removedAtMs, it.restoredAtMs)
        }
        val respObj = LanSyncResponse(
            protocolVersion = 3,
            cryptoProfile = 1,
            spaceId = state.spaceId,
            keyEpoch = state.keyEpoch.toInt(),
            peerDeviceId = deviceId,
            peerDeviceName = deviceNameProvider(),
            preWriteLatestSeq = preWriteLocalSeq,
            latestSeq = state.localSeqHighWater,
            acks = acks,
            pullItems = pullWires,
            inlineBlobs = outSidecarMeta,
            hasMore = hasMore,
            nextBeforeSeq = nextBefore,
            removedDevices = removedWires,
        )
        val respJson = ProtocolJson.codec.encodeToString(respObj).toByteArray(Charsets.UTF_8)
        val hasChanges = mergedOutcomes.any { it.changed } || readySidecarSyncKeys.isNotEmpty()
        val hasRepush = mergedOutcomes.any { it.needRepush }
        val afterFlushCallback: suspend () -> Unit = {
            mergedOutcomes.forEach { onRemoteItemMerged(it) }
            if (hasChanges) {
                wakeBlobs()
                wakeHub()
            }
            if (hasRepush) {
                wakeLan()
            }
        }
        val respHeaders = mapOf(CAPABILITIES_HEADER to MEMBER_ENTITY_CAPABILITY)
        return if (outSidecarBytes.isNotEmpty()) {
            LanHttpResponse(200, SyncBundleCodec.encode(respJson, outSidecarBytes), SYNC_BUNDLE_CONTENT_TYPE, headers = respHeaders, afterFlush = afterFlushCallback)
        } else {
            LanHttpResponse(200, respJson, "application/json", headers = respHeaders, afterFlush = afterFlushCallback)
        }
    }

    /** 下载完成后复用 Keep-Alive 连接直发轻量 POST /lan/v3/acks（~100B），毫秒级通知发送端变绿；失败时保留 pending_complete_ack 交由 lanLoop 兜底补发。 */
    suspend fun sendCompleteAckNow(peerId: String, syncKey: String): Boolean = runCatching {
        val state = syncRepository.activeState()
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return@runCatching false
        val keys = syncRepository.currentKeys() ?: return@runCatching false
        val peer = database.syncDao().activePeer(peerId) ?: return@runCatching false
        val endpoint = peerDirectory.endpointFor(peerId)
        val host = endpoint?.first ?: LanInterfaceClassifier.normalizeIpv4Host(peer.lanHost) ?: return@runCatching false
        val port = endpoint?.second ?: peer.lanPort ?: return@runCatching false
        if (port !in 1..65535) return@runCatching false
        val itemKey = database.syncDao().syncItem(syncKey)?.itemKey ?: ProtocolCrypto.itemKey(syncKey, keys.itemKeySecret)
        val body = ProtocolJson.codec.encodeToString(
            LanAcksRequest(
                protocolVersion = 3,
                spaceId = state.spaceId,
                keyEpoch = state.keyEpoch.toInt(),
                acks = listOf(LanSyncAckItem(itemKey, "complete")),
            ),
        ).toByteArray(Charsets.UTF_8)
        val client = pinnedLan.client(host, peer.tlsSpkiSha256)
        pinnedLan.request(
            client, "POST", "https://$host:$port/lan/v3/acks",
            deviceId, state.spaceId, state.keyEpoch, keys, body, boundLanPortProvider(),
        ).use { resp ->
            if (!resp.isSuccessful) return@use false
            val targetId = "peer:$peerId"
            database.syncDao().target(syncKey, targetId)?.let { cur ->
                database.syncDao().upsertTarget(cur.copy(pendingCompleteAck = false, updatedAt = ProtocolTime.now()))
            }
            true
        }
    }.getOrDefault(false)

    suspend fun syncAllPeersOnce() {
        val state = syncRepository.activeState()
        if (state.spaceId.isBlank() || state.keyEpoch < 1L) return
        syncRepository.sealPendingItems(limit = 64)
        for (peer in database.syncDao().activePeers()) {
            runCatching { syncPeerOnce(peer) }
                .onFailure { Log.w("PurePasteLan", "LAN sync peer ${peer.deviceName} failed: ${it.message}") }
        }
    }

    suspend fun syncPeerOnce(peer: SyncPeerEntity, allowFallbackDbHint: Boolean = false) {
        val lock = peerSyncLocks.computeIfAbsent(peer.deviceId) { Mutex() }
        lock.withLock {
            val activeEndpoint = peerDirectory.endpointFor(peer.deviceId)
            val host = activeEndpoint?.first ?: if (allowFallbackDbHint) LanInterfaceClassifier.normalizeIpv4Host(peer.lanHost) else null
            val port = activeEndpoint?.second ?: if (allowFallbackDbHint) peer.lanPort else null
            if (host == null || port == null || port !in 1..65535) return
            val state = syncRepository.activeState()
            val keys = syncRepository.currentKeys() ?: return
            val targetId = "peer:${peer.deviceId}"
            val allowSensitive = allowSensitiveProvider()
            val autoDownLimit = autoDownloadLimitBytesProvider()
            val client = pinnedLan.client(host, peer.tlsSpkiSha256)

            for (round in 0 until 15) {
                val now = ProtocolTime.now()
                val cursorRow = database.syncDao().cursor(targetId)
                val cursor = SyncWindowCursor(
                    syncedSeq = cursorRow?.syncedSeq ?: 0L,
                    windowHigh = cursorRow?.windowHigh ?: 0L,
                    catchupBefore = cursorRow?.catchupBefore,
                )
                val toPush = database.syncDao().itemsToPush(
                    targetId = targetId,
                    keyEpoch = state.keyEpoch,
                    allowSensitive = allowSensitive,
                    now = now,
                    limit = 100,
                    includeMembers = peerDirectory.supportsMemberEntity(peer.deviceId),
                )
                val (pushWires, sidecarMeta, sidecarBytes) = buildLanPushWireBatch(toPush, state.keyEpoch.toInt(), keys)
                val pendingAckTargets = database.syncDao().pendingCompleteAcks(targetId)
                val outAcks = pendingAckTargets.mapNotNull { t ->
                    val ik = database.syncDao().syncItem(t.syncKey)?.itemKey ?: ProtocolCrypto.itemKey(t.syncKey, keys.itemKeySecret)
                    LanSyncAckItem(ik, "complete")
                }
                val removedWires = database.syncDao().listRemovedPeers().map {
                    HubRemovedPeerWire(it.deviceId, it.tlsSpkiSha256, it.removedAtMs, it.restoredAtMs)
                }

                val reqObj = LanSyncRequest(
                    protocolVersion = 3,
                    cryptoProfile = 1,
                    spaceId = state.spaceId,
                    keyEpoch = state.keyEpoch.toInt(),
                    senderDeviceId = deviceId,
                    senderDeviceName = deviceNameProvider(),
                    senderPlatform = "android",
                    senderLanPort = boundLanPortProvider(),
                    items = pushWires,
                    inlineBlobs = sidecarMeta,
                    pull = SyncPullWindow(
                        afterSeq = cursor.syncedSeq,
                        beforeSeq = cursor.catchupBefore,
                        limit = 100,
                    ),
                    acks = outAcks,
                    removedDevices = removedWires,
                )
                val reqJson = ProtocolJson.codec.encodeToString(reqObj).toByteArray(Charsets.UTF_8)
                val (bodyBytes, contentType) = if (sidecarBytes.isNotEmpty()) {
                    SyncBundleCodec.encode(reqJson, sidecarBytes) to SYNC_BUNDLE_CONTENT_TYPE
                } else {
                    reqJson to "application/json"
                }

                val extraHeaders = LinkedHashMap<String, String>(2)
                extraHeaders[CAPABILITIES_HEADER] = MEMBER_ENTITY_CAPABILITY
                if (cursor.syncedSeq == 0L && !state.admissionTicket.isNullOrBlank()) {
                    extraHeaders[MEMBER_TICKET_HEADER] = ProtocolCrypto.base64Url(state.admissionTicket.toByteArray(Charsets.UTF_8))
                }

                val respPair: Pair<LanSyncResponse, List<ByteArray>> = try {
                    pinnedLan.request(
                        client, "POST", "https://$host:$port/lan/v3/sync",
                        deviceId, state.spaceId, state.keyEpoch, keys, bodyBytes, boundLanPortProvider(),
                        extraHeaders = extraHeaders, contentType = contentType,
                    ).use { resp ->
                        if (resp.code == 403) {
                            val text = resp.body?.string().orEmpty()
                            if (text.contains("device_revoked")) {
                                onLocalDeviceRevoked()
                                return
                            }
                            peerDirectory.markOffline(peer.deviceId, host to port)
                            return
                        }
                        if (resp.code == 409) {
                            // 对端已切代并正在异步补发 /lan/v3/key-rotate，保持路由在线等待推送
                            return
                        }
                        if (!resp.isSuccessful) {
                            throw ProtocolFailure("lan_sync_${resp.code}")
                        }
                        peerDirectory.setMemberEntityCapable(
                            peer.deviceId,
                            hasProtocolCapability(resp.header(CAPABILITIES_HEADER), MEMBER_ENTITY_CAPABILITY),
                        )
                        // 拨号成功时若此前来自 DB hint，则升级为实测在线路由
                        if (activeEndpoint == null) peerDirectory.markOnline(peer.deviceId, host, port)
                        val raw = resp.body?.bytes() ?: throw ProtocolFailure("empty_lan_sync_response")
                        val ct = resp.header("Content-Type")?.lowercase().orEmpty()
                        if (ct.startsWith(SYNC_BUNDLE_CONTENT_TYPE)) {
                            val jsonLen = ByteBuffer.wrap(raw, 0, 4).int
                            val jsonBytes = raw.copyOfRange(4, 4 + jsonLen)
                            val parsed = ProtocolJson.codec.decodeFromString<LanSyncResponse>(jsonBytes.decodeToString())
                            val (_, blobs) = SyncBundleCodec.decode(raw, parsed.inlineBlobs.map { it.ciphertextBytes })
                            parsed to blobs
                        } else {
                            ProtocolJson.codec.decodeFromString<LanSyncResponse>(raw.decodeToString()) to emptyList()
                        }
                    }
                } catch (err: Throwable) {
                    peerDirectory.markOffline(peer.deviceId, host to port)
                    throw err
                }

                val (resp, respSidecars) = respPair
                val respPeerName = resp.peerDeviceName.trim().take(80)
                if (respPeerName.isNotEmpty()) {
                    database.syncDao().updatePeerDeviceName(peer.deviceId, respPeerName)
                }
                val pushByItemKey = toPush.associateBy { it.itemKey ?: ProtocolCrypto.itemKey(it.syncKey, keys.itemKeySecret) }
                var anyCompleteAck = false
                database.inImmediateTransaction {
                    val dao = database.syncDao()
                    val ts = ProtocolTime.now()
                    for (ack in resp.acks) {
                        val si = pushByItemKey[ack.itemKey] ?: dao.syncItemByItemKey(ack.itemKey) ?: continue
                        val old = dao.target(si.syncKey, targetId)
                        val pushedSeq = maxOf(old?.pushedLocalSeq ?: 0L, si.localSeq)
                        dao.upsertTarget(
                            SyncItemTargetEntity(
                                syncKey = si.syncKey,
                                targetId = targetId,
                                confirmedContent = ack.confirmedContent,
                                pushedLocalSeq = pushedSeq,
                                remoteSeq = old?.remoteSeq ?: 0L,
                                pendingCompleteAck = false,
                                lastError = null,
                                attempts = 0,
                                nextRetryAt = null,
                                updatedAt = ts,
                            ),
                        )
                        if (ack.confirmedContent == "complete") anyCompleteAck = true
                    }
                    for (t in pendingAckTargets) {
                        dao.target(t.syncKey, targetId)?.let { cur ->
                            dao.upsertTarget(cur.copy(pendingCompleteAck = false, updatedAt = ts))
                        }
                    }
                }
                if (anyCompleteAck) onShareRelaySweep()

                val merged = mutableListOf<RemoteMergeOutcome>()
                val pulledMembers = mutableListOf<HubSyncPulledItem>()
                for (pulled in resp.pullItems) {
                    if (pulled.entityKind == "member") {
                        pulledMembers += pulled
                        continue
                    }
                    runCatching {
                        syncRepository.mergePulledWire(pulled, targetId, includeHubRev = false, autoDownloadLimitBytes = autoDownLimit)
                            ?.let { merged += it }
                    }
                }
                if (pulledMembers.isNotEmpty()) {
                    pulledMembers.sortBy { it.seq }
                    applyMemberFixedPoint(pulledMembers) { pulled ->
                        runCatching {
                            val outcome = syncRepository.mergePulledWire(pulled, targetId, includeHubRev = false, autoDownloadLimitBytes = autoDownLimit)
                            if (outcome != null && outcome.changed) {
                                merged += outcome
                                true
                            } else {
                                false
                            }
                        }.getOrDefault(false)
                    }
                }
                ingestSidecarBlobs(resp.inlineBlobs, respSidecars, keys)
                merged.forEach { onRemoteItemMerged(it) }
                if (resp.removedDevices.isNotEmpty() && syncRepository.mergeRemovedPeers(resp.removedDevices)) {
                    onLocalDeviceRevoked()
                    return
                }

                val rewound = cursor.applyPullResponse(resp.preWriteLatestSeq, 0L, resp.hasMore, resp.nextBeforeSeq)
                database.syncDao().upsertCursor(
                    SyncTargetCursorEntity(
                        targetId = targetId,
                        syncedSeq = cursor.syncedSeq,
                        windowHigh = cursor.windowHigh,
                        catchupBefore = cursor.catchupBefore,
                        updatedAt = ProtocolTime.now(),
                    ),
                )
                wakeBlobs()
                val morePush = database.syncDao().itemsToPush(
                    targetId = targetId,
                    keyEpoch = state.keyEpoch,
                    allowSensitive = allowSensitive,
                    now = ProtocolTime.now(),
                    limit = 1,
                    includeMembers = peerDirectory.supportsMemberEntity(peer.deviceId),
                ).isNotEmpty()
                if (!rewound && !resp.hasMore && cursor.catchupBefore == null && !morePush) break
            }
        }
    }

    private suspend fun buildLanPushWireBatch(
        items: List<SyncItemEntity>,
        keyEpoch: Int,
        keys: DerivedKeys,
    ): Triple<List<HubSyncPushItem>, List<LanSidecarBlobMeta>, List<ByteArray>> =
        buildLanWireBatch(items, keys) { si, itemKey, payload, blobs, availableBlobIds ->
            HubSyncPushItem(
                itemKey = itemKey,
                entityKind = si.entityKind,
                keyEpoch = keyEpoch,
                expectedHubRev = 0L,
                deleted = payload.sealedDeleted,
                protected = payload.sealedProtected,
                blobIds = blobs.map { it.blobId }.sorted(),
                requiredBlobIds = blobs.filter { !it.optional }.map { it.blobId }.sorted(),
                availableBlobIds = availableBlobIds,
                envelope = ProtocolCrypto.base64Url(payload.envelope),
                envelopeSha256 = payload.envelopeSha256,
            )
        }

    private suspend fun buildLanPullWireBatch(
        items: List<SyncItemEntity>,
        keyEpoch: Int,
        keys: DerivedKeys,
    ): Triple<List<HubSyncPulledItem>, List<LanSidecarBlobMeta>, List<ByteArray>> =
        buildLanWireBatch(items, keys) { si, itemKey, payload, blobs, availableBlobIds ->
            HubSyncPulledItem(
                seq = si.localSeq,
                itemKey = itemKey,
                entityKind = si.entityKind,
                keyEpoch = keyEpoch,
                hubRev = si.hubRev,
                deleted = payload.sealedDeleted,
                protected = payload.sealedProtected,
                blobIds = blobs.map { it.blobId }.sorted(),
                requiredBlobIds = blobs.filter { !it.optional }.map { it.blobId }.sorted(),
                availableBlobIds = availableBlobIds,
                envelope = ProtocolCrypto.base64Url(payload.envelope),
                envelopeSha256 = payload.envelopeSha256,
                updatedAt = si.updatedAt,
            )
        }

    /** 统一构造 LAN 推/拉批次与零 Base64 小图旁路载荷（sync-bundle-v3），消除 push/pull 重复封帧逻辑。 */
    private suspend fun <T> buildLanWireBatch(
        items: List<SyncItemEntity>,
        keys: DerivedKeys,
        buildWire: (
            si: SyncItemEntity,
            itemKey: String,
            payload: com.purepaste.app.storage.SyncItemPayloadEntity,
            blobs: List<com.purepaste.app.storage.SyncItemBlobDetail>,
            availableBlobIds: List<String>,
        ) -> T,
    ): Triple<List<T>, List<LanSidecarBlobMeta>, List<ByteArray>> {
        val wires = mutableListOf<T>()
        val sidecarMeta = mutableListOf<LanSidecarBlobMeta>()
        val sidecarBytes = mutableListOf<ByteArray>()
        val seenSidecarIds = HashSet<String>()
        val missingBlobs = mutableListOf<com.purepaste.app.storage.SyncItemBlobDetail>()
        var sidecarBudget = 0
        for (si in items) {
            val payload = database.syncDao().payload(si.syncKey) ?: continue
            val itemKey = si.itemKey ?: ProtocolCrypto.itemKey(si.syncKey, keys.itemKeySecret)
            val blobs = if (payload.sealedDeleted) emptyList() else database.syncDao().blobsForItem(si.syncKey)
            // 按实核验 local_available=1 的本地源文件，已缺失项剔出 available_blob_ids 并批量惰性自愈
            val readableBlobs = mutableListOf<com.purepaste.app.storage.SyncItemBlobDetail>()
            for (blob in blobs) {
                if (!blob.localAvailable) continue
                if (blobEngine.isLocalBlobReadable(blob)) {
                    readableBlobs += blob
                } else {
                    missingBlobs += blob
                }
            }
            wires += buildWire(si, itemKey, payload, blobs, readableBlobs.map { it.blobId }.sorted())
            for (blob in readableBlobs) {
                val blobKey = blob.blobId.lowercase()
                if (blobKey in seenSidecarIds) continue
                val eligibleSidecar = blob.chunkCount == 1 &&
                    ((blob.role == "image" && blob.plaintextBytes <= INLINE_BLOB_LIMIT_BYTES) || blob.role == "source_icon")
                if (eligibleSidecar && sidecarBudget + blob.plaintextBytes.toInt() + 128 <= LAN_BUNDLE_MAX_BLOB_BYTES) {
                    runCatching {
                        val (cipher, sha) = blobEngine.sealChunkZeroCopy(blob, 0, keys)
                        if (sidecarBudget + cipher.size <= LAN_BUNDLE_MAX_BLOB_BYTES) {
                            seenSidecarIds += blobKey
                            sidecarMeta += LanSidecarBlobMeta(blob.blobId, blob.chunkCount, cipher.size, sha)
                            sidecarBytes += cipher
                            sidecarBudget += cipher.size
                        }
                    }
                }
            }
        }
        if (missingBlobs.isNotEmpty()) {
            blobEngine.markBlobsLocalUnavailable(missingBlobs)
        }
        return Triple(wires, sidecarMeta, sidecarBytes)
    }

    /** 统一消费 sync-bundle-v3 旁路密文块并触发主内容自动写回出口（隔离 source_icon 防止覆写剪贴板）。 */
    private suspend fun ingestSidecarBlobs(
        metas: List<LanSidecarBlobMeta>,
        rawBlobs: List<ByteArray>,
        keys: DerivedKeys,
    ): Set<String> {
        val readySyncKeys = mutableSetOf<String>()
        val seenBlobIds = HashSet<String>()
        metas.zip(rawBlobs).forEach { (meta, cipherBytes) ->
            if (!seenBlobIds.add(meta.blobId.lowercase())) return@forEach
            runCatching {
                require(ProtocolCrypto.sha256Hex(cipherBytes) == meta.chunkSha256.lowercase()) { "sidecar_chunk_sha_mismatch" }
                var optionalDone = false
                for (blob in database.syncDao().blobsByBlobId(meta.blobId)) {
                    val path = blob.localPath
                    if (blob.localAvailable && !path.isNullOrBlank() && File(path).exists()) {
                        continue
                    }
                    if (blob.optional) {
                        if (optionalDone) continue
                        blobEngine.ingestSidecarBlob(blob, cipherBytes, keys)
                        optionalDone = true
                        continue
                    }
                    blobEngine.ingestSidecarBlob(blob, cipherBytes, keys)
                    readySyncKeys += blob.syncKey
                }
            }
        }
        for (sk in readySyncKeys) finalizeDownloadedItemIfReady(sk, true)
        return readySyncKeys
    }
}
