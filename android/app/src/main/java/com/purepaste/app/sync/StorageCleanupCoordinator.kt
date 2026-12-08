package com.purepaste.app.sync

import android.content.Context
import android.content.SharedPreferences
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.storage.ClipboardRepository
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File

/** 本地磁盘用量统计、3 秒防抖清理与定时过期淘汰协调器（从 PurePasteRuntime 拆出）。 */
internal class StorageCleanupCoordinator(
    private val context: Context,
    private val scope: CoroutineScope,
    private val uiPreferences: SharedPreferences,
    private val clipboardRepository: ClipboardRepository,
    private val cloudPreviewCacheDir: File,
    private val onRelayCleanup: suspend () -> Int = { 0 },
) {
    private val cleanupMutex = Mutex()
    private val scheduleLock = Any()
    private var cleanupJob: Job? = null
    private var cleanupDebounceJob: Job? = null
    private var cachedStorageBytes: Long? = null
    private var pendingAddedBytes: Long = 0L
    private var pendingForceMeasure: Boolean = false

    fun stop() {
        cleanupJob?.cancel()
        cleanupJob = null
        synchronized(scheduleLock) {
            cleanupDebounceJob?.cancel()
            cleanupDebounceJob = null
        }
    }

    /** 统计应用本地物理占用明细（与设置页和配额淘汰使用同一口径），并顺手刷新内存容量缓存。 */
    fun measureLocalStorageBreakdown(): Map<String, Long> {
        fun fileSize(file: File): Long = if (file.isFile) file.length() else 0L
        fun dirSize(dir: File): Long = if (!dir.exists()) 0L else dir.walkTopDown().filter(File::isFile).sumOf(File::length)
        val dbFile = context.getDatabasePath("purepaste.db")
        val dbBytes = fileSize(dbFile) + fileSize(File("${dbFile.path}-wal")) + fileSize(File("${dbFile.path}-shm"))
        val map = linkedMapOf(
            "数据库" to dbBytes,
            "图片与文件" to dirSize(File(context.filesDir, "clipboard-content")),
            "缩略图" to dirSize(File(context.cacheDir, "thumbnails")),
            "应用图标" to dirSize(File(context.filesDir, "app-icons")),
            "云端预览缓存" to dirSize(cloudPreviewCacheDir),
        )
        synchronized(scheduleLock) {
            cachedStorageBytes = map.values.sum()
            pendingAddedBytes = 0L
        }
        return map
    }

    /** 3 秒合并防抖：本地复制、远端同步落盘或修改配额时合并为一次后台检查。 */
    fun scheduleCleanup(addedBytes: Long = 0L, forceMeasure: Boolean = false) {
        synchronized(scheduleLock) {
            pendingAddedBytes += addedBytes.coerceAtLeast(0L)
            pendingForceMeasure = pendingForceMeasure || forceMeasure
            cleanupDebounceJob?.cancel()
            cleanupDebounceJob = scope.launch(Dispatchers.IO) {
                delay(3_000L)
                val shouldForce = synchronized(scheduleLock) {
                    val f = pendingForceMeasure
                    pendingForceMeasure = false
                    f
                }
                runCatching { cleanupAccordingToPreferences(100, forceMeasure = shouldForce) }
            }
        }
    }

    /** 存储策略变更后同步启停内置过期巡检，并触发一次带校准的防抖清理。 */
    fun onStoragePolicyChanged() {
        configureRetentionSweep()
        scheduleCleanup(forceMeasure = true)
    }

    fun configureRetentionSweep() {
        cleanupJob?.cancel()
        cleanupJob = null
        // 仅在设置了非永久保留时长时启动 1 小时低频纯 SQL 过期检查；永久模式零空转
        if (uiPreferences.getString("retention_unit", "forever") == "forever") return
        cleanupJob = scope.launch(Dispatchers.IO) {
            while (isActive) {
                delay(60L * 60L * 1000L)
                runCatching { cleanupAccordingToPreferences(100, forceMeasure = false) }
            }
        }
    }

    suspend fun cleanupAccordingToPreferences(limit: Int = 100, forceMeasure: Boolean = true): Int = cleanupMutex.withLock {
        runCatching { onRelayCleanup() }
        val unit = uiPreferences.getString("retention_unit", "forever")
        var removed = 0
        if (unit != "forever") {
            val value = uiPreferences.getInt("retention_value", 30).coerceAtLeast(1).toLong()
            val hours = when (unit) { "hour" -> value; "week" -> value * 24 * 7; "month" -> value * 24 * 30; else -> value * 24 }
            removed += clipboardRepository.evictExpired(limit, hours)
        }
        val remaining = (limit - removed).coerceAtLeast(0)
        val maxCount = uiPreferences.getInt("max_count", 0)
        if (remaining > 0 && maxCount > 0) {
            val excess = (clipboardRepository.activeCount() - maxCount).coerceAtLeast(0)
            if (excess > 0) removed += clipboardRepository.evictForQuota(minOf(remaining, excess), 24)
        }
        var measuredStorage = false
        val storageLimit = uiPreferences.getInt("max_storage_mb", 1000).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        if (storageLimit != null) {
            val triggerPct = uiPreferences.getInt(PurePastePreferences.STORAGE_TRIGGER_PERCENT, 90).coerceIn(50, 100)
            val targetPct = uiPreferences.getInt(PurePastePreferences.STORAGE_TARGET_PERCENT, 70).coerceIn(30, triggerPct)
            val triggerBytes = storageLimit * triggerPct / 100
            val targetBytes = storageLimit * targetPct / 100
            val shouldMeasure = synchronized(scheduleLock) {
                forceMeasure || cachedStorageBytes == null || (cachedStorageBytes!! + pendingAddedBytes) >= (triggerBytes * 85L / 100L)
            }
            if (shouldMeasure) {
                measuredStorage = true
                var currentBytes = measureLocalStorageBreakdown().values.sum()
                var budget = (limit - removed).coerceAtLeast(0)
                if (budget > 0 && currentBytes > triggerBytes) {
                    while (budget > 0 && currentBytes > targetBytes) {
                        val batch = clipboardRepository.evictForQuota(minOf(25, budget), 24)
                        if (batch == 0) break
                        removed += batch
                        budget -= batch
                        currentBytes = measureLocalStorageBreakdown().values.sum()
                    }
                }
            }
        }
        if (removed > 0 && !measuredStorage) {
            synchronized(scheduleLock) { cachedStorageBytes = null }
        }
        removed
    }

    suspend fun clearRegenerableCaches(): Int = withContext(Dispatchers.IO) {
        var deleted = 0
        listOf(File(context.cacheDir, "thumbnails"), cloudPreviewCacheDir).forEach { dir ->
            dir.listFiles()?.forEach { file -> if (file.deleteRecursively()) deleted++ }
        }
        deleted
    }
}
