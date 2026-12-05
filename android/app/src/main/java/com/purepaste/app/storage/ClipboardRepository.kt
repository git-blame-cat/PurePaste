package com.purepaste.app.storage

import androidx.room.withTransaction
import androidx.room.RoomRawQuery
import com.purepaste.app.crypto.ProtocolTime
import kotlinx.coroutines.flow.Flow
import java.io.File
import java.util.Locale

class ClipboardRepository(
    private val db: PurePasteDatabase,
    private val filesRoot: File? = null,
    private val thumbnailRoot: File? = null,
) {
    private val dao = db.clipboardDao()

    fun observe(query: String): Flow<List<ClipboardListItem>> {
        val tokens = tokenize(query)
        if (tokens.isEmpty()) return dao.observeAll()
        return if (tokens.any { it.codePointCount(0, it.length) < 3 }) {
            val pattern = "%${escapeLike(tokens.joinToString(" "))}%"
            dao.observeSearch(RoomRawQuery(
                "SELECT $LIST_COLUMNS FROM clipboard_items i LEFT JOIN clipboard_apps a ON a.id=i.source_app_id WHERE i.deleted_at IS NULL AND (COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\') ORDER BY i.is_pinned DESC,i.updated_at DESC,i.id DESC LIMIT 100"
            ) { statement -> statement.bindText(1, pattern); statement.bindText(2, pattern) })
        } else {
            val match = tokens.joinToString(" AND ") { "\"${it.replace("\"", "\"\"")}\"" }
            dao.observeSearch(RoomRawQuery(
                "SELECT $LIST_COLUMNS FROM clipboard_items i LEFT JOIN clipboard_apps a ON a.id=i.source_app_id WHERE i.deleted_at IS NULL AND i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?) ORDER BY i.is_pinned DESC,i.updated_at DESC,i.id DESC LIMIT 100"
            ) { statement -> statement.bindText(1, match) })
        }
    }

    suspend fun item(id: String): ClipboardItemEntity? = dao.get(id)
    suspend fun resource(syncKey: String, sourceRevision: String): AndroidContentResourceEntity? = db.syncDao().contentResource(syncKey, sourceRevision)
    suspend fun evictExpired(maxItems: Int): Int {
        val victims = db.withTransaction {
            val cutoff = ProtocolTime.hoursAgo(24)
            val candidates = dao.evictionCandidates(cutoff, maxItems)
            val resources = candidates.associateWith { db.syncDao().contentResources(it.syncKey) }
            candidates.forEach {
                db.syncDao().deleteCompletedTransfers(it.syncKey)
                db.syncDao().deleteContentResources(it.syncKey)
            }
            if (candidates.isNotEmpty()) dao.deleteByIds(candidates.map { it.id })
            resources
        }
        victims.forEach { (item, resources) ->
            resources.forEach { value -> filesRoot?.let { root ->
                val target = File(value.snapshotFile).canonicalFile
                if (target.path.startsWith(root.canonicalPath + File.separator)) {
                    if (target.isDirectory) target.deleteRecursively() else target.delete()
                }
            } }
            if (resources.isEmpty()) filesRoot?.takeIf { item.kind == "image" }?.let { root ->
                val target = File(root, item.content).canonicalFile
                if (target.path.startsWith(root.canonicalPath + File.separator)) target.delete()
            }
            item.thumbnailFile?.let { thumbnailRoot?.resolve(it)?.delete() }
        }
        return victims.size
    }

    private fun tokenize(query: String): List<String> = query
        .trim()
        .split(Regex("\\s+"))
        .map { it.trim().lowercase(Locale.ROOT) }
        .filter { it.isNotEmpty() }

    private fun escapeLike(value: String): String = value
        .replace("\\", "\\\\")
        .replace("%", "\\%")
        .replace("_", "\\_")
}

data class DeletePolicy(
    val allowFavorite: Boolean = false,
    val allowPinned: Boolean = false,
    val deleteFavoriteItemsOnlyInFavoriteGroup: Boolean = true,
)
