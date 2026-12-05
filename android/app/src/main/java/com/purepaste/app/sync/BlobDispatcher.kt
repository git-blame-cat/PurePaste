package com.purepaste.app.sync

import com.purepaste.app.crypto.KeystoreSecretStore
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.SecretPurpose
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncItemFactEntity
import com.purepaste.app.storage.SyncBlobTransferEntity
import com.purepaste.app.storage.AndroidTransferRetryEntity
import com.purepaste.app.storage.AndroidBlobRouteEntity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean
import java.time.Instant

class BlobDispatcher(
    private val scope: CoroutineScope,
    private val db: PurePasteDatabase,
    private val secrets: KeystoreSecretStore,
    private val engine: BlobTransferEngine,
    private val lanTransports: suspend (String, Long) -> List<BlobTransport>,
    private val routeTransport: suspend (String, String, Long) -> BlobTransport?,
    private val hubTransport: suspend (String, Long) -> BlobTransport?,
    private val onDownloadCompleted: suspend (String) -> Unit,
    private val onUploadCompleted: suspend () -> Unit,
) {
    private val signal = Channel<Unit>(Channel.CONFLATED)
    private val running = AtomicBoolean(false)
    private var job: Job? = null
    private var retryJob: Job? = null

    fun start() {
        if (!running.compareAndSet(false, true)) return
        job = scope.launch { for (ignored in signal) dispatch() }
        wake()
    }
    fun stop() { running.set(false); job?.cancel(); job = null; retryJob?.cancel(); retryJob = null }
    fun wake() { signal.trySend(Unit) }

    private suspend fun dispatch() {
        if (!running.get()) return
        val now = ProtocolTime.now()
        val duePaused = db.syncDao().dueTransferRetries(now).mapTo(mutableSetOf()) { it.transferId }
        db.syncDao().resumableTransfers().filter { it.direction == "download" }.forEach { transfer ->
            if (transfer.state == "paused" && db.syncDao().transferRetry(transfer.transferId) != null && transfer.transferId !in duePaused) return@forEach
            val group = secrets.get(transfer.spaceId, transfer.keyEpoch, SecretPurpose.GROUP_KEY) ?: return@forEach
            val keys = ProtocolCrypto.deriveKeys(group, transfer.spaceId, transfer.keyEpoch)
            var delivered = false; var failure: Throwable? = null
            for (transport in lanTransports(transfer.spaceId, transfer.keyEpoch)) {
                val lan = nextAttempt(transfer, "lan")
                runCatching { engine.resumeDownload(lan, keys, transport) }.onSuccess { delivered = true }.onFailure { failure = it }
                if (delivered) break
            }
            if (!delivered) hubTransport(transfer.spaceId, transfer.keyEpoch)?.let { transport ->
                val hub = nextAttempt(transfer, "hub")
                runCatching { engine.resumeDownload(hub, keys, transport) }.onSuccess { delivered = true }.onFailure { failure = it }
            }
            if (delivered) {
                val publishFailure = runCatching { onDownloadCompleted(transfer.syncKey) }.exceptionOrNull()
                if (publishFailure != null) {
                    pause(transfer, publishFailure)
                    return@forEach
                }
                db.syncDao().clearTransferRetry(transfer.transferId)
                db.clipboardDao().markBlobAvailable(transfer.syncKey, transfer.blobId)
                val old = db.syncDao().itemFact(transfer.spaceId, transfer.keyEpoch, transfer.syncKey)
                db.syncDao().upsertItemFact((old ?: SyncItemFactEntity(transfer.spaceId, transfer.keyEpoch, transfer.syncKey, updatedAt = ProtocolTime.now())).copy(blobLocalReady = true, updatedAt = ProtocolTime.now()))
            } else pause(transfer, failure)
        }
        db.syncDao().pendingBlobRoutes(now).forEach { route -> dispatchUploadRoute(route) }
        scheduleRetry()
    }

    private suspend fun dispatchUploadRoute(route: AndroidBlobRouteEntity) {
        val transfer = db.syncDao().transfer(route.transferId)?.takeIf { it.direction == "upload" } ?: return
        val group = secrets.get(transfer.spaceId, transfer.keyEpoch, SecretPurpose.GROUP_KEY) ?: return
        val keys = ProtocolCrypto.deriveKeys(group, transfer.spaceId, transfer.keyEpoch)
        val runningRoute = route.copy(state = "running", attempts = route.attempts + 1, nextRetryAt = null, updatedAt = ProtocolTime.now())
        db.syncDao().upsertBlobRoutes(listOf(runningRoute))
        val transport = routeTransport(route.targetScope, transfer.spaceId, transfer.keyEpoch)
        val failure = runCatching {
            val attempt = nextAttempt(transfer, if (route.targetScope == "hub") "hub" else "lan")
            val actual = transport ?: throw ProtocolFailure("blob_route_unavailable")
            engine.resumeUpload(attempt, keys, actual)
            val now = ProtocolTime.now()
            db.syncDao().upsertBlobRoutes(listOf(runningRoute.copy(state = "ready", nextRetryAt = null, lastError = null, updatedAt = now)))
            if (route.targetScope == "hub") {
                val old = db.syncDao().itemFact(transfer.spaceId, transfer.keyEpoch, transfer.syncKey)
                db.syncDao().upsertItemFact((old ?: SyncItemFactEntity(transfer.spaceId, transfer.keyEpoch, transfer.syncKey, updatedAt = now)).copy(blobHubReady = true, updatedAt = now))
            }
            if (db.syncDao().unreadyBlobRouteCount(transfer.transferId) == 0) {
                db.syncDao().upsertTransfer((db.syncDao().transfer(transfer.transferId) ?: transfer).copy(state = "completed", quotaLeaseId = null, updatedAt = now))
                engine.cleanupUploadCiphertext(transfer)
            }
            onUploadCompleted()
        }.exceptionOrNull()
        if (failure != null) {
            val schedule = longArrayOf(2, 5, 15, 30, 60, 300)
            val now = ProtocolTime.now()
            db.syncDao().upsertBlobRoutes(listOf(runningRoute.copy(
                state = "paused", nextRetryAt = ProtocolTime.plusSeconds(now, schedule[minOf(runningRoute.attempts - 1, schedule.lastIndex)]),
                lastError = failure.message?.take(512) ?: "blob_route_failed", updatedAt = now,
            )))
        }
    }

    private suspend fun pause(transfer: SyncBlobTransferEntity, failure: Throwable?) {
        val now = ProtocolTime.now()
        val current = db.syncDao().transfer(transfer.transferId) ?: transfer
        val old = db.syncDao().transferRetry(transfer.transferId)
        val attempts = (old?.attempts ?: 0) + 1
        val schedule = longArrayOf(2, 5, 15, 30, 60, 300)
        val retryAt = ProtocolTime.plusSeconds(now, schedule[minOf(attempts - 1, schedule.lastIndex)])
        val error = failure?.message?.take(512) ?: "route_unavailable"
        db.syncDao().upsertTransfer(current.copy(state = "paused", lastError = error, updatedAt = now))
        db.syncDao().upsertTransferRetry(AndroidTransferRetryEntity(transfer.transferId, attempts, retryAt, error, now))
    }

    private suspend fun nextAttempt(transfer: SyncBlobTransferEntity, source: String): SyncBlobTransferEntity {
        val current = db.syncDao().transfer(transfer.transferId) ?: transfer
        return current.copy(
            sourceKind = source, state = "pending", attemptGeneration = Math.addExact(current.attemptGeneration, 1),
            lastError = null, updatedAt = ProtocolTime.now(),
        ).also { db.syncDao().upsertTransfer(it) }
    }

    private suspend fun scheduleRetry() {
        retryJob?.cancel()
        val next = listOfNotNull(db.syncDao().nextTransferRetryAt(), db.syncDao().nextBlobRouteRetryAt()).minOrNull() ?: return
        val delayMs = (Instant.parse(next).toEpochMilli() - System.currentTimeMillis()).coerceAtLeast(0)
        retryJob = scope.launch { delay(delayMs); wake() }
    }
}
