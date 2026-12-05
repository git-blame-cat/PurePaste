package com.purepaste.app.sync

import androidx.room.withTransaction
import com.purepaste.app.crypto.CompressionKind
import com.purepaste.app.crypto.EventIdentity
import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.clipboard.ContentQuotaLeaseStore
import com.purepaste.app.storage.*
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption

class SyncRepository(
    private val db: PurePasteDatabase,
    private val secrets: KeystoreSecretStore,
    private val deviceId: String,
    private val contentRoot: File,
    private val quotaLeases: ContentQuotaLeaseStore,
) {
    private val syncDao = db.syncDao()
    private val clipboardDao = db.clipboardDao()

    suspend fun initialize() = db.withTransaction {
        val now = ProtocolTime.now()
        syncDao.initializeState(SyncStateEntity(updatedAt = now))
        syncDao.requeueInflight(now)
        syncDao.requeueBackfillInflight(now)
    }
    suspend fun activeState(): SyncStateEntity = syncDao.state() ?: throw ProtocolFailure("space_not_initialized")
    suspend fun item(syncKey: String): ClipboardItemEntity? = clipboardDao.get(syncKey)

    suspend fun createItem(
        item: ClipboardItemEntity,
        allowSensitive: Boolean,
        blob: BlobWire? = null,
        contentOverride: String? = null,
        transfer: SyncBlobTransferEntity? = null,
        sourceApp: ClipboardAppEntity? = null,
        sourceIconFile: File? = null,
        contentResource: AndroidContentResourceEntity? = null,
    ): EventRecord? = db.withTransaction {
        require(item.id == item.syncKey)
        sourceApp?.let {
            require(it.id == item.sourceAppId); clipboardDao.upsertApp(it)
            it.iconHash?.let { hash -> syncDao.upsertIconTask(AndroidSourceIconTaskEntity(hash, sourceIconFile?.absolutePath, updatedAt = ProtocolTime.now())) }
        }
        item.sourceAppId?.let { appId ->
            if (clipboardDao.app(appId) == null) {
                val now = ProtocolTime.now()
                clipboardDao.upsertApp(ClipboardAppEntity(appId, appId, platform = "android", createdAt = now, updatedAt = now))
            }
        }
        clipboardDao.upsert(item)
        contentResource?.let {
            require(it.syncKey == item.syncKey && it.sourceRevision == item.sourceRevision)
            syncDao.upsertContentResource(it)
        }
        transfer?.let {
            require(it.spaceId == activeState().spaceId && it.keyEpoch == activeState().keyEpoch && it.syncKey == item.syncKey)
            require(it.blobId == blob?.blobId && it.snapshotFile != null)
            syncDao.upsertTransfer(it)
        }
        val app = item.sourceAppId?.let { clipboardDao.app(it) }
        val payload = UpsertItemPayload(payloadVersion = 2, item = ClipboardWireItem.from(item, app, blob, contentOverride))
        val record = appendEvent(OperationType.UPSERT_ITEM, item.syncKey, item.sourceRevision, "realtime", payload, allowSensitive || !item.isSensitive, compressionFor(item, blob))
        if (record != null && transfer != null) {
            val state = requireNotNull(syncDao.state())
            val targets = buildList {
                if (secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN) != null) add("hub")
                addAll(syncDao.activePeers().map { "peer:${it.deviceId}" })
            }.distinct()
            syncDao.upsertBlobRoutes(targets.map { AndroidBlobRouteEntity(transfer.transferId, it, updatedAt = ProtocolTime.now()) })
        }
        val state = syncDao.state()
        if (state != null && state.spaceId.isNotBlank()) {
            val now = ProtocolTime.now()
            val old = syncDao.itemFact(state.spaceId, state.keyEpoch, item.syncKey)
            syncDao.upsertItemFact((old ?: SyncItemFactEntity(state.spaceId, state.keyEpoch, item.syncKey, updatedAt = now)).copy(blobLocalReady = true, updatedAt = now))
        }
        record
    }

    suspend fun updateMeta(id: String, changes: MetaChanges): EventRecord? = db.withTransaction {
        require(!changes.isEmpty()) { "empty_meta_changes" }
        val current = clipboardDao.get(id) ?: throw ProtocolFailure("item_not_found")
        val now = ProtocolTime.now()
        val updated = current.copy(
            groupId = changes.groupId.applyNullable(current.groupId),
            isFavorite = changes.isFavorite.applyRequired(current.isFavorite),
            isPinned = changes.isPinned.applyRequired(current.isPinned),
            isSensitive = changes.isSensitive.applyRequired(current.isSensitive),
            note = changes.note.applyNullable(current.note),
            updatedByDeviceId = deviceId,
            metaUpdatedAt = now,
        )
        clipboardDao.upsert(updated)
        appendEvent(OperationType.UPDATE_META, current.syncKey, current.sourceRevision, "meta", UpdateMetaPayload(payloadVersion = 2, updatedByDeviceId = deviceId, metaUpdatedAt = now, changes = changes), true)
    }

    suspend fun toggleFavorite(id: String): EventRecord? {
        val current = clipboardDao.get(id) ?: throw ProtocolFailure("item_not_found")
        return updateMeta(id, MetaChanges(isFavorite = SparseField.Value(!current.isFavorite)))
    }

    suspend fun togglePinned(id: String): EventRecord? {
        val current = clipboardDao.get(id) ?: throw ProtocolFailure("item_not_found")
        return updateMeta(id, MetaChanges(isPinned = SparseField.Value(!current.isPinned)))
    }

    suspend fun updateNote(id: String, note: String?): EventRecord? {
        val current = clipboardDao.get(id) ?: throw ProtocolFailure("item_not_found")
        val normalized = note?.trim()?.takeIf(String::isNotEmpty)
        require((normalized?.toByteArray()?.size ?: 0) <= 512 * 1024) { "note_too_large" }
        return updateMeta(id, MetaChanges(note = normalized?.let { SparseField.Value(it) } ?: SparseField.Null))
    }

    suspend fun assignGroup(id: String, groupId: String?): EventRecord? {
        if (groupId != null) requireNotNull(clipboardDao.group(groupId)) { "group_not_found" }
        return updateMeta(id, MetaChanges(groupId = groupId?.let { SparseField.Value(it) } ?: SparseField.Null))
    }

    suspend fun deleteItem(item: ClipboardListItem, policy: DeletePolicy, isFavoriteGroup: Boolean): Boolean {
        if (item.isPinned && !policy.allowPinned) return false
        if (item.isFavorite && (!policy.allowFavorite || (policy.deleteFavoriteItemsOnlyInFavoriteGroup && !isFavoriteGroup))) return false
        db.withTransaction {
            val current = clipboardDao.get(item.id) ?: return@withTransaction
            val now = ProtocolTime.now()
            clipboardDao.upsert(current.copy(updatedByDeviceId = deviceId, metaUpdatedAt = now, deletedAt = now))
            appendEvent(OperationType.DELETE_ITEM, current.syncKey, current.sourceRevision, "meta", DeleteItemPayload(payloadVersion = 2, updatedByDeviceId = deviceId, metaUpdatedAt = now, deletedAt = now), true)
        }
        return true
    }

    suspend fun upsertGroup(group: ClipboardGroupEntity): EventRecord? = db.withTransaction {
        clipboardDao.upsertGroup(group)
        appendEvent(OperationType.UPSERT_GROUP, group.id, UuidV7.create(), "meta", GroupPayload(payloadVersion = 2, group = GroupWire.from(group), deletedAt = null), true)
    }

    suspend fun deleteGroup(groupId: String): EventRecord? = db.withTransaction {
        val current = clipboardDao.group(groupId) ?: throw ProtocolFailure("group_not_found")
        val now = ProtocolTime.now()
        clipboardDao.upsertGroup(current.copy(updatedAt = now, deletedAt = now))
        val deleted = current.copy(updatedAt = now, deletedAt = now)
        appendEvent(OperationType.DELETE_GROUP, groupId, UuidV7.create(), "meta", GroupPayload(payloadVersion = 2, group = GroupWire.from(deleted), deletedAt = now), true)
    }

    private suspend fun appendEvent(
        operation: OperationType,
        syncKey: String,
        sourceRevision: String,
        lane: String,
        payload: BusinessPayload,
        allowSync: Boolean,
        compressionKind: CompressionKind = CompressionKind.TEXT,
    ): EventRecord? {
        val state = syncDao.state() ?: return null
        if (!allowSync || state.spaceId.isBlank() || state.keyEpoch < 1) return null
        val bytes = ProtocolPayloadCodec.encode(operation, payload)
        if (payload is UpsertItemPayload) {
            val item = payload.item
            val components = listOf(item.content, item.searchText, item.richContent, item.note).map { it?.toByteArray()?.size ?: 0 }
            if (components.any { it > 512 * 1024 }) return markTooLarge(state, syncKey)
        }
        if (bytes.size > MAX_DECRYPTED_EVENT_BYTES) return markTooLarge(state, syncKey)
        val encKey = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
        check(syncDao.incrementSenderSeq(ProtocolTime.now()) == 1)
        val senderSeq = syncDao.senderSeq(); val eventId = UuidV7.create(); val createdAt = ProtocolTime.now()
        val identity = EventIdentity(state.spaceId, state.keyEpoch, eventId, syncKey, operation.wire, deviceId, senderSeq, sourceRevision, createdAt)
        val (prepared, flags) = ProtocolCrypto.preparePayload(bytes, compressionKind)
        val envelope = ProtocolCrypto.seal(prepared, encKey, ProtocolCrypto.eventAad(identity, flags), flags)
        val digest = ProtocolCrypto.sha256Hex(envelope)
        val outboxId = syncDao.insertOutbox(SyncOutboxEntity(
            eventId = eventId, spaceId = state.spaceId, keyEpoch = state.keyEpoch, senderSeq = senderSeq,
            syncKey = syncKey, lane = lane, opType = operation.wire, envelope = envelope,
            envelopeSha256 = digest, sourceRevision = sourceRevision, createdAt = createdAt,
        ))
        val now = ProtocolTime.now()
        val targets = buildList {
            if (secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.HUB_TOKEN) != null) add("hub")
            addAll(syncDao.activePeers().map { "peer:${it.deviceId}" })
        }.distinct()
        if (targets.isNotEmpty()) syncDao.insertDeliveries(targets.map { SyncOutboxDeliveryEntity(outboxId, it, createdAt = now, updatedAt = now) })
        if (operation in setOf(OperationType.UPSERT_ITEM, OperationType.UPDATE_META, OperationType.DELETE_ITEM)) {
            val old = syncDao.itemFact(state.spaceId, state.keyEpoch, syncKey)
            syncDao.upsertItemFact(old?.copy(updatedAt = now, lastError = null) ?: SyncItemFactEntity(state.spaceId, state.keyEpoch, syncKey, updatedAt = now))
        }
        return EventRecord(protocolVersion = 2, cryptoProfile = 1, eventId = eventId, spaceId = state.spaceId, keyEpoch = state.keyEpoch, senderDeviceId = deviceId,
            senderSeq = senderSeq, syncKey = syncKey, opType = operation.wire, sourceRevision = sourceRevision,
            createdAt = createdAt, envelope = ProtocolCrypto.base64Url(envelope), envelopeSha256 = digest)
    }

    private suspend fun markTooLarge(state: SyncStateEntity, syncKey: String): EventRecord? {
        val old = syncDao.itemFact(state.spaceId, state.keyEpoch, syncKey)
        syncDao.upsertItemFact((old ?: SyncItemFactEntity(state.spaceId, state.keyEpoch, syncKey, updatedAt = ProtocolTime.now())).copy(lastError = "event_too_large", updatedAt = ProtocolTime.now()))
        return null
    }

    suspend fun recordFor(outboxId: Long): EventRecord? {
        val outbox = syncDao.outbox(outboxId) ?: return null
        return EventRecord(protocolVersion = 2, cryptoProfile = 1, eventId = outbox.eventId, spaceId = outbox.spaceId, keyEpoch = outbox.keyEpoch,
            senderDeviceId = deviceId, senderSeq = outbox.senderSeq, syncKey = outbox.syncKey,
            opType = outbox.opType, sourceRevision = outbox.sourceRevision, createdAt = outbox.createdAt,
            envelope = ProtocolCrypto.base64Url(outbox.envelope), envelopeSha256 = outbox.envelopeSha256)
    }

    suspend fun recordForEvent(eventId: String): EventRecord? = syncDao.outboxByEvent(eventId)?.let { outbox ->
        EventRecord(protocolVersion = 2, cryptoProfile = 1, eventId = outbox.eventId, spaceId = outbox.spaceId, keyEpoch = outbox.keyEpoch,
            senderDeviceId = deviceId, senderSeq = outbox.senderSeq, syncKey = outbox.syncKey,
            opType = outbox.opType, sourceRevision = outbox.sourceRevision, createdAt = outbox.createdAt,
            envelope = ProtocolCrypto.base64Url(outbox.envelope), envelopeSha256 = outbox.envelopeSha256)
    }

    suspend fun localBackfill(after: Long, limit: Int): HubBackfill {
        require(after >= 0 && limit in 1..100) { "invalid_cursor" }
        val state = activeState()
        val minimum = syncDao.localMinimumRetainedSeq(state.spaceId, state.keyEpoch)?.let { maxOf(0, it - 1) }
            ?: state.senderSeqHighWater
        val effectiveAfter = maxOf(after, minimum)
        val records = syncDao.localBackfill(state.spaceId, state.keyEpoch, effectiveAfter, limit).map { outbox ->
            HubEvent(outbox.senderSeq, EventRecord(
                protocolVersion = 2, cryptoProfile = 1, eventId = outbox.eventId, spaceId = outbox.spaceId,
                keyEpoch = outbox.keyEpoch, senderDeviceId = deviceId, senderSeq = outbox.senderSeq,
                syncKey = outbox.syncKey, opType = outbox.opType, sourceRevision = outbox.sourceRevision,
                createdAt = outbox.createdAt, envelope = ProtocolCrypto.base64Url(outbox.envelope), envelopeSha256 = outbox.envelopeSha256,
            ))
        }
        val next = records.lastOrNull()?.hubSeq ?: effectiveAfter
        return HubBackfill(2, records, next, next < state.senderSeqHighWater, state.senderSeqHighWater, minimum, after < minimum)
    }

    suspend fun pending(limit: Int = 100) = syncDao.pendingDeliveries(ProtocolTime.now(), limit)
    suspend fun markInFlight(delivery: PendingDelivery): Boolean {
        val now = ProtocolTime.now()
        return if (delivery.queueKind == "backfill") syncDao.markBackfillInFlight(delivery.outboxId, delivery.targetScope.removePrefix("peer:"), now) == 1
        else syncDao.markInFlight(delivery.outboxId, delivery.targetScope, now) == 1
    }
    suspend fun markRetry(delivery: PendingDelivery, delaySeconds: Long, error: String) {
        val now = ProtocolTime.now(); val retryAt = ProtocolTime.plusSeconds(now, delaySeconds)
        if (delivery.queueKind == "backfill") syncDao.markBackfillRetry(delivery.outboxId, delivery.targetScope.removePrefix("peer:"), retryAt, error.take(512), now)
        else syncDao.markRetry(delivery.outboxId, delivery.targetScope, retryAt, error.take(512), now)
    }
    suspend fun addPeerBackfillRoute(peerId: String) {
        activeState().spaceId.takeIf(String::isNotBlank)?.let {
            val now = ProtocolTime.now()
            syncDao.addBackfillRoutes(it, peerId, now)
            syncDao.addPeerBlobRoutes(it, peerId, now)
        }
    }

    suspend fun recordAck(expected: EventRecord, ack: EventAck, expectedRoute: String, expectedPeer: String?) = db.withTransaction {
        require(expectedRoute in setOf("hub_ingest", "hub_apply", "peer_lan"))
        ack.validate()
        expected.validateOuter()
        val outbox = syncDao.outboxByEvent(expected.eventId) ?: throw ProtocolFailure("ack_event_not_found")
        require(outbox.eventId == expected.eventId && outbox.spaceId == expected.spaceId && outbox.keyEpoch == expected.keyEpoch)
        require(outbox.senderSeq == expected.senderSeq && outbox.syncKey == expected.syncKey && outbox.opType == expected.opType)
        require(outbox.sourceRevision == expected.sourceRevision && outbox.envelopeSha256 == expected.envelopeSha256)
        require(ack.eventId == expected.eventId && ack.senderDeviceId == expected.senderDeviceId && ack.senderSeq == expected.senderSeq)
        require(ack.syncKey == expected.syncKey && ack.sourceRevision == expected.sourceRevision && ack.route == expectedRoute)
        require(ack.peerDeviceId == expectedPeer)
        val now = ProtocolTime.now()
        when (expectedRoute) {
            "hub_ingest" -> {
                val delivery = syncDao.outboxDelivery(outbox.id, "hub") ?: throw ProtocolFailure("ack_route_not_pending")
                require(delivery.state in setOf("in_flight", "acked")) { "ack_route_not_in_flight" }
                val reference = requireNotNull(ack.hubSeq).toString()
                if (delivery.state == "acked") require(delivery.ackReference == reference)
                else check(syncDao.markAcked(outbox.id, "hub", reference, now) == 1)
            }
            "peer_lan" -> {
                val peer = requireNotNull(expectedPeer); val scope = "peer:$peer"
                val delivery = syncDao.outboxDelivery(outbox.id, scope)
                val backfill = syncDao.backfillRoute(outbox.id, peer)
                require((delivery == null) != (backfill == null)) { "ack_route_ambiguous" }
                if (delivery != null) {
                    require(delivery.state in setOf("in_flight", "acked")) { "ack_route_not_in_flight" }
                    if (delivery.state == "acked") require(delivery.ackReference == ack.committedAt)
                    else check(syncDao.markAcked(outbox.id, scope, ack.committedAt, now) == 1)
                } else {
                    require(backfill?.state in setOf("in_flight", "acked")) { "ack_route_not_in_flight" }
                    if (backfill?.state != "acked") check(syncDao.markBackfillAcked(outbox.id, peer, now) == 1)
                }
            }
            "hub_apply" -> {
                val peer = requireNotNull(expectedPeer)
                require(peer != deviceId && syncDao.activePeer(peer) != null) { "ack_peer_not_trusted" }
            }
        }
        if (OperationType.parse(outbox.opType) in setOf(OperationType.UPSERT_GROUP, OperationType.DELETE_GROUP)) return@withTransaction
        when (ack.route) {
            "hub_ingest" -> {
                val hubSeq = requireNotNull(ack.hubSeq); val old = syncDao.itemFact(outbox.spaceId, outbox.keyEpoch, outbox.syncKey)
                syncDao.upsertItemFact((old ?: SyncItemFactEntity(outbox.spaceId, outbox.keyEpoch, outbox.syncKey, updatedAt = now)).copy(hubAckedSeq = maxOf(old?.hubAckedSeq ?: 0L, hubSeq), updatedAt = now))
            }
            "peer_lan", "hub_apply" -> {
                val peer = requireNotNull(ack.peerDeviceId); val old = syncDao.peerFact(outbox.spaceId, outbox.keyEpoch, outbox.syncKey, peer)
                val base = old ?: SyncItemPeerFactEntity(outbox.spaceId, outbox.keyEpoch, outbox.syncKey, peer, updatedAt = now)
                syncDao.upsertPeerFact(if (ack.route == "peer_lan") base.copy(lanAckedSenderSeq = ack.senderSeq, updatedAt = now)
                    else base.copy(hubAppliedSenderSeq = ack.senderSeq, hubAppliedHubSeq = requireNotNull(ack.hubSeq), updatedAt = now))
            }
            else -> throw ProtocolFailure("invalid_ack_route")
        }
    }

    suspend fun switchSpace(spaceId: String, spaceName: String, keyEpoch: Long, groupKey: ByteArray, hubToken: String?, initialPeer: SyncPeerEntity? = null) {
        require(ProtocolValidation.uuidV4or7(spaceId) && keyEpoch in 1..Int.MAX_VALUE && groupKey.size == 32)
        require(spaceName.codePointCount(0, spaceName.length) <= 80)
        initialPeer?.let {
            require(ProtocolValidation.uuidV4(it.deviceId) && it.platform in setOf("macos", "windows", "android"))
            require(ProtocolCrypto.decodeBase64Url(it.tlsSpkiSha256).size == 32 && it.authenticatedEpoch == keyEpoch)
        }
        secrets.putEpochSecrets(spaceId, keyEpoch, groupKey, hubToken)
        db.withTransaction {
            syncDao.switchSpaceState(spaceId, spaceName, keyEpoch, ProtocolTime.now())
            syncDao.deleteOtherSpaceOutbox(spaceId); syncDao.clearPeers()
            if (initialPeer != null) syncDao.upsertPeer(initialPeer)
        }
    }

    suspend fun acceptInbound(record: EventRecord, authenticatedPeer: AuthenticatedPeer? = null): InboundCommit {
        var newLeaseId: String? = null
        var releaseLeaseAfterCommit = false
        return try {
            val committed = db.withTransaction {
        val envelope = record.validateOuter(); val state = activeState()
        authenticatedPeer?.let { peer ->
            if (record.senderDeviceId != peer.deviceId) throw ProtocolFailure("sender_identity_mismatch")
            if (record.spaceId != peer.spaceId || record.keyEpoch != peer.keyEpoch) throw ProtocolFailure("epoch_mismatch")
        }
        if (record.spaceId != state.spaceId || record.keyEpoch != state.keyEpoch) throw ProtocolFailure("epoch_mismatch")
        syncDao.receipt(record.spaceId, record.senderDeviceId, record.senderSeq)?.let { previous ->
            if (previous.keyEpoch != record.keyEpoch || previous.eventId != record.eventId || previous.envelopeSha256 != record.envelopeSha256) throw ProtocolFailure("sender_seq_conflict")
            val operation = OperationType.parse(record.opType)
            return@withTransaction InboundCommit(record, alreadyCommitted = true, changed = false, contentChanged = false, operation = operation, item = null)
        }
        val encKey = secrets.get(state.spaceId, state.keyEpoch, SecretPurpose.DERIVED_ENC) ?: throw ProtocolFailure("key_unavailable")
        val (encryptedPayload, flags) = ProtocolCrypto.open(envelope, encKey) { ProtocolCrypto.eventAad(record.identity(), it) }
        val payload = ProtocolPayloadCodec.decode(OperationType.parse(record.opType), ProtocolCrypto.restorePayload(encryptedPayload, flags))
        var changed = false; var writeback: ClipboardItemEntity? = null; var contentChanged = false
        when (payload) {
            is UpsertItemPayload -> {
                val local = clipboardDao.get(record.syncKey)
                val incomingContentWins = local == null || record.sourceRevision > local.sourceRevision
                var inlineResource: AndroidContentResourceEntity? = null
                val localContent = if (payload.item.kind == "image" && payload.item.blob == null) {
                    val bytes = ProtocolCrypto.decodeBase64Url(payload.item.content)
                    require(bytes.size <= 512 * 1024 && ProtocolCrypto.sha256Hex(bytes) == payload.item.contentHash)
                    if (incomingContentWins) {
                        contentRoot.mkdirs(); val relative = "${record.syncKey}-${record.sourceRevision}.bin"
                        val target = File(contentRoot, relative)
                        val temporary = File(contentRoot.parentFile, ".clipboard-${record.syncKey}-${record.sourceRevision}.tmp")
                        val leaseId = UuidV7.create(); quotaLeases.begin(leaseId); quotaLeases.reserve(leaseId, bytes.size.toLong())
                        newLeaseId = leaseId; releaseLeaseAfterCommit = true
                        temporary.writeBytes(bytes)
                        Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                        quotaLeases.commit(leaseId, target, false)
                        inlineResource = AndroidContentResourceEntity(
                            resourceId = UuidV7.create(), syncKey = record.syncKey, sourceRevision = record.sourceRevision,
                            snapshotFile = target.absolutePath, isZip = false, quotaLeaseId = leaseId,
                            reservedBytes = bytes.size.toLong(), state = "published", updatedAt = ProtocolTime.now(),
                        )
                        "clipboard-content/$relative"
                    } else null
                } else null
                val blobTarget = payload.item.blob?.let {
                    contentRoot.mkdirs()
                    val relative = if (it.isZip) "incoming/${record.syncKey}-${record.sourceRevision}.zip" else "${record.syncKey}-${record.sourceRevision}.blob"
                    File(contentRoot, relative) to "clipboard-content/$relative"
                }
                val remoteContent = localContent ?: if (payload.item.kind == "image") blobTarget?.second else null
                val remote = payload.item.validate(record.syncKey, record.sourceRevision, remoteContent)
                payload.item.sourceApp?.let {
                    clipboardDao.upsertApp(it.toEntity(remote.platform, ProtocolTime.now()))
                    it.iconHash?.let { hash -> syncDao.upsertIconTask(AndroidSourceIconTaskEntity(hash, updatedAt = ProtocolTime.now())) }
                }
                val merged = mergeRemoteItem(local, remote)
                changed = local == null || merged != local
                contentChanged = incomingContentWins
                if (changed) {
                    clipboardDao.upsert(merged)
                    if (inlineResource != null) syncDao.upsertContentResource(requireNotNull(inlineResource))
                    writeback = merged
                    payload.item.blob?.takeIf { contentChanged }?.let { blob ->
                        val target = requireNotNull(blobTarget).first
                        target.parentFile?.mkdirs()
                        val leaseId = UuidV7.create()
                        quotaLeases.begin(leaseId)
                        quotaLeases.reserve(leaseId, blob.plaintextBytes)
                        newLeaseId = leaseId
                        syncDao.upsertTransfer(SyncBlobTransferEntity(
                            transferId = UuidV7.create(), spaceId = record.spaceId, keyEpoch = record.keyEpoch,
                            syncKey = record.syncKey, blobId = blob.blobId, plaintextSha256 = blob.plaintextSha256Hex,
                            direction = "download", sourceKind = "lan", snapshotFile = target.absolutePath,
                            quotaLeaseId = leaseId, plaintextBytes = blob.plaintextBytes, ciphertextBytes = 0,
                            chunkSize = blob.chunkSize, chunkCount = blob.chunkCount, state = "pending", updatedAt = ProtocolTime.now(),
                        ))
                        syncDao.upsertContentResource(AndroidContentResourceEntity(
                            resourceId = UuidV7.create(), syncKey = record.syncKey, sourceRevision = record.sourceRevision,
                            snapshotFile = target.absolutePath, isZip = blob.isZip, quotaLeaseId = leaseId,
                            reservedBytes = blob.plaintextBytes, state = "downloading", updatedAt = ProtocolTime.now(),
                        ))
                    }
                }
            }
            is UpdateMetaPayload -> {
                ProtocolTime.requireValid(payload.metaUpdatedAt)
                require(ProtocolValidation.uuidV4(payload.updatedByDeviceId) && payload.updatedByDeviceId == record.senderDeviceId)
                (payload.changes.groupId as? SparseField.Value)?.let { require(ProtocolValidation.uuidV4or7(it.value)) }
                (payload.changes.note as? SparseField.Value)?.let { require(it.value.toByteArray().size <= 512 * 1024) }
                val local = clipboardDao.get(record.syncKey) ?: throw ProtocolFailure("item_not_found")
                if (!payload.changes.isEmpty()) {
                    val candidate = local.copy(
                        groupId = payload.changes.groupId.applyNullable(local.groupId),
                        isFavorite = payload.changes.isFavorite.applyRequired(local.isFavorite),
                        isPinned = payload.changes.isPinned.applyRequired(local.isPinned),
                        isSensitive = payload.changes.isSensitive.applyRequired(local.isSensitive),
                        note = payload.changes.note.applyNullable(local.note),
                        updatedByDeviceId = payload.updatedByDeviceId,
                        metaUpdatedAt = payload.metaUpdatedAt,
                    )
                    changed = metadataRemoteWins(local, candidate); if (changed) clipboardDao.upsert(candidate)
                }
            }
            is DeleteItemPayload -> {
                require(payload.deletedAt == payload.metaUpdatedAt); ProtocolTime.requireValid(payload.deletedAt)
                require(ProtocolValidation.uuidV4(payload.updatedByDeviceId) && payload.updatedByDeviceId == record.senderDeviceId)
                val local = clipboardDao.get(record.syncKey) ?: throw ProtocolFailure("item_not_found")
                val candidate = local.copy(updatedByDeviceId = payload.updatedByDeviceId, metaUpdatedAt = payload.metaUpdatedAt, deletedAt = payload.deletedAt)
                changed = metadataRemoteWins(local, candidate); if (changed) clipboardDao.upsert(candidate)
            }
            is GroupPayload -> {
                val remote = payload.group.toEntity(); val local = clipboardDao.group(remote.id)
                require(remote.id == record.syncKey && (OperationType.parse(record.opType) == OperationType.DELETE_GROUP) == (payload.deletedAt != null))
                require(payload.deletedAt == null || payload.deletedAt == remote.deletedAt)
                val candidate = remote.copy(deletedAt = payload.deletedAt)
                changed = local == null || candidate.updatedAt > local.updatedAt || (candidate.updatedAt == local.updatedAt && candidate.deletedAt != null && local.deletedAt == null)
                if (changed) clipboardDao.upsertGroup(candidate)
            }
            is LegacyDeleteGroupPayload -> {
                require(payload.groupId == record.syncKey && payload.updatedByDeviceId == record.senderDeviceId)
                require(payload.updatedAt == payload.deletedAt)
                val local = clipboardDao.group(record.syncKey)
                val candidate = local?.copy(updatedAt = payload.updatedAt, deletedAt = payload.deletedAt)
                    ?: ClipboardGroupEntity(
                        record.syncKey, "已删除分组", "标签", true, 0,
                        payload.deletedAt, payload.updatedAt, payload.deletedAt,
                    )
                changed = local == null || candidate.updatedAt > local.updatedAt ||
                    (candidate.updatedAt == local.updatedAt && local.deletedAt == null)
                if (changed) clipboardDao.upsertGroup(candidate)
            }
        }
        syncDao.insertReceipt(SyncInboundReceiptEntity(record.spaceId, record.senderDeviceId, record.senderSeq, record.keyEpoch, record.eventId, record.envelopeSha256, ProtocolTime.now()))
        if (payload is UpsertItemPayload) {
            val old = syncDao.itemFact(record.spaceId, record.keyEpoch, record.syncKey)
            val localReady = if (contentChanged) payload.item.blob == null else old?.blobLocalReady ?: false
            syncDao.upsertItemFact((old ?: SyncItemFactEntity(record.spaceId, record.keyEpoch, record.syncKey, updatedAt = ProtocolTime.now())).copy(blobLocalReady = localReady, updatedAt = ProtocolTime.now()))
        } else if (payload is UpdateMetaPayload || payload is DeleteItemPayload) {
            val old = syncDao.itemFact(record.spaceId, record.keyEpoch, record.syncKey)
            if (old == null) syncDao.upsertItemFact(SyncItemFactEntity(record.spaceId, record.keyEpoch, record.syncKey, updatedAt = ProtocolTime.now()))
        }
                InboundCommit(record, alreadyCommitted = false, changed = changed, contentChanged = contentChanged, operation = OperationType.parse(record.opType), item = writeback)
            }
            if (releaseLeaseAfterCommit) newLeaseId?.let(quotaLeases::release)
            committed
        } catch (error: Throwable) {
            newLeaseId?.let(quotaLeases::release)
            throw error
        }
    }

    private fun metadataRemoteWins(local: ClipboardItemEntity, remote: ClipboardItemEntity): Boolean {
        val meta = remote.metaUpdatedAt.compareTo(local.metaUpdatedAt); if (meta != 0) return meta > 0
        val device = remote.updatedByDeviceId.compareTo(local.updatedByDeviceId); if (device != 0) return device > 0
        return remote.deletedAt != null && local.deletedAt == null
    }

    private fun mergeRemoteItem(local: ClipboardItemEntity?, remote: ClipboardItemEntity): ClipboardItemEntity {
        if (local == null) return remote
        var merged = local
        if (remote.sourceRevision > local.sourceRevision) {
            merged = merged.copy(
                kind = remote.kind, subKind = remote.subKind, sourceAppId = remote.sourceAppId,
                sourceRevision = remote.sourceRevision, content = remote.content, richContent = remote.richContent,
                contentHash = remote.contentHash, perceptualHash = remote.perceptualHash, summary = remote.summary,
                textCharCount = remote.textCharCount, searchText = remote.searchText, fileTypes = remote.fileTypes,
                sizeBytes = remote.sizeBytes, width = remote.width, height = remote.height, thumbnailFile = null,
                blobId = remote.blobId, remoteFileState = remote.remoteFileState, platform = remote.platform,
                createdAt = remote.createdAt, updatedAt = remote.updatedAt,
            )
        }
        if (metadataRemoteWins(local, remote)) {
            merged = merged.copy(
                groupId = remote.groupId, updatedByDeviceId = remote.updatedByDeviceId,
                useCount = remote.useCount, isFavorite = remote.isFavorite, isPinned = remote.isPinned,
                isSensitive = remote.isSensitive, note = remote.note, metaUpdatedAt = remote.metaUpdatedAt,
                deletedAt = remote.deletedAt,
            )
        }
        return merged
    }

    private fun <T> SparseField<T>.applyRequired(current: T): T = when (this) {
        SparseField.Absent -> current
        SparseField.Null -> throw ProtocolFailure("invalid_event_payload")
        is SparseField.Value -> value
    }

    private fun <T> SparseField<T>.applyNullable(current: T?): T? = when (this) {
        SparseField.Absent -> current
        SparseField.Null -> null
        is SparseField.Value -> value
    }

    private fun compressionFor(item: ClipboardItemEntity, blob: BlobWire?): CompressionKind = when {
        item.kind == "image" -> CompressionKind.IMAGE
        blob?.isZip == true -> CompressionKind.MULTI_FILE_ZIP
        item.kind == "files" && isAlreadyCompressed(item.fileTypes.orEmpty(), item.content) -> CompressionKind.ALREADY_COMPRESSED
        item.kind == "files" -> CompressionKind.SINGLE_FILE
        item.subKind == "html" -> CompressionKind.HTML
        item.subKind == "rtf" -> CompressionKind.RTF
        else -> CompressionKind.TEXT
    }

    private fun isAlreadyCompressed(fileTypes: String, displayNames: String): Boolean {
        val mime = fileTypes.lowercase()
        if (mime.split(',').any { it.trim().startsWith("image/") || it.trim().startsWith("video/") }) return true
        val combined = "$mime $displayNames".lowercase()
        return listOf(
            "zip", "7z", "rar", "gzip", "gz", "bz2", "xz", "zst", "pdf", "apk",
            "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif",
            "mp4", "mov", "mkv", "webm", "avi", "mp3", "aac", "ogg", "flac",
            "docx", "xlsx", "pptx", "epub",
        ).any { token -> combined.contains(token) }
    }
}

data class InboundCommit(
    val record: EventRecord,
    val alreadyCommitted: Boolean,
    val changed: Boolean,
    val contentChanged: Boolean,
    val operation: OperationType,
    val item: ClipboardItemEntity? = null,
)
class ProtocolFailure(val code: String) : IllegalArgumentException(code)
