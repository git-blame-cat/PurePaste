package com.purepaste.app.sync

import com.purepaste.app.clipboard.SourceIconFiles
import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.system.Os
import android.system.OsConstants
import com.purepaste.app.crypto.CompressionKind
import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.StorageFiles
import com.purepaste.app.storage.SyncItemBlobDetail
import com.purepaste.app.storage.inImmediateTransaction
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.json.JSONArray
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.InputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.Collections
import java.util.TreeMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

data class BlobChunkManifest(val index: Int, val length: Int, val sha256: String)
data class DownloadedBlobChunk(val bytes: ByteArray, val declaredLength: Int, val declaredSha256: String)

/**
 * Protocol Suite v3 零拷贝 4 MiB 分块传输引擎：
 * - 上传 / LAN 被动直读：直接按 offset 从 local_path seek 读取单块，先复核块级明文 SHA-256，再用确定性 HKDF nonce 即时加密，零双份密文落盘；
 * - 下载：支持 LAN（4 路并发）与 Hub（2 路并发），校验块级密文 SHA-256 + AEAD AAD + 整文件明文 SHA-256 + blob_id，原子发布；
 * - 实时维护 Stage 2 内存活跃传输列表（供卡片进度条与传输中心直接观察）。
 */
class BlobTransferEngine(
    private val context: Context,
    private val db: PurePasteDatabase,
    private val filesRoot: File,
) {
    companion object {
        /** ZIP 归档的旁路展开视图目录（与 local_path=archive.zip 同级）。 */
        fun extractedDirForZipBlob(localPath: String): File =
            File(File(localPath).parentFile, "extracted")

        /** 按 64 KiB 分段读取网络流并即时回调已读字节数，让进度条与 MB/s 速率平滑实时刷新。 */
        fun readStreamWithProgress(input: InputStream, expectedLength: Int = -1, onDelta: ((Int) -> Unit)? = null): ByteArray {
            val initCap = if (expectedLength in 1..(16 * 1024 * 1024)) expectedLength else 65536
            val out = ByteArrayOutputStream(initCap)
            val buf = ByteArray(65536)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                if (n > 0) {
                    out.write(buf, 0, n)
                    onDelta?.invoke(n)
                }
            }
            return out.toByteArray()
        }
    }

    /** 0.5s 滑动窗口实时速率计（零性能开销，消除从 t=0 全程平均导致的两端偏差与迟钝响应）。 */
    private class SlidingSpeedMeter(private val windowNs: Long = 500_000_000L) {
        private val samples = ArrayDeque<Pair<Long, Long>>(16)
        private var started = false

        fun sample(nowNs: Long, totalBytes: Long): Long {
            if (!started) {
                started = true
                samples.addLast(nowNs to 0L)
            }
            val last = samples.lastOrNull()
            if (last != null && nowNs - last.first < 40_000_000L) {
                samples.removeLast()
            }
            samples.addLast(nowNs to totalBytes)
            while (samples.size >= 2 && nowNs - samples[1].first >= windowNs) {
                samples.removeFirst()
            }
            val anchor = samples.firstOrNull() ?: return 0L
            val dtNs = nowNs - anchor.first
            if (dtNs < 50_000_000L) return 0L
            val delta = maxOf(0L, totalBytes - anchor.second)
            return (delta / (dtNs / 1_000_000_000.0)).toLong()
        }
    }

    private data class LanServeTracker(
        val startedChunks: MutableSet<Int>,
        val servedChunks: MutableSet<Int>,
        var servedBytes: Long,
        val speed: SlidingSpeedMeter = SlidingSpeedMeter(),
        var lastPublishNs: Long = 0L,
        var lastActivityNs: Long = System.nanoTime(),
        var idleTimeoutMs: Long = 4_000L,
        var cleanupJob: Job? = null,
    )

    private val activeMap = ConcurrentHashMap<String, LiveTransferState>()
    private val activeJobs = ConcurrentHashMap<String, MutableSet<Job>>()
    private val activeCalls = ConcurrentHashMap<String, MutableSet<okhttp3.Call>>()
    private val lanServeTrackers = HashMap<String, LanServeTracker>()
    private val lanServeLock = Any()
    private val lanServeScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val transfersMutable = MutableStateFlow<List<LiveTransferState>>(emptyList())
    val transfers: StateFlow<List<LiveTransferState>> = transfersMutable.asStateFlow()

    private fun publish(state: LiveTransferState) {
        activeMap[state.transferId] = state
        transfersMutable.value = activeMap.values.sortedByDescending { it.updatedAtMs }.take(50)
    }

    private fun removeTransfer(transferId: String) {
        if (activeMap.remove(transferId) != null) {
            transfersMutable.value = activeMap.values.sortedByDescending { it.updatedAtMs }.take(50)
        }
    }

    fun trackCall(syncKey: String, call: okhttp3.Call) {
        activeCalls.computeIfAbsent(syncKey) { Collections.newSetFromMap(ConcurrentHashMap()) }.add(call)
    }

    private fun trackJob(syncKey: String, job: Job?) {
        if (job == null) return
        activeJobs.computeIfAbsent(syncKey) { Collections.newSetFromMap(ConcurrentHashMap()) }.add(job)
    }

    private fun untrackJob(syncKey: String, job: Job?) {
        if (job == null) return
        val remaining = activeJobs[syncKey] ?: return
        remaining.remove(job)
        // 仅当该条目再无在途任务时才清理槽位与 OkHttp Call 集合，避免并发任务互相抹掉取消句柄
        if (remaining.isEmpty()) {
            activeJobs.remove(syncKey, remaining)
            activeCalls.remove(syncKey)
        }
    }

    /** 毫秒级真正取消指定条目的全部活跃上传/下载（自动下载、手动下载、SAF 直写、Hub 上传全覆盖）：先取消协程再中止 OkHttp 底层连接，确保 IOException("Canceled") 统一归口为 CancellationException 而不误回退 Hub。 */
    fun cancelBySyncKey(syncKey: String) {
        activeJobs.remove(syncKey)?.forEach { runCatching { it.cancel() } }
        activeCalls.remove(syncKey)?.forEach { runCatching { it.cancel() } }
        activeMap.entries.removeIf { (tid, st) ->
            st.syncKey == syncKey && !tid.startsWith("lan-serve:") && st.state in setOf("running", "pending")
        }
        transfersMutable.value = activeMap.values.sortedByDescending { it.updatedAtMs }.take(50)
    }

    /** 对端开始拉取分块时调用：仅当 chunk 0 已被服务过或空闲超 1s（真正重头重下）才重置，避免 4 路并发乱序到达把进度清零。 */
    fun beginLanChunkServe(blob: SyncItemBlobDetail, chunkIndex: Int) {
        if (blob.optional) return
        val nowNs = System.nanoTime()
        synchronized(lanServeLock) {
            val existing = lanServeTrackers[blob.syncKey]
            if (existing != null) {
                val isGenuineRestart = chunkIndex == 0 && (0 in existing.startedChunks || nowNs - existing.lastActivityNs >= 1_000_000_000L)
                if (isGenuineRestart) {
                    existing.cleanupJob?.cancel()
                    lanServeTrackers[blob.syncKey] = LanServeTracker(mutableSetOf(chunkIndex), HashSet(), 0L, lastActivityNs = nowNs)
                } else {
                    existing.startedChunks.add(chunkIndex)
                    existing.lastActivityNs = nowNs
                }
            } else {
                lanServeTrackers[blob.syncKey] = LanServeTracker(mutableSetOf(chunkIndex), HashSet(), 0L, lastActivityNs = nowNs)
            }
        }
    }

    /** LAN 服务端流式推进发送进度（单层 120ms 节流 + 0.5s 滑动窗口实时测速，每文件仅启动 1 个看门狗协程）。 */
    fun recordLanBytesWritten(blob: SyncItemBlobDetail, chunkIndex: Int, plainDelta: Long, chunkFinished: Boolean) {
        if (blob.optional) return
        val nowNs = System.nanoTime()
        val transferId = "lan-serve:${blob.blobId}"
        val doneCount: Int
        val servedBytes: Long
        var bps = 0L
        val shouldPublish: Boolean
        synchronized(lanServeLock) {
            val tracker = lanServeTrackers.getOrPut(blob.syncKey) {
                LanServeTracker(mutableSetOf(chunkIndex), HashSet(), 0L, lastActivityNs = nowNs)
            }
            if (plainDelta > 0L) {
                tracker.servedBytes = minOf(blob.plaintextBytes, tracker.servedBytes + plainDelta)
            }
            if (chunkFinished) {
                tracker.servedChunks.add(chunkIndex)
            }
            doneCount = tracker.servedChunks.size
            servedBytes = tracker.servedBytes
            val isDone = doneCount >= blob.chunkCount || servedBytes >= blob.plaintextBytes
            tracker.lastActivityNs = nowNs
            tracker.idleTimeoutMs = if (isDone) 1_200L else 4_000L
            shouldPublish = isDone || (nowNs - tracker.lastPublishNs >= 120_000_000L)
            if (shouldPublish) {
                tracker.lastPublishNs = nowNs
                bps = tracker.speed.sample(nowNs, servedBytes)
            }
            if (tracker.cleanupJob == null) {
                val captured = tracker
                tracker.cleanupJob = lanServeScope.launch {
                    while (true) {
                        val waitMs = synchronized(lanServeLock) {
                            val current = lanServeTrackers[blob.syncKey]
                            if (current !== captured) return@launch
                            val elapsedMs = (System.nanoTime() - captured.lastActivityNs) / 1_000_000L
                            captured.idleTimeoutMs - elapsedMs
                        }
                        if (waitMs <= 0L) {
                            finishLanServe(blob.syncKey, transferId, blob.chunkCount, blob.plaintextBytes)
                            return@launch
                        }
                        delay(maxOf(100L, waitMs))
                    }
                }
            }
        }
        if (shouldPublish) {
            publish(
                LiveTransferState(
                    transferId = transferId,
                    syncKey = blob.syncKey,
                    blobId = blob.blobId,
                    direction = "upload",
                    sourceKind = "lan",
                    state = "running",
                    plaintextBytes = blob.plaintextBytes,
                    doneChunks = doneCount,
                    totalChunks = blob.chunkCount,
                    bytesPerSecond = bps,
                    doneBytes = servedBytes,
                ),
            )
        }
    }

    /** 收到对端 complete ACK 后立刻收起发送进度条，与对端亮绿标精确同步。 */
    fun completeLanServe(syncKey: String) {
        synchronized(lanServeLock) {
            lanServeTrackers.remove(syncKey)?.cleanupJob?.cancel()
        }
        activeMap.entries.forEach { (tid, cur) ->
            if (tid.startsWith("lan-serve:") && cur.syncKey == syncKey && cur.state == "running") {
                publish(cur.copy(state = "completed", doneChunks = cur.totalChunks, doneBytes = cur.plaintextBytes, bytesPerSecond = 0L, updatedAtMs = System.currentTimeMillis()))
            }
        }
    }

    private fun finishLanServe(syncKey: String, transferId: String, chunkCount: Int, plaintextBytes: Long) {
        synchronized(lanServeLock) { lanServeTrackers.remove(syncKey) }
        activeMap[transferId]?.let { cur ->
            if (cur.state == "running") {
                publish(cur.copy(state = "completed", doneChunks = chunkCount, doneBytes = plaintextBytes, bytesPerSecond = 0L, updatedAtMs = System.currentTimeMillis()))
            }
        }
    }

    /** 核验标记 local_available=1 的本地源文件是否仍可读（覆盖常规文件、live:// 内存 FD 与 SAF content:// URI）。 */
    fun isLocalBlobReadable(blob: SyncItemBlobDetail): Boolean {
        if (!blob.localAvailable) return false
        val path = blob.localPath?.takeIf(String::isNotBlank) ?: return false
        return when {
            LiveShareFdStore.isLivePath(path) -> LiveShareFdStore.get(path) != null
            path.startsWith("content://") -> {
                val uri = Uri.parse(path)
                !DocumentsContract.isTreeUri(uri) && SafFileHelper.isExternalUriReadable(context, uri, isTree = false)
            }
            else -> File(path).isFile
        }
    }

    /** 惰性批量将已缺失的本地 Blob 降级为 local_available=0（仅更新 sync_item_blobs，不污染本机卡片状态）。 */
    suspend fun markBlobsLocalUnavailable(blobs: List<SyncItemBlobDetail>) {
        if (blobs.isEmpty()) return
        val now = ProtocolTime.now()
        db.inImmediateTransaction {
            val dao = db.syncDao()
            for (b in blobs) {
                dao.markBlobLocalUnavailable(b.syncKey, b.blobId, now)
            }
        }
    }

    /** 清理传输中心所有已完成、失败或暂停记录，保留进行中任务。 */
    fun clearFinished(): Int {
        var removed = 0
        val it = activeMap.entries.iterator()
        while (it.hasNext()) {
            if (it.next().value.state in setOf("completed", "failed", "paused")) {
                it.remove()
                removed++
            }
        }
        if (removed > 0) {
            transfersMutable.value = activeMap.values.sortedByDescending { it.updatedAtMs }.take(50)
        }
        return removed
    }

    /** 上传/下载共用的 120ms 节流进度发布器与取消/失败统一收口器。 */
    private inner class TransferProgressTracker(
        val transferId: String,
        val blob: SyncItemBlobDetail,
        val direction: String,
        val sourceKind: String,
        val enabled: Boolean,
        val initialBytes: Long = 0L,
        initialDone: Set<Int> = emptySet(),
    ) {
        private val lock = Any()
        private val done = initialDone.toMutableSet()
        private val speed = SlidingSpeedMeter()
        private val streamedBytes = AtomicLong(0L)
        private val lastPublishNs = AtomicLong(0L)

        fun start(job: Job?) {
            if (!enabled) return
            trackJob(blob.syncKey, job)
            publish(LiveTransferState(transferId, blob.syncKey, blob.blobId, direction, sourceKind, "running", blob.plaintextBytes, done.size, blob.chunkCount, doneBytes = initialBytes))
        }

        fun isChunkDone(idx: Int): Boolean = synchronized(lock) { idx in done }

        fun onDelta(delta: Int) {
            val runBytes = streamedBytes.addAndGet(delta.toLong())
            if (!enabled) return
            val nowNs = System.nanoTime()
            val prev = lastPublishNs.get()
            if (nowNs - prev >= 120_000_000L && lastPublishNs.compareAndSet(prev, nowNs)) {
                publishRunning(nowNs, runBytes, synchronized(lock) { done.size })
            }
        }

        fun onChunkDone(idx: Int) {
            val countDone = synchronized(lock) { done.add(idx); done.size }
            if (!enabled) return
            val nowNs = System.nanoTime()
            if (countDone >= blob.chunkCount || nowNs - lastPublishNs.get() >= 120_000_000L) {
                lastPublishNs.set(nowNs)
                publishRunning(nowNs, streamedBytes.get(), countDone)
            }
        }

        fun onCompleted() {
            if (enabled) {
                publish(LiveTransferState(transferId, blob.syncKey, blob.blobId, direction, sourceKind, "completed", blob.plaintextBytes, blob.chunkCount, blob.chunkCount, doneBytes = blob.plaintextBytes))
            }
        }

        fun handleFailure(err: Throwable, job: Job?): Nothing {
            if (err is CancellationException || job?.isCancelled == true) {
                if (enabled) removeTransfer(transferId)
                throw (err as? CancellationException) ?: CancellationException("transfer_cancelled")
            }
            if (enabled) {
                val countDone = synchronized(lock) { done.size }
                publish(LiveTransferState(transferId, blob.syncKey, blob.blobId, direction, sourceKind, "failed", blob.plaintextBytes, countDone, blob.chunkCount, err.message))
            }
            throw err
        }

        fun finish(job: Job?) {
            if (enabled) untrackJob(blob.syncKey, job)
        }

        private fun publishRunning(nowNs: Long, runBytes: Long, countDone: Int) {
            val bps = synchronized(lock) { speed.sample(nowNs, runBytes) }
            val shownBytes = minOf(blob.plaintextBytes, initialBytes + runBytes)
            publish(LiveTransferState(transferId, blob.syncKey, blob.blobId, direction, sourceKind, "running", blob.plaintextBytes, countDone, blob.chunkCount, bytesPerSecond = bps, doneBytes = shownBytes))
        }
    }

    /** 扫描本地文件计算 plaintext_sha256 与 4 MiB 块级明文 SHA-256 清单，返回完整 SyncItemBlobDetail。 */
    suspend fun indexLocalFile(
        syncKey: String,
        file: File,
        role: String,
        optional: Boolean,
        isZip: Boolean,
        fileName: String?,
        keys: DerivedKeys,
    ): SyncItemBlobDetail = withContext(Dispatchers.IO) {
        require(file.isFile) { "local_blob_missing" }
        val totalBytes = file.length()
        val chunkCount = if (totalBytes == 0L) 1 else ((totalBytes - 1L) / BLOB_CHUNK_BYTES + 1L).toInt()
        val fullDigest = MessageDigest.getInstance("SHA-256")
        val chunkHashes = JSONArray()
        file.inputStream().use { input ->
            val buf = ByteArray(128 * 1024)
            for (idx in 0 until chunkCount) {
                val expected = minOf(BLOB_CHUNK_BYTES.toLong(), totalBytes - idx.toLong() * BLOB_CHUNK_BYTES).coerceAtLeast(0L).toInt()
                val chunkDigest = MessageDigest.getInstance("SHA-256")
                var rem = expected
                while (rem > 0) {
                    val n = input.read(buf, 0, minOf(buf.size, rem))
                    if (n < 0) break
                    fullDigest.update(buf, 0, n)
                    chunkDigest.update(buf, 0, n)
                    rem -= n
                }
                chunkHashes.put(ProtocolCrypto.hex(chunkDigest.digest()))
            }
        }
        val plainSha = ProtocolCrypto.hex(fullDigest.digest())
        val blobId = ProtocolCrypto.blobId(keys.blobIdKey, plainSha)
        return@withContext SyncItemBlobDetail(
            syncKey = syncKey,
            blobId = blobId,
            role = role,
            optional = optional,
            plaintextSha256 = plainSha,
            chunkHashesJson = chunkHashes.toString(),
            plaintextBytes = totalBytes,
            ciphertextBytes = 0L,
            chunkSize = BLOB_CHUNK_BYTES,
            chunkCount = chunkCount,
            isZip = isZip,
            fileName = fileName ?: file.name,
            localPath = file.absolutePath,
            cloudAvailable = false,
            localAvailable = true,
            updatedAt = ProtocolTime.now(),
        )
    }

    /** 流式扫描可持久化 SAF content:// 外置单文件计算整文件与 4 MiB 块级明文 SHA-256（零本地拷贝、零缓存配额占用）。 */
    suspend fun indexContentUri(
        syncKey: String,
        uri: Uri,
        role: String,
        optional: Boolean,
        isZip: Boolean,
        fileName: String?,
        keys: DerivedKeys,
    ): SyncItemBlobDetail = withContext(Dispatchers.IO) {
        val fullDigest = MessageDigest.getInstance("SHA-256")
        val chunkHashes = JSONArray()
        var totalBytes = 0L
        var chunkCount = 0
        val input = context.contentResolver.openInputStream(uri)
            ?: throw IllegalArgumentException("share_uri_unreadable")
        input.use { stream ->
            val buf = ByteArray(128 * 1024)
            var chunkDigest = MessageDigest.getInstance("SHA-256")
            var inChunk = 0
            while (true) {
                val maxRead = minOf(buf.size, BLOB_CHUNK_BYTES - inChunk)
                val n = stream.read(buf, 0, maxRead)
                if (n < 0) break
                if (n == 0) continue
                fullDigest.update(buf, 0, n)
                chunkDigest.update(buf, 0, n)
                totalBytes += n.toLong()
                inChunk += n
                if (inChunk >= BLOB_CHUNK_BYTES) {
                    chunkHashes.put(ProtocolCrypto.hex(chunkDigest.digest()))
                    chunkCount++
                    chunkDigest = MessageDigest.getInstance("SHA-256")
                    inChunk = 0
                }
            }
            if (inChunk > 0 || chunkCount == 0) {
                chunkHashes.put(ProtocolCrypto.hex(chunkDigest.digest()))
                chunkCount++
            }
        }
        val plainSha = ProtocolCrypto.hex(fullDigest.digest())
        val blobId = ProtocolCrypto.blobId(keys.blobIdKey, plainSha)
        SyncItemBlobDetail(
            syncKey = syncKey,
            blobId = blobId,
            role = role,
            optional = optional,
            plaintextSha256 = plainSha,
            chunkHashesJson = chunkHashes.toString(),
            plaintextBytes = totalBytes,
            ciphertextBytes = 0L,
            chunkSize = BLOB_CHUNK_BYTES,
            chunkCount = chunkCount,
            isZip = isZip,
            fileName = fileName,
            localPath = uri.toString(),
            cloudAvailable = false,
            localAvailable = true,
            updatedAt = ProtocolTime.now(),
        )
    }

    /** 零拷贝按需加密单个分块（确定性 nonce + 块级明文 SHA-256 防毒丸复核；同时支持沙箱常规文件与 SAF content:// 外置 URI）。 */
    fun sealChunkZeroCopy(blob: SyncItemBlobDetail, chunkIndex: Int, keys: DerivedKeys): Pair<ByteArray, String> {
        require(chunkIndex in 0 until blob.chunkCount) { "chunk_index_out_of_range" }
        val localPath = blob.localPath ?: throw ProtocolFailure("blob_source_missing")
        val offset = chunkIndex.toLong() * blob.chunkSize.toLong()
        val length = minOf(blob.chunkSize.toLong(), blob.plaintextBytes - offset).coerceAtLeast(0L).toInt()
        val plain = ByteArray(length)
        if (length > 0) {
            if (LiveShareFdStore.isLivePath(localPath)) {
                val pfd = LiveShareFdStore.get(localPath) ?: throw ProtocolFailure("blob_source_missing")
                LiveShareFdStore.readFullyPread(pfd.fileDescriptor, plain, offset)
            } else if (localPath.startsWith("content://")) {
                val pfd = try {
                    context.contentResolver.openFileDescriptor(Uri.parse(localPath), "r")
                } catch (_: FileNotFoundException) {
                    null
                } catch (_: SecurityException) {
                    null
                } catch (_: IllegalArgumentException) {
                    null
                } ?: throw ProtocolFailure("blob_source_missing")
                pfd.use { desc ->
                    val isReg = runCatching { OsConstants.S_ISREG(Os.fstat(desc.fileDescriptor).st_mode) }.getOrDefault(false)
                    if (isReg) {
                        java.io.FileInputStream(desc.fileDescriptor).channel.use { fc ->
                            val bb = ByteBuffer.wrap(plain)
                            var pos = offset
                            while (bb.hasRemaining()) {
                                val n = fc.read(bb, pos)
                                if (n <= 0) throw ProtocolFailure("blob_source_eof")
                                pos += n.toLong()
                            }
                        }
                    } else {
                        java.io.FileInputStream(desc.fileDescriptor).use { input ->
                            var toSkip = offset
                            val skipBuf = ByteArray(65536)
                            while (toSkip > 0L) {
                                val n = input.read(skipBuf, 0, minOf(skipBuf.size.toLong(), toSkip).toInt())
                                if (n <= 0) throw ProtocolFailure("blob_source_eof")
                                toSkip -= n.toLong()
                            }
                            var read = 0
                            while (read < length) {
                                val n = input.read(plain, read, length - read)
                                if (n <= 0) throw ProtocolFailure("blob_source_eof")
                                read += n
                            }
                        }
                    }
                }
            } else {
                val file = File(localPath).takeIf(File::isFile) ?: throw ProtocolFailure("blob_source_missing")
                try {
                    RandomAccessFile(file, "r").use { raf ->
                        raf.seek(offset)
                        raf.readFully(plain)
                    }
                } catch (_: FileNotFoundException) {
                    throw ProtocolFailure("blob_source_missing")
                }
            }
        }
        // 块级明文 SHA-256 防毒丸复核（源文件被篡改时立即拒绝发送）
        val hashes = runCatching { JSONArray(blob.chunkHashesJson) }.getOrNull()
        if (hashes != null && chunkIndex < hashes.length()) {
            val expectedChunkSha = hashes.optString(chunkIndex, "")
            if (expectedChunkSha.length == 64 && ProtocolCrypto.sha256Hex(plain) != expectedChunkSha) {
                throw ProtocolFailure("blob_source_changed")
            }
        }
        val allowZstd = !blob.isZip && blob.role == "file" && !isAlreadyCompressedName(blob.fileName)
        val (prepared, flags) = if (allowZstd) {
            ProtocolCrypto.preparePayload(plain, CompressionKind.SINGLE_FILE)
        } else {
            plain to 0.toByte()
        }
        val nonce = ProtocolCrypto.deterministicChunkNonce(
            encKey = keys.encKey,
            blobIdHex = blob.blobId,
            spaceId = keys.spaceId,
            keyEpoch = keys.keyEpoch,
            chunkIndex = chunkIndex,
            chunkCount = blob.chunkCount,
        )
        val aad = ProtocolCrypto.blobChunkAad(keys.spaceId, keys.keyEpoch, blob.blobId, chunkIndex, blob.chunkCount, flags)
        val envelope = ProtocolCrypto.seal(prepared, keys.encKey, aad, flags, nonce)
        return envelope to ProtocolCrypto.sha256Hex(envelope)
    }

    private fun isTransientChunkError(err: Throwable): Boolean {
        if (err is CancellationException) return false
        if (err is java.io.IOException) return true
        val code = (err as? ProtocolFailure)?.code ?: return false
        val status = code.substringAfterLast('_').toIntOrNull() ?: return false
        return status == 408 || status == 409 || status == 429 || status in 500..599
    }

    /** 单块瞬时网络/5xx/409 conflict 最多重试 2 次（300ms / 600ms），按块高水位防重试重复记账。 */
    private suspend fun <T> withChunkRetry(
        onDelta: (Int) -> Unit,
        block: suspend ((Int) -> Unit) -> T,
    ): T {
        var highWater = 0
        for (attempt in 0..2) {
            var attemptBytes = 0
            try {
                return block { n ->
                    if (n > 0) {
                        attemptBytes += n
                        if (attemptBytes > highWater) {
                            val diff = attemptBytes - highWater
                            highWater = attemptBytes
                            onDelta(diff)
                        }
                    }
                }
            } catch (err: Throwable) {
                if (attempt == 2 || !isTransientChunkError(err)) throw err
                delay(300L * (attempt + 1))
            }
        }
        error("unreachable")
    }

    /** 零拷贝上传 Blob 到 Hub（HEAD 断点续传 + 4 路并发 + 单块瞬断重试 + complete），返回 complete 推进后的 latest_seq。 */
    suspend fun uploadBlobToHub(blob: SyncItemBlobDetail, keys: DerivedKeys, hub: HubClient): Long = withContext(Dispatchers.IO) {
        val (alreadyComplete, uploadedSet) = hub.headBlob(blob.blobId)
        if (alreadyComplete) {
            db.syncDao().setBlobCloudAvailable(blob.blobId, true, ProtocolTime.now())
            return@withContext 0L
        }
        val initialBytes = minOf(blob.plaintextBytes, uploadedSet.size.toLong() * blob.chunkSize.toLong())
        val tracker = TransferProgressTracker("upload:${blob.blobId}", blob, "upload", "hub", enabled = true, initialBytes = initialBytes, initialDone = uploadedSet)
        val manifests = arrayOfNulls<BlobChunkManifest>(blob.chunkCount)
        val sem = Semaphore(4)
        val curJob = currentCoroutineContext()[Job]
        tracker.start(curJob)
        try {
            coroutineScope {
                (0 until blob.chunkCount).map { idx ->
                    async {
                        sem.withPermit {
                            val (cipher, sha) = sealChunkZeroCopy(blob, idx, keys)
                            manifests[idx] = BlobChunkManifest(idx, cipher.size, sha)
                            if (!tracker.isChunkDone(idx)) {
                                withChunkRetry(tracker::onDelta) { reportDelta ->
                                    hub.putBlobChunk(
                                        blobId = blob.blobId, index = idx, chunkCount = blob.chunkCount,
                                        bytes = cipher, sha256 = sha,
                                        onCallCreated = { call -> trackCall(blob.syncKey, call) },
                                        onBytesWritten = reportDelta,
                                    )
                                }
                                tracker.onChunkDone(idx)
                            }
                        }
                    }
                }.awaitAll()
            }
            val manifestList = manifests.map { requireNotNull(it) }
            val bumpedSeq = hub.completeBlob(blob.blobId, manifestList, manifestList.sumOf { it.length.toLong() })
            db.syncDao().setBlobCloudAvailable(blob.blobId, true, ProtocolTime.now())
            tracker.onCompleted()
            bumpedSeq
        } catch (err: Throwable) {
            tracker.handleFailure(err, curJob)
        } finally {
            tracker.finish(curJob)
        }
    }

    /** 统一并发分块下载核心：4 路 LAN / 2 路 Hub 并发拉取 + 按块序重组写盘 + 边写边算整文件 SHA-256 + 毫秒级取消。 */
    private suspend fun downloadChunksOrdered(
        blob: SyncItemBlobDetail,
        keys: DerivedKeys,
        sourceKind: String,
        trackTransfer: Boolean,
        publishCompleted: Boolean,
        fetchChunk: suspend (Int, (Int) -> Unit) -> DownloadedBlobChunk,
        writeOrdered: (ByteArray) -> Unit,
    ): String {
        val tracker = TransferProgressTracker("download:${blob.blobId}", blob, "download", sourceKind, enabled = trackTransfer)
        val writeLock = Any()
        val curJob = currentCoroutineContext()[Job]
        tracker.start(curJob)

        val sem = Semaphore(4)
        val fullDigest = MessageDigest.getInstance("SHA-256")
        val pendingChunks = TreeMap<Int, ByteArray>()
        var nextWriteIdx = 0
        var writtenTotal = 0L
        try {
            coroutineScope {
                (0 until blob.chunkCount).map { idx ->
                    async {
                        sem.withPermit {
                            val expectedPlainLen = minOf(blob.chunkSize.toLong(), blob.plaintextBytes - idx.toLong() * blob.chunkSize.toLong()).coerceAtLeast(0L).toInt()
                            val chunk = withChunkRetry(tracker::onDelta) { reportDelta ->
                                fetchChunk(idx, reportDelta)
                            }
                            require(chunk.bytes.size == chunk.declaredLength) { "chunk_length_mismatch" }
                            if (chunk.declaredSha256.length == 64) {
                                require(ProtocolCrypto.sha256Hex(chunk.bytes) == chunk.declaredSha256) { "chunk_sha256_mismatch" }
                            }
                            val (prepared, flags) = ProtocolCrypto.open(chunk.bytes, keys.encKey) { f ->
                                ProtocolCrypto.blobChunkAad(keys.spaceId, keys.keyEpoch, blob.blobId, idx, blob.chunkCount, f)
                            }
                            require(!blob.isZip || flags.toInt() == 0) { "zip_outer_must_not_be_zstd" }
                            val plain = ProtocolCrypto.restorePayload(prepared, flags, expectedPlainLen)
                            require(plain.size == expectedPlainLen) { "chunk_plaintext_length_mismatch" }
                            // 按块序 0,1,2... 顺序落盘并边写边算整文件 SHA-256（杜绝 FUSE 乱序写卡顿并省去二次全盘重读）
                            synchronized(writeLock) {
                                pendingChunks[idx] = plain
                                while (true) {
                                    val ordered = pendingChunks.remove(nextWriteIdx) ?: break
                                    writeOrdered(ordered)
                                    fullDigest.update(ordered)
                                    writtenTotal += ordered.size.toLong()
                                    nextWriteIdx++
                                }
                            }
                            tracker.onChunkDone(idx)
                        }
                    }
                }.awaitAll()
            }
            require(writtenTotal == blob.plaintextBytes && pendingChunks.isEmpty()) { "blob_size_mismatch" }
            val actualSha = ProtocolCrypto.hex(fullDigest.digest())
            require(actualSha == blob.plaintextSha256.lowercase()) { "blob_sha256_mismatch" }
            require(ProtocolCrypto.blobId(keys.blobIdKey, actualSha) == blob.blobId) { "blob_id_mismatch" }
            if (publishCompleted) tracker.onCompleted()
            return actualSha
        } catch (err: Throwable) {
            tracker.handleFailure(err, curJob)
        } finally {
            tracker.finish(curJob)
        }
    }

    /** 下载 Blob 到应用内临时文件并按需发布到托管目录。 */
    suspend fun downloadBlob(
        blob: SyncItemBlobDetail,
        keys: DerivedKeys,
        sourceKind: String,
        stageOnly: Boolean = false,
        fetchChunk: suspend (Int, (Int) -> Unit) -> DownloadedBlobChunk,
    ): File = withContext(Dispatchers.IO) {
        val stagingDir = File(filesRoot, "downloads").apply { mkdirs() }
        val tempFile = File(stagingDir, ".${blob.blobId}-${System.nanoTime()}.part")
        try {
            val actualSha = FileOutputStream(tempFile).use { fos ->
                val sha = downloadChunksOrdered(
                    blob = blob, keys = keys, sourceKind = sourceKind,
                    trackTransfer = !blob.optional, publishCompleted = stageOnly,
                    fetchChunk = fetchChunk,
                    writeOrdered = { ordered -> fos.write(ordered) },
                )
                fos.flush()
                sha
            }
            if (stageOnly) return@withContext tempFile

            val published = publishVerifiedBlob(blob, tempFile, actualSha)
            val ts = ProtocolTime.now()
            if (blob.optional) {
                db.syncDao().setOptionalBlobLocalAvailable(blob.blobId, published.absolutePath, ts)
            } else {
                db.syncDao().setBlobLocalAvailable(blob.syncKey, blob.blobId, published.absolutePath, ts)
                publish(LiveTransferState("download:${blob.blobId}", blob.syncKey, blob.blobId, "download", sourceKind, "completed", blob.plaintextBytes, blob.chunkCount, blob.chunkCount, doneBytes = blob.plaintextBytes))
            }
            published
        } catch (err: Throwable) {
            tempFile.delete()
            throw err
        }
    }

    /** 直接向外部 FileChannel（Android SAF ParcelFileDescriptor）顺序流式直写（零临时文件、零占应用空间）。 */
    suspend fun downloadBlobDirectToChannel(
        blob: SyncItemBlobDetail,
        keys: DerivedKeys,
        sourceKind: String,
        channel: FileChannel,
        fetchChunk: suspend (Int, (Int) -> Unit) -> DownloadedBlobChunk,
    ) = withContext(Dispatchers.IO) {
        var offset = 0L
        downloadChunksOrdered(
            blob = blob, keys = keys, sourceKind = sourceKind,
            trackTransfer = true, publishCompleted = true,
            fetchChunk = fetchChunk,
        ) { ordered ->
            val bb = ByteBuffer.wrap(ordered)
            while (bb.hasRemaining()) {
                val written = channel.write(bb, offset)
                if (written <= 0) error("saf_channel_write_stalled")
                offset += written.toLong()
            }
        }
    }

    /** 将 LAN sync-bundle-v3 附带的单块密文直接解包验证并落盘（1-RTT 小图与图标）。 */
    suspend fun ingestSidecarBlob(blob: SyncItemBlobDetail, ciphertext: ByteArray, keys: DerivedKeys): File = withContext(Dispatchers.IO) {
        val (prepared, flags) = ProtocolCrypto.open(ciphertext, keys.encKey) { f ->
            ProtocolCrypto.blobChunkAad(keys.spaceId, keys.keyEpoch, blob.blobId, 0, 1, f)
        }
        val plain = ProtocolCrypto.restorePayload(prepared, flags, blob.plaintextBytes.toInt().coerceAtLeast(0))
        val actualSha = ProtocolCrypto.sha256Hex(plain)
        require(actualSha == blob.plaintextSha256.lowercase()) { "sidecar_sha256_mismatch" }
        val stagingDir = File(filesRoot, "downloads").apply { mkdirs() }
        val tempFile = File(stagingDir, ".sidecar-${blob.blobId.take(12)}.tmp")
        tempFile.writeBytes(plain)
        val published = publishVerifiedBlob(blob, tempFile, actualSha)
        val ts = ProtocolTime.now()
        if (blob.optional) {
            db.syncDao().setOptionalBlobLocalAvailable(blob.blobId, published.absolutePath, ts)
        } else {
            db.syncDao().setBlobLocalAvailable(blob.syncKey, blob.blobId, published.absolutePath, ts)
        }
        published
    }

    private suspend fun publishVerifiedBlob(blob: SyncItemBlobDetail, tempFile: File, actualSha: String): File {
        val target = when (blob.role) {
            "source_icon" -> {
                val dir = File(filesRoot, "app-icons").apply { mkdirs() }
                File(dir, "$actualSha.png")
            }
            "image" -> {
                val dir = File(filesRoot, "clipboard-content").apply { mkdirs() }
                val ext = StorageFiles.detectImageExtension(tempFile, blob.fileName)
                File(dir, "${blob.syncKey}.$ext")
            }
            else -> {
                val dir = File(filesRoot, "clipboard-content/received/${blob.syncKey}").apply { mkdirs() }
                if (blob.isZip) {
                    val zipFile = File(dir, "archive.zip")
                    Files.move(tempFile.toPath(), zipFile.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                    val extractDir = File(dir, "extracted").apply {
                        // SafeZip.extract 要求目标目录不存在以便原子 renameTo，绝不能提前 mkdirs()
                        if (exists()) deleteRecursively()
                    }
                    SafeZip.extract(zipFile, extractDir)
                    // 保留 archive.zip 作为 sync_item_blobs.local_path 常规文件，供后续二次分发与校验
                    return zipFile
                }
                val safeName = (blob.fileName ?: "file-${blob.blobId.take(8)}").replace(Regex("[/\\\\\\x00]"), "_").take(120)
                File(dir, safeName)
            }
        }
        target.parentFile?.mkdirs()
        Files.move(tempFile.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        if (blob.role == "source_icon") {
            SourceIconFiles.published(target)
            SourceIconFiles.refreshAccents(db, filesRoot, listOf(actualSha))
        }
        return target
    }

    private fun isAlreadyCompressedName(name: String?): Boolean {
        val ext = name?.substringAfterLast('.', "")?.lowercase().orEmpty()
        return ext in setOf("zip", "7z", "rar", "gz", "zst", "png", "jpg", "jpeg", "webp", "gif", "heic", "mp4", "mov", "mkv", "mp3", "aac", "apk", "pdf")
    }
}

object RangeCodec {
    fun decode(raw: String?): Set<Int> {
        if (raw.isNullOrBlank()) return emptySet()
        val result = linkedSetOf<Int>()
        raw.split(',').map(String::trim).filter(String::isNotEmpty).forEach { part ->
            if ('-' in part) {
                val bounds = part.split('-', limit = 2)
                val a = bounds[0].toIntOrNull() ?: return@forEach
                val b = bounds[1].toIntOrNull() ?: return@forEach
                if (a in 0..b && b - a <= 1_000_000) for (i in a..b) result += i
            } else {
                part.toIntOrNull()?.takeIf { it >= 0 }?.let { result += it }
            }
        }
        return result
    }
}
