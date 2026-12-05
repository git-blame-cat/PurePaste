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
    private val ciphertextCleanup: (String) -> Unit = {},
) {
    private val dao = db.clipboardDao()

    fun observe(query: String): Flow<List<ClipboardListItem>> = observe(ClipboardQuery(keyword = query))

    fun observe(query: ClipboardQuery): Flow<List<ClipboardListItem>> {
        val tokens = tokenize(query.keyword)
        val where = mutableListOf("i.deleted_at IS NULL")
        val args = mutableListOf<String>()
        when (query.category) {
            "text", "image", "files" -> { where += "i.kind=?"; args += query.category }
            "favorite" -> where += "i.is_favorite=1"
        }
        query.groupId?.let { where += "i.group_id=?"; args += it }
        query.sourceAppId?.let { where += "i.source_app_id=?"; args += it }
        if (tokens.isNotEmpty()) {
            if (tokens.any { it.codePointCount(0, it.length) < 3 }) {
                val pattern = "%${escapeLike(tokens.joinToString(" "))}%"
                where += "(COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\' OR COALESCE(i.summary,'') LIKE ? ESCAPE '\\')"
                repeat(3) { args += pattern }
            } else {
                where += "i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)"
                args += tokens.joinToString(" AND ") { "\"${it.replace("\"", "\"\"")}\"" }
            }
        }
        val order = when (query.sort) {
            "created" -> "i.is_pinned DESC,i.created_at DESC,i.id DESC"
            "frequent" -> "i.is_pinned DESC,i.use_count DESC,i.updated_at DESC,i.id DESC"
            else -> "i.is_pinned DESC,i.updated_at DESC,i.id DESC"
        }
        return dao.observeSearch(RoomRawQuery(
            "SELECT $LIST_COLUMNS FROM clipboard_items i LEFT JOIN clipboard_apps a ON a.id=i.source_app_id WHERE ${where.joinToString(" AND ")} ORDER BY $order LIMIT 200"
        ) { statement -> args.forEachIndexed { index, value -> statement.bindText(index + 1, value) } })
    }

    fun observeGroups(): Flow<List<ClipboardGroupEntity>> = dao.observeGroups()
    fun observeApps(): Flow<List<ClipboardAppEntity>> = dao.observeApps()

    suspend fun item(id: String): ClipboardItemEntity? = dao.get(id)
    suspend fun activeCount(): Int = dao.activeCount()
    suspend fun activeSizeBytes(): Long = dao.activeSizeBytes()
    suspend fun resource(syncKey: String, sourceRevision: String): AndroidContentResourceEntity? = db.syncDao().contentResource(syncKey, sourceRevision)
    suspend fun evictExpired(maxItems: Int, retentionHours: Long = 24): Int {
        val victims = db.withTransaction {
            val cutoff = ProtocolTime.hoursAgo(retentionHours.coerceAtLeast(1))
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
            item.blobId?.let(ciphertextCleanup)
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

data class ClipboardQuery(
    val keyword: String = "",
    val category: String = "all",
    val groupId: String? = null,
    val sourceAppId: String? = null,
    val sort: String = "recent",
)

data class DeletePolicy(
    val allowFavorite: Boolean = false,
    val allowPinned: Boolean = false,
    val deleteFavoriteItemsOnlyInFavoriteGroup: Boolean = true,
)
