package com.purepaste.app.storage

import androidx.room.RoomRawQuery
import com.purepaste.app.crypto.ProtocolTime
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import java.io.File
import java.util.Locale

class ClipboardRepository(
    private val db: PurePasteDatabase,
    private val filesRoot: File? = null,
    private val thumbnailRoot: File? = null,
    private val onlinePeerIds: StateFlow<Set<String>> = MutableStateFlow(emptySet()),
) {
    private val dao = db.clipboardDao()
    private val syncDao = db.syncDao()

    fun observe(query: String): Flow<List<ClipboardListItem>> = observe(ClipboardQuery(keyword = query))

    /** 列表查询与 LAN 在线对端目标批量投影（O(N) 一次聚合，仅计入当前在线且未撤销的对端）。 */
    fun observe(query: ClipboardQuery): Flow<List<ClipboardListItem>> {
        val tokens = tokenize(query.keyword)
        val where = mutableListOf("1=1")
        val args = mutableListOf<String>()
        when (query.category) {
            "text", "image", "files" -> { where += "i.kind = ?"; args += query.category }
            "favorite" -> where += "i.is_favorite = 1"
        }
        query.groupId?.let { where += "i.group_id = ?"; args += it }
        query.sourceAppId?.let { where += "i.source_app_id = ?"; args += it }
        if (tokens.isNotEmpty()) {
            if (tokens.any { it.codePointCount(0, it.length) < 3 }) {
                tokens.forEach { token ->
                    val pattern = "%${escapeLike(token)}%"
                    where += "(COALESCE(i.search_text,'') LIKE ? ESCAPE '\\' OR COALESCE(i.note,'') LIKE ? ESCAPE '\\' OR COALESCE(i.summary,'') LIKE ? ESCAPE '\\')"
                    repeat(3) { args += pattern }
                }
            } else {
                where += "i.sync_key IN (SELECT sync_key FROM clipboard_items_fts WHERE clipboard_items_fts MATCH ?)"
                args += tokens.joinToString(" AND ") { "\"${it.replace("\"", "\"\"")}\"" }
            }
        }
        val order = when (query.sort) {
            "created" -> "i.is_pinned DESC, i.created_at DESC, i.id DESC"
            "frequent" -> "i.is_pinned DESC, i.use_count DESC, i.updated_at DESC, i.id DESC"
            else -> "i.is_pinned DESC, i.updated_at DESC, i.id DESC"
        }
        val baseFlow = dao.observeSearch(
            RoomRawQuery(
                "SELECT $LIST_COLUMNS FROM clipboard_items i " +
                    "LEFT JOIN clipboard_apps a ON a.id = i.source_app_id " +
                    "LEFT JOIN sync_items si ON si.sync_key = i.sync_key " +
                    "LEFT JOIN sync_item_targets th ON th.sync_key = i.sync_key AND th.target_id = 'hub' " +
                    "WHERE ${where.joinToString(" AND ")} ORDER BY $order LIMIT 200",
            ) { statement -> args.forEachIndexed { index, value -> statement.bindText(index + 1, value) } },
        )
        return combine(baseFlow, syncDao.observePeerTargets(), syncDao.observeActivePeers(), onlinePeerIds) { rows, peerTargets, activePeers, onlineIds ->
            if (rows.isEmpty()) return@combine rows
            val activeTargetIds = activePeers.mapTo(HashSet(activePeers.size)) { "peer:${it.deviceId.lowercase(Locale.ROOT)}" }
            if (onlineIds.isEmpty()) {
                // 所有 LAN 对端当前离线时，聚合非撤销对端的历史已确认事实，避免已同步卡片退化为灰色未同步
                if (activeTargetIds.isEmpty()) return@combine rows
                val bySyncKey = HashMap<String, MutableList<SyncItemTargetEntity>>(rows.size)
                for (t in peerTargets) {
                    if (t.targetId in activeTargetIds) {
                        bySyncKey.getOrPut(t.syncKey) { ArrayList(2) }.add(t)
                    }
                }
                if (bySyncKey.isEmpty()) return@combine rows
                return@combine rows.map { row ->
                    val list = bySyncKey[row.syncKey] ?: return@map row
                    var best = "none"
                    var pushedUpToDate = false
                    for (t in list) {
                        if (rankConfirmed(t.confirmedContent) > rankConfirmed(best)) {
                            best = t.confirmedContent
                        }
                        if (t.confirmedContent == "complete" && t.pushedLocalSeq >= row.syncLocalSeq) {
                            pushedUpToDate = true
                        }
                    }
                    row.copy(
                        lanConfirmedContent = best,
                        lanPushedUpToDate = pushedUpToDate,
                        lanAllComplete = false,
                        lanLastError = null,
                    )
                }
            }
            val onlineTargetIds = onlineIds.mapTo(HashSet(onlineIds.size)) { "peer:${it.lowercase(Locale.ROOT)}" }
            val bySyncKey = HashMap<String, MutableList<SyncItemTargetEntity>>(rows.size)
            for (t in peerTargets) {
                if (t.targetId in onlineTargetIds && t.targetId in activeTargetIds) {
                    bySyncKey.getOrPut(t.syncKey) { ArrayList(2) }.add(t)
                }
            }
            if (bySyncKey.isEmpty()) return@combine rows
            val totalOnline = onlineTargetIds.count { it in activeTargetIds }.coerceAtLeast(1)
            rows.map { row ->
                val list = bySyncKey[row.syncKey] ?: return@map row
                var best = "none"
                var pushedCount = 0
                var completeCount = 0
                var lastErr: String? = null
                for (t in list) {
                    if (rankConfirmed(t.confirmedContent) > rankConfirmed(best)) {
                        best = t.confirmedContent
                    }
                    if (t.pushedLocalSeq >= row.syncLocalSeq) pushedCount += 1
                    if (t.confirmedContent == "complete") completeCount += 1
                    if (lastErr == null && !t.lastError.isNullOrBlank()) lastErr = t.lastError
                }
                row.copy(
                    lanConfirmedContent = best,
                    lanPushedUpToDate = pushedCount >= totalOnline,
                    lanAllComplete = completeCount >= totalOnline,
                    lanLastError = lastErr,
                )
            }
        }
    }

    private fun rankConfirmed(value: String): Int = when (value) {
        "complete" -> 2
        "metadata" -> 1
        else -> 0
    }

    fun observeGroups(): Flow<List<ClipboardGroupEntity>> = dao.observeGroups()
    fun observeApps(): Flow<List<ClipboardAppEntity>> = dao.observeApps()

    suspend fun item(id: String): ClipboardItemEntity? = dao.get(id)
    suspend fun itemBySyncKey(syncKey: String): ClipboardItemEntity? = dao.getBySyncKey(syncKey)
    suspend fun activeCount(): Int = dao.activeCount()
    suspend fun activeSizeBytes(): Long = dao.activeSizeBytes()

    suspend fun localBlobPath(syncKey: String): String? =
        syncDao.blobsForItem(syncKey).firstOrNull { !it.optional && it.localAvailable }?.localPath

    suspend fun evictExpired(maxItems: Int, retentionHours: Long = 24): Int {
        val cutoff = ProtocolTime.hoursAgo(retentionHours.coerceAtLeast(1))
        val graceCutoff = ProtocolTime.hoursAgo(24)
        return evictCandidates { dao.evictionCandidates(cutoff, graceCutoff, maxItems) }
    }

    suspend fun evictForQuota(maxItems: Int, graceHours: Long = 24): Int {
        val graceCutoff = ProtocolTime.hoursAgo(graceHours.coerceAtLeast(1))
        return evictCandidates { dao.quotaEvictionCandidates(graceCutoff, maxItems) }
    }

    private suspend fun evictCandidates(selector: suspend () -> List<ClipboardItemEntity>): Int {
        val victims = db.inImmediateTransaction {
            val candidates = selector()
            val blobInfos = candidates.associateWith { item ->
                syncDao.blobsForItem(item.syncKey)
            }
            if (candidates.isNotEmpty()) {
                dao.deleteByIds(candidates.map { it.id })
                // 本地保留期/配额淘汰直接物理移除 sync_items（不写墓碑、不发远端删除），并级联清理孤立 sync_blobs
                candidates.forEach { item ->
                    syncDao.deleteSyncItem(item.syncKey)
                }
                syncDao.pruneUnreferencedBlobs()
            }
            blobInfos
        }
        victims.forEach { (item, blobs) ->
            for (b in blobs) {
                if (b.role == "source_icon") {
                    // 共享来源应用图标若仍被 clipboard_apps 引用则绝不删除
                    if (dao.countAppsUsingIcon(b.plaintextSha256) > 0) continue
                }
                b.localPath?.let { path -> cleanupManagedFile(path) }
            }
            // 同步清理 received/<syncKey> 整目录（覆盖 archive.zip + extracted/ 展开视图）
            filesRoot?.let { root ->
                val receivedDir = File(root, "clipboard-content/received/${item.syncKey}")
                if (receivedDir.exists()) runCatching { receivedDir.deleteRecursively() }
            }
            if (item.kind == "image") {
                filesRoot?.let { root ->
                    val target = File(root, item.content).canonicalFile
                    if (target.path.startsWith(root.canonicalPath + File.separator)) target.delete()
                }
            }
            item.thumbnailFile?.let { thumbnailRoot?.resolve(it)?.delete() }
        }
        return victims.size
    }

    private fun cleanupManagedFile(path: String) {
        val root = filesRoot ?: return
        runCatching {
            val target = File(path).canonicalFile
            val rootPrefix = root.canonicalPath + File.separator
            if (!target.path.startsWith(rootPrefix)) return
            val receivedRoot = File(root, "clipboard-content/received").canonicalPath + File.separator
            if (target.path.startsWith(receivedRoot)) {
                val rel = target.path.removePrefix(receivedRoot)
                val syncKeyDir = rel.substringBefore(File.separator)
                if (syncKeyDir.isNotBlank()) {
                    File(root, "clipboard-content/received/$syncKeyDir").deleteRecursively()
                    return
                }
            }
            if (target.isDirectory) target.deleteRecursively() else target.delete()
        }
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
) {
    fun canDelete(item: ClipboardListItem, isFavoriteGroup: Boolean): Boolean {
        if (item.isPinned && !allowPinned) return false
        if (item.isFavorite && (!allowFavorite || (deleteFavoriteItemsOnlyInFavoriteGroup && !isFavoriteGroup))) return false
        return true
    }
}
