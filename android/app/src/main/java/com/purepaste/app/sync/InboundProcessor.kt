package com.purepaste.app.sync

import com.purepaste.app.clipboard.ClipboardCaptureController
import com.purepaste.app.clipboard.ClipboardPolicy
import com.purepaste.app.clipboard.LoopOrigin
import com.purepaste.app.crypto.ProtocolTime

data class CommittedInbound(val commit: InboundCommit, val ack: EventAck)

class InboundProcessor(
    private val repository: SyncRepository,
    private val clipboard: ClipboardCaptureController,
    private val policy: () -> ClipboardPolicy,
    private val localDeviceId: String,
    private val ciphertextCleanup: suspend (String) -> Unit = {},
) {
    suspend fun commit(record: EventRecord, route: String, hubSeq: Long? = null, authenticatedPeer: AuthenticatedPeer? = null): CommittedInbound {
        val committed = repository.acceptInbound(record, authenticatedPeer)
        val ack = EventAck(
            protocolVersion = 2,
            eventId = record.eventId, senderDeviceId = record.senderDeviceId, senderSeq = record.senderSeq,
            syncKey = record.syncKey, sourceRevision = record.sourceRevision, route = route,
            status = if (committed.alreadyCommitted) "already_committed" else "committed",
            committedAt = ProtocolTime.now(), hubSeq = hubSeq,
            peerDeviceId = if (route == "peer_lan" || route == "hub_apply") localDeviceId else null,
        )
        return CommittedInbound(committed, ack)
    }

    suspend fun process(record: EventRecord, route: String, hubSeq: Long? = null, authenticatedPeer: AuthenticatedPeer? = null, flushAck: suspend (EventAck) -> Unit): EventAck {
        val value = commit(record, route, hubSeq, authenticatedPeer)
        flushAck(value.ack)
        afterAckFlushed(value)
        return value.ack
    }

    suspend fun afterAckFlushed(value: CommittedInbound) {
        if (value.commit.operation == OperationType.DELETE_ITEM) {
            repository.item(value.commit.record.syncKey)?.blobId?.let { ciphertextCleanup(it) }
            return
        }
        val item = value.commit.item ?: return
        if (!value.commit.contentChanged || item.deletedAt != null || !policy().autoWriteClipboard) return
        when (item.kind) {
            "text" -> clipboard.writeText(item, LoopOrigin.SYNC)
            "image" -> clipboard.writeImage(item, LoopOrigin.SYNC)
        }
    }

    suspend fun afterPersistedAck(syncKey: String, contentChanged: Boolean) {
        val item = repository.item(syncKey) ?: return
        if (item.deletedAt != null) {
            item.blobId?.let { ciphertextCleanup(it) }
            return
        }
        if (!contentChanged || !policy().autoWriteClipboard) return
        when (item.kind) {
            "text" -> clipboard.writeText(item, LoopOrigin.SYNC)
            "image" -> clipboard.writeImage(item, LoopOrigin.SYNC)
        }
    }
}
