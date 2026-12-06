package com.purepaste.app.clipboard

import android.content.Context
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File

/** 内存缓存容量账本 + 按 4 MiB 步长落盘租约，避免每 128 KiB 遍历全目录与 fsync。 */
class ContentQuotaLeaseStore(
    context: Context,
    private val contentRoot: File,
    private val maxBytes: () -> Long = { 20L * 1024 * 1024 * 1024 },
) {
    private val directory = File(context.noBackupFilesDir, "content-quota-leases").apply { mkdirs() }
    private val activeLeases = mutableMapOf<String, Long>()
    private val lastFlushed = mutableMapOf<String, Long>()
    private var cachedUsedBytes: Long = -1L

    @Synchronized fun begin(leaseId: String) {
        activeLeases[leaseId] = 0L
        lastFlushed[leaseId] = 0L
        write(leaseId, JSONObject().put("lease_id", leaseId).put("reserved_bytes", 0L).put("state", "creating"))
    }

    @Synchronized fun reserve(leaseId: String, bytes: Long) {
        require(bytes >= 0)
        if (leaseId !in activeLeases) throw IllegalStateException("quota_lease_missing")
        val used = ensureUsedBytes()
        val other = activeLeases.entries.filter { it.key != leaseId }.sumOf { it.value }
        require(Math.addExact(Math.addExact(used, other), bytes) <= maxBytes()) { "share_quota_exceeded" }
        activeLeases[leaseId] = bytes
        val prev = lastFlushed[leaseId] ?: 0L
        if (bytes - prev >= 4L * 1024 * 1024 || bytes == 0L) {
            lastFlushed[leaseId] = bytes
            val current = read(leaseId) ?: JSONObject().put("lease_id", leaseId).put("state", "creating")
            write(leaseId, current.put("reserved_bytes", bytes))
        }
    }

    @Synchronized fun preparePublish(leaseId: String, snapshot: File, isZip: Boolean) {
        val current = read(leaseId) ?: throw IllegalStateException("quota_lease_missing")
        require(snapshot.canonicalPath.startsWith(contentRoot.canonicalPath + File.separator))
        val reserved = activeLeases[leaseId] ?: 0L
        write(leaseId, current.put("reserved_bytes", reserved).put("snapshot_file", snapshot.absolutePath).put("is_zip", isZip).put("state", "publishing"))
    }

    @Synchronized fun commit(leaseId: String, snapshot: File, isZip: Boolean) {
        val current = read(leaseId) ?: throw IllegalStateException("quota_lease_missing")
        require(snapshot.exists() && snapshot.canonicalPath.startsWith(contentRoot.canonicalPath + File.separator))
        cachedUsedBytes = -1L
        write(leaseId, current.put("snapshot_file", snapshot.absolutePath).put("is_zip", isZip).put("state", "committed"))
    }

    @Synchronized fun release(leaseId: String) {
        activeLeases.remove(leaseId)
        lastFlushed.remove(leaseId)
        file(leaseId).delete()
        cachedUsedBytes = -1L
    }

    @Synchronized fun reconcile(activeLeaseIds: Set<String>, temporaryRoots: List<File>) {
        cachedUsedBytes = -1L
        activeLeases.clear()
        lastFlushed.clear()
        directory.listFiles().orEmpty().filter { it.extension == "json" }.forEach { lease ->
            val id = lease.nameWithoutExtension
            val value = runCatching { JSONObject(AtomicFile(lease).readFully().decodeToString()) }.getOrNull()
            if (id in activeLeaseIds) {
                if (value?.optString("state") == "committed") lease.delete()
                else activeLeases[id] = value?.optLong("reserved_bytes", 0L) ?: 0L
                return@forEach
            }
            value?.optString("snapshot_file")?.takeIf(String::isNotBlank)?.let(::File)?.let { snapshot ->
                runCatching {
                    if (snapshot.canonicalFile.toPath().startsWith(contentRoot.canonicalFile.toPath())) {
                        if (snapshot.isDirectory) snapshot.deleteRecursively() else snapshot.delete()
                    }
                }
            }
            lease.delete()
        }
        temporaryRoots.forEach { root -> root.listFiles().orEmpty().forEach { if (it.isDirectory) it.deleteRecursively() else it.delete() } }
    }

    private fun ensureUsedBytes(): Long {
        if (cachedUsedBytes < 0L) {
            cachedUsedBytes = contentRoot.walkTopDown().filter(File::isFile).sumOf(File::length)
        }
        return cachedUsedBytes
    }

    private fun file(id: String) = File(directory, "$id.json")
    private fun read(id: String): JSONObject? = file(id).takeIf(File::isFile)?.let { JSONObject(AtomicFile(it).readFully().decodeToString()) }
    private fun write(id: String, value: JSONObject) {
        val atomic = AtomicFile(file(id))
        val output = atomic.startWrite()
        try {
            output.write(value.toString().toByteArray())
            atomic.finishWrite(output)
        } catch (error: Throwable) {
            atomic.failWrite(output)
            throw error
        }
    }
}
