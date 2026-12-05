package com.purepaste.app.sync

import com.purepaste.app.storage.PendingDelivery
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

class SyncScheduler(
    private val scope: CoroutineScope,
    private val repository: SyncRepository,
    private val deliverHub: suspend (EventRecord) -> Unit,
    private val deliverPeer: suspend (String, EventRecord) -> Unit,
) {
    private val signals = Channel<Unit>(Channel.CONFLATED)
    private val running = AtomicBoolean(false)
    private val realtime = Semaphore(4)
    private val backfill = Semaphore(1)
    private val activeDeliveries = ConcurrentHashMap.newKeySet<Job>()
    private var job: Job? = null

    fun start() {
        if (!running.compareAndSet(false, true)) return
        job = scope.launch { for (ignored in signals) drain() }
        wake()
    }

    fun wake() { signals.trySend(Unit) }
    fun stop() {
        running.set(false)
        job?.cancel(); job = null
        activeDeliveries.toList().forEach { it.cancel() }
        activeDeliveries.clear()
    }

    private suspend fun drain() {
        if (!running.get()) return
        repository.pending(100).forEach { delivery ->
            val launched = scope.launch {
                val semaphore = if (delivery.lane == "realtime" || delivery.lane == "meta") realtime else backfill
                semaphore.withPermit { deliver(delivery) }
            }
            activeDeliveries += launched
            launched.invokeOnCompletion { activeDeliveries -= launched }
        }
    }

    private suspend fun deliver(delivery: PendingDelivery) {
        if (!repository.markInFlight(delivery)) return
        val record = repository.recordFor(delivery.outboxId) ?: return
        runCatching {
            if (delivery.targetScope == "hub") deliverHub(record) else deliverPeer(delivery.targetScope.removePrefix("peer:"), record)
        }.onSuccess { }
            .onFailure {
                val schedule = longArrayOf(2, 5, 15, 30, 60, 300)
                val seconds = schedule[minOf(delivery.attempts, schedule.lastIndex)]
                withContext(NonCancellable) { repository.markRetry(delivery, seconds, it.message ?: "delivery_failed") }
                scope.launch { delay(seconds * 1000); wake() }
            }
        wake()
    }
}
