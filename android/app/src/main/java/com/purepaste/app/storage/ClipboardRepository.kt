package com.purepaste.app.storage

import androidx.room.RoomRawQuery
import com.purepaste.app.crypto.ProtocolTime
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.shareIn
import kotlinx.coroutines.launch
import java.io.File
import java.util.Locale

class ClipboardRepository(
    private val db: PurePasteDatabase,
    private val filesRoot: File? = null,
    private val thumbnailRoot: File? = null,
    private val onlinePeerIds: StateFlow<Set<String>> = MutableStateFlow(emptySet()),
    private val scope: CoroutineScope? = null,
) {
    private val dao = db.clipboardDao()
    private val syncDao = db.syncDao()

    // 与具体筛选条件无关的全局同步流：在进程级共享最新快照，避免切页/搜索时重复冷扫全表
    private val sharedPeerTargets: Flow<List<SyncItemTargetEntity>> = scope?.let {
        syncDao.observePeerTargets().shareIn(it, SharingStarted.WhileSubscribed(5_000), replay = 1)
    } ?: syncDao.observePeerTargets()

    val activePeersFlow: Flow<List<SyncPeerEntity>> = scope?.let {
        syncDao.observeActivePeers().shareIn(it, SharingStarted.WhileSubscribed(5_000), replay = 1)
    } ?: syncDao.observeActivePeers()

    private val prewarmLock = Any()
    private var prewarmJob: Job? = null
    @Volatile private var prewarmedEntry: Pair<ClipboardQuery, MutableStateFlow<List<ClipboardListItem>?>>? = null

    /** 在冷启动早期预热默认列表快照，主页首帧与悬浮窗可直接同步读取，消除首帧空白与重复查询。 */
    fun prewarm(query: ClipboardQuery): StateFlow<List<ClipboardListItem>?> {
        val targetScope = scope ?: return MutableStateFlow(null)
        synchronized(prewarmLock) {
            prewarmedEntry?.takeIf { it.first == query }?.let { return it.second }
            prewarmJob?.cancel()
            val state = MutableStateFlow<List<ClipboardListItem>?>(null)
            prewarmedEntry = query to state
            prewarmJob = targetScope.launch {
                observeUncached(query).collect { state.value = it }
            }
            return state
        }
    }

    fun cachedSnapshot(query: ClipboardQuery): List<ClipboardListItem>? =
        prewarmedEntry?.takeIf { it.first == query }?.second?.value

    /** 列表查询与 LAN 在线对端目标批量投影（O(N) 一次聚合，仅计入当前在线且未撤销的对端）。 */
    fun observe(query: ClipboardQuery): Flow<List<ClipboardListItem>> {
        prewarmedEntry?.takeIf { it.first == query }?.let { return it.second.filterNotNull() }
        return observeUncached(query)
    }

    private fun observeUncached(query: ClipboardQuery): Flow<List<ClipboardListItem>> {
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
        return combine(baseFlow, sharedPeerTargets, activePeersFlow, onlinePeerIds) { rows, peerTargets, activePeers, onlineIds ->
            if (rows.isEmpty() || activePeers.isEmpty()) return@combine rows
            val activeTargetIds = activePeers.mapTo(HashSet(activePeers.size)) { "peer:${it.deviceId.lowercase(Locale.ROOT)}" }
            val onlineActiveTargetIds = onlineIds.mapNotNullTo(HashSet(onlineIds.size)) { id ->
                "peer:${id.lowercase(Locale.ROOT)}".takeIf { it in activeTargetIds }
            }
            val bySyncKey = HashMap<String, MutableList<SyncItemTargetEntity>>(rows.size)
            for (t in peerTargets) {
                if (t.targetId in activeTargetIds) {
                    bySyncKey.getOrPut(t.syncKey) { ArrayList(2) }.add(t)
                }
            }
            if (bySyncKey.isEmpty()) return@combine rows
            rows.map { row ->
                val list = bySyncKey[row.syncKey] ?: return@map row
                val localReady = row.blobLocalAvailable || row.localState == "external"
                // 远端未下载大文件仅检查当前在线对端持源情况，确保可下载蓝态真实有效
                if (row.syncOrigin == "remote" && row.hasRequiredBlob && !localReady) {
                    var best = "none"
                    var lastErr: String? = null
                    for (t in list) {
                        if (t.targetId !in onlineActiveTargetIds) continue
                        if (rankConfirmed(t.confirmedContent) > rankConfirmed(best)) best = t.confirmedContent
                        if (lastErr == null && !t.lastError.isNullOrBlank()) lastErr = t.lastError
                    }
                    return@map row.copy(
                        lanConfirmedContent = best,
                        lanPushedUpToDate = false,
                        lanLastError = lastErr,
                    )
                }
                // 单条事实 ANY 聚合：任一未撤销对端已确认 complete 且追平 localSeq 即常绿
                if (list.any { it.confirmedContent == "complete" && it.pushedLocalSeq >= row.syncLocalSeq }) {
                    return@map row.copy(
                        lanConfirmedContent = "complete",
                        lanPushedUpToDate = true,
                        lanLastError = null,
                    )
                }
                var best = "none"
                var anyPushed = false
                var lastErr: String? = null
                for (t in list) {
                    if (rankConfirmed(t.confirmedContent) > rankConfirmed(best)) best = t.confirmedContent
                    if (t.pushedLocalSeq >= row.syncLocalSeq) anyPushed = true
                    if (t.targetId in onlineActiveTargetIds && lastErr == null && !t.lastError.isNullOrBlank()) {
                        lastErr = t.lastError
                    }
                }
                row.copy(
                    lanConfirmedContent = best,
                    lanPushedUpToDate = anyPushed,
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
    suspend fun activeCount(): Int = dao.activeCount()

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
            val blobInfos = candidates.associateWith { item -> syncDao.blobsForItem(item.syncKey) }
            if (candidates.isNotEmpty()) {
                dao.deleteByIds(candidates.map { it.id })
                // 本地保留期/配额淘汰直接物理移除 sync_items（不写墓碑、不发远端删除），并级联清理孤立 sync_blobs
                candidates.forEach { item -> syncDao.deleteSyncItem(item.syncKey) }
                syncDao.pruneUnreferencedBlobs()
            }
            blobInfos
        }
        victims.forEach { (item, blobs) ->
            val extraImage = if (item.kind == "image" && filesRoot != null) File(filesRoot, item.content).absolutePath else null
            StorageFiles.cleanupItemFiles(
                filesRoot = filesRoot,
                clipboardDao = dao,
                syncKey = item.syncKey,
                blobs = blobs,
                extraImagePath = extraImage,
                thumbnailFile = item.thumbnailFile,
                thumbnailRoot = thumbnailRoot,
            )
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
) {
    fun canDelete(item: ClipboardListItem, isFavoriteGroup: Boolean): Boolean {
        if (item.isPinned && !allowPinned) return false
        if (item.isFavorite && (!allowFavorite || (deleteFavoriteItemsOnlyInFavoriteGroup && !isFavoriteGroup))) return false
        return true
    }
}
