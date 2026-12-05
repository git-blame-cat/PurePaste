package com.purepaste.app.clipboard

import android.content.Context
import android.util.AtomicFile
import org.json.JSONObject
import java.io.File

/** 分享冷启动期间先持久预留、再写每一批字节；DB 建立资源引用后才释放临时租约。 */
class ContentQuotaLeaseStore(context: Context, private val contentRoot: File, private val maxBytes: () -> Long = { 20L * 1024 * 1024 * 1024 }) {
    private val directory = File(context.noBackupFilesDir, "content-quota-leases").apply { mkdirs() }

    @Synchronized fun begin(leaseId: String) = write(leaseId, JSONObject().put("lease_id", leaseId).put("reserved_bytes", 0L).put("state", "creating"))

    @Synchronized fun reserve(leaseId: String, bytes: Long) {
        require(bytes >= 0)
        val current = read(leaseId) ?: throw IllegalStateException("quota_lease_missing")
        val other = directory.listFiles().orEmpty().filter { it.name != "$leaseId.json" }.sumOf { file ->
            runCatching { JSONObject(AtomicFile(file).readFully().decodeToString()).getLong("reserved_bytes") }.getOrDefault(0L)
        }
        val used = contentRoot.walkTopDown().filter(File::isFile).sumOf(File::length)
        require(Math.addExact(Math.addExact(used, other), bytes) <= maxBytes()) { "share_quota_exceeded" }
        write(leaseId, current.put("reserved_bytes", bytes))
    }

    @Synchronized fun commit(leaseId: String, snapshot: File, isZip: Boolean) {
        val current = read(leaseId) ?: throw IllegalStateException("quota_lease_missing")
        require(snapshot.exists() && snapshot.canonicalPath.startsWith(contentRoot.canonicalPath + File.separator))
        write(leaseId, current.put("snapshot_file", snapshot.absolutePath).put("is_zip", isZip).put("state", "committed"))
    }

    @Synchronized fun release(leaseId: String) { file(leaseId).delete() }
    private fun file(id: String) = File(directory, "$id.json")
    private fun read(id: String): JSONObject? = file(id).takeIf(File::isFile)?.let { JSONObject(AtomicFile(it).readFully().decodeToString()) }
    private fun write(id: String, value: JSONObject) {
        val atomic = AtomicFile(file(id)); val output = atomic.startWrite()
        try { output.write(value.toString().toByteArray()); output.fd.sync(); atomic.finishWrite(output) }
        catch (error: Throwable) { atomic.failWrite(output); throw error }
    }
}
