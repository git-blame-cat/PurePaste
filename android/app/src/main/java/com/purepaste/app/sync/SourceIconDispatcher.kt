package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.storage.AndroidSourceIconTaskEntity
import com.purepaste.app.storage.PurePasteDatabase
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

class SourceIconDispatcher(
    private val scope: CoroutineScope,
    private val db: PurePasteDatabase,
    private val iconRoot: File,
    private val upload: suspend (ByteArray) -> String,
    private val download: suspend (String) -> ByteArray,
) {
    private val signal = Channel<Unit>(Channel.CONFLATED)
    private val running = AtomicBoolean(false)
    private var job: Job? = null
    private var retryJob: Job? = null

    fun start() {
        if (!running.compareAndSet(false, true)) return
        iconRoot.mkdirs()
        job = scope.launch { for (ignored in signal) drain() }
        wake()
    }
    fun stop() { running.set(false); job?.cancel(); retryJob?.cancel(); job = null; retryJob = null }
    fun wake() { signal.trySend(Unit) }

    private suspend fun drain() {
        db.syncDao().pendingIconTasks(ProtocolTime.now(), 16).forEach { task ->
            runCatching {
                val existing = task.localFile?.let(::File)?.takeIf(File::isFile)
                if (existing != null) {
                    val bytes = existing.readBytes()
                    require(ProtocolCrypto.sha256Hex(bytes) == task.iconHash)
                    require(upload(bytes) == task.iconHash)
                    existing
                } else {
                    val bytes = download(task.iconHash)
                    require(ProtocolCrypto.sha256Hex(bytes) == task.iconHash)
                    val target = File(iconRoot, "${task.iconHash}.png")
                    val temporary = File(iconRoot, ".${task.iconHash}.${System.nanoTime()}.tmp")
                    temporary.writeBytes(bytes)
                    Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                    require(upload(bytes) == task.iconHash)
                    target
                }
            }.onSuccess { file ->
                db.syncDao().upsertIconTask(task.copy(localFile = file.absolutePath, state = "completed", nextRetryAt = null, lastError = null, updatedAt = ProtocolTime.now()))
            }.onFailure { error ->
                val attempts = task.attempts + 1
                val delays = longArrayOf(2, 5, 15, 30, 60, 300)
                val now = ProtocolTime.now()
                db.syncDao().upsertIconTask(task.copy(
                    attempts = attempts, nextRetryAt = ProtocolTime.plusSeconds(now, delays[minOf(attempts - 1, delays.lastIndex)]),
                    lastError = error.message?.take(512) ?: "icon_transfer_failed", updatedAt = now,
                ))
            }
        }
        scheduleNext()
    }

    private suspend fun scheduleNext() {
        retryJob?.cancel()
        val next = db.syncDao().nextIconRetryAt() ?: return
        val millis = (Instant.parse(next).toEpochMilli() - System.currentTimeMillis()).coerceAtLeast(0)
        retryJob = scope.launch { delay(millis); wake() }
    }
}
