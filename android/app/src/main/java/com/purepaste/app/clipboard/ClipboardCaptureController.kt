package com.purepaste.app.clipboard

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.net.Uri
import android.os.PersistableBundle
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.text.Html
import android.util.Log
import androidx.core.content.FileProvider
import com.purepaste.app.crypto.FilesTreeManifestEntry
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.AndroidRunMode
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.root.RootClipboardEvent
import com.purepaste.app.root.RootClipboardMonitor
import com.purepaste.app.storage.ClipboardAppEntity
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.StorageFiles
import com.purepaste.app.sync.SafeZip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.max

data class PreComputedFileHash(
    val plaintextSha256: String,
    val chunkHashesJson: String,
    val plaintextBytes: Long,
    val chunkCount: Int,
)

data class CapturedClipboardItem(
    val entity: ClipboardItemEntity,
    val contentFile: File? = null,
    val sourceUri: Uri? = null,
    val externalUri: Uri? = null,
    val liveFdPath: String? = null,
    val isZip: Boolean = false,
    val isRelayFile: Boolean = false,
    val preComputedHash: PreComputedFileHash? = null,
    val placeholderDraftId: String? = null,
    val sourceApp: ClipboardAppEntity? = null,
    val sourceIconFile: File? = null,
    val quotaLeaseId: String? = null,
)

/**
 * Android 双模式剪贴板采集控制器：
 * - 完整模式（Root）：通过 RootClipboardMonitorDaemon (system UID) 实现后台全系统事件驱动采集；
 * - 基础模式（免 Root）：通过标准 ClipboardManager 监听前台剪贴板变化 + 分享菜单导入。
 */
class ClipboardCaptureController(
    private val context: Context,
    private val scope: CoroutineScope,
    private val deviceId: String,
    private val deviceNameProvider: () -> String = { android.os.Build.MODEL.take(80) },
    private val policy: () -> ClipboardPolicy,
    private val loopGuard: ClipboardLoopGuard,
    private val quotaLeases: ContentQuotaLeaseStore,
    private val hasOnlineLanPeer: () -> Boolean = { false },
    private val onShareDraftStarted: suspend (ClipboardItemEntity, ClipboardAppEntity?) -> Unit = { _, _ -> },
    private val onShareDraftAborted: suspend (String) -> Unit = {},
    private val onCaptured: suspend (CapturedClipboardItem) -> Unit,
) : ClipboardManager.OnPrimaryClipChangedListener {
    companion object {
        private const val TAG = "PurePasteCapture"
        const val ORIGIN_EXTRA = "com.purepaste.origin"
        private const val RELAY_MIN_FREE_DISK_BYTES = 500L * 1024 * 1024
        private const val DISK_CHECK_STEP_BYTES = 4L * 1024 * 1024
        private const val RUNTIME_PREFS_NAME = "purepaste_runtime"
        private const val KEY_LAST_CONSUMED_CLIP_TS = "last_consumed_clip_ts"
    }

    private val appContext = context.applicationContext
    private val clipboard = appContext.getSystemService(ClipboardManager::class.java)
    private val prefs = PurePastePreferences.get(appContext)
    private val runtimePrefs = appContext.getSharedPreferences(RUNTIME_PREFS_NAME, Context.MODE_PRIVATE)
    private val contentRoot = File(appContext.filesDir, "clipboard-content").apply { mkdirs() }
    private val shareRelayRoot = File(appContext.filesDir, "share-relay").apply { mkdirs() }
    private val sourceAppCache = ConcurrentHashMap<String, Pair<ClipboardAppEntity, File>>()
    private val consumedClipLock = Any()

    @Volatile private var running = false
    @Volatile private var activeMode: AndroidRunMode = AndroidRunMode.BASIC
    @Volatile private var rootMonitor: RootClipboardMonitor? = null
    // 唯一权威已消费剪贴板代次（对齐 macOS changeCount / Windows SequenceNumber），持久化防冷启或回前台重采
    @Volatile private var lastConsumedClipTs: Long = runtimePrefs.getLong(KEY_LAST_CONSUMED_CLIP_TS, 0L)
    @Volatile private var lastConsumedFallbackSig: String? = null

    fun start() {
        if (running) return
        running = true
        applyMode(AndroidModeManager.currentMode(appContext))
    }

    fun stop() {
        running = false
        stopRootMonitor()
        runCatching { clipboard.removePrimaryClipChangedListener(this) }
        AndroidModeManager.updateRuntimeFlags(appContext, rootClipboard = false, foregroundCapture = false)
    }

    fun applyMode(mode: AndroidRunMode) {
        activeMode = mode
        if (!running) return
        if (mode == AndroidRunMode.FULL) {
            runCatching { clipboard.removePrimaryClipChangedListener(this) }
            AndroidModeManager.updateRuntimeFlags(appContext, foregroundCapture = false)
            startRootMonitor()
        } else {
            stopRootMonitor()
            runCatching { clipboard.removePrimaryClipChangedListener(this) }
            runCatching { clipboard.addPrimaryClipChangedListener(this) }
            AndroidModeManager.updateRuntimeFlags(appContext, rootClipboard = false, foregroundCapture = true)
            capture()
        }
    }

    fun requestSnapshotOnResume() {
        if (!running) return
        if (activeMode == AndroidRunMode.FULL && rootMonitor?.isReady() != true) {
            startRootMonitor()
        }
        // 受统一剪贴板代次守门：Full 模式就绪时仅补采图片/文件 URI，Basic 或降级时兜底全类型
        capture()
    }

    private fun startRootMonitor() {
        if (rootMonitor != null) return
        val monitor = RootClipboardMonitor(
            context = appContext,
            onReadyChanged = { ready ->
                AndroidModeManager.updateRuntimeFlags(appContext, rootClipboard = ready)
            },
            onClipboard = ::handleRootClipboardEvent,
        )
        rootMonitor = monitor
        monitor.start()
    }

    private fun stopRootMonitor() {
        rootMonitor?.stop()
        rootMonitor = null
        AndroidModeManager.updateRuntimeFlags(appContext, rootClipboard = false)
    }

    private fun isClipConsumed(timestamp: Long): Boolean =
        timestamp > 0L && lastConsumedClipTs == timestamp

    /** 原子声明消费当前系统剪贴板代次；精确匹配 timestamp，避免系统时钟回调导致卡死。 */
    private fun tryClaimClip(timestamp: Long, fallbackSig: String? = null): Boolean = synchronized(consumedClipLock) {
        if (timestamp > 0L) {
            if (lastConsumedClipTs == timestamp) return false
            lastConsumedClipTs = timestamp
            lastConsumedFallbackSig = null
            runtimePrefs.edit().putLong(KEY_LAST_CONSUMED_CLIP_TS, timestamp).apply()
            true
        } else {
            if (fallbackSig != null && lastConsumedFallbackSig == fallbackSig) return false
            lastConsumedFallbackSig = fallbackSig
            true
        }
    }

    private fun captureOrder(): List<String> {
        val orderNames = mapOf("文件" to "files", "图片" to "image", "纯文本" to "text")
        val parsed = prefs.string(PurePastePreferences.CAPTURE_ORDER, "files,image,html,rtf,text")
            .split(Regex("[,>\\s]+"))
            .mapNotNull { value ->
                (orderNames[value] ?: value.lowercase()).takeIf { it in setOf("files", "image", "html", "rtf", "text") }
            }
        return parsed + listOf("files", "image", "html", "rtf", "text").filterNot(parsed::contains)
    }

    private fun handleRootClipboardEvent(event: RootClipboardEvent) {
        if (!running) return
        if (event.sourcePackage == appContext.packageName) return
        if (isClipConsumed(event.timestamp)) return
        val fallbackSig = "root:${event.isRtf}:${event.html?.hashCode() ?: 0}:${event.text.hashCode()}:${event.text.length}"
        if (!tryClaimClip(event.timestamp, fallbackSig)) return

        val ignored = prefs.string(PurePastePreferences.IGNORED_APPS, "").split(',').map(String::trim).filter(String::isNotEmpty).toSet()
        if (event.sourcePackage != null && event.sourcePackage in ignored) return
        val selected = captureOrder().firstOrNull { kind ->
            when (kind) {
                "html" -> event.html != null && prefs.boolean(PurePastePreferences.CAPTURE_HTML, true)
                "rtf" -> event.text.isNotBlank() && event.isRtf && prefs.boolean(PurePastePreferences.CAPTURE_RTF, true)
                "text" -> event.text.isNotBlank() && prefs.boolean(PurePastePreferences.CAPTURE_TEXT, true)
                else -> false
            }
        } ?: return

        val sensitive = event.sensitive ||
            SensitiveContentClassifier.isPasswordManager(event.sourcePackage) ||
            SensitiveContentClassifier.contentLooksSensitive(event.text)
        if (policy().ignorePasswordManagersAndSystemSensitive && sensitive) return

        scope.launch(Dispatchers.IO) {
            runCatching {
                when (selected) {
                    "html" -> saveRichText(event.text, requireNotNull(event.html), "html", sensitive, event.sourcePackage)
                    "rtf" -> saveRichText(event.text, event.text, "rtf", sensitive, event.sourcePackage)
                    "text" -> if (!loopGuard.shouldSuppressText(event.text)) saveText(event.text, sensitive, event.sourcePackage)
                }
            }.onFailure { Log.w(TAG, "root clipboard capture skipped: ${it.message}") }
        }
    }

    override fun onPrimaryClipChanged() = capture()

    fun capture() {
        if (!running) return
        scope.launch(Dispatchers.IO) {
            runCatching { captureOnIo() }
                .onFailure { Log.w(TAG, "clipboard capture skipped: ${it.message}") }
        }
    }

    private suspend fun captureOnIo() {
        // 先读轻量 ClipDescription 做自写回与代次短路，未变更时跳过跨进程拉取完整 ClipData
        val peekDesc = runCatching { clipboard.primaryClipDescription }.getOrNull() ?: return
        if (peekDesc.extras?.getString(ORIGIN_EXTRA) != null || isClipConsumed(peekDesc.timestamp)) return

        val clip = runCatching { clipboard.primaryClip }.getOrNull() ?: return
        val description = clip.description
        if (description.extras?.getString(ORIGIN_EXTRA) != null || clip.itemCount == 0) return
        val timestamp = description.timestamp
        if (isClipConsumed(timestamp)) return

        val item = clip.getItemAt(0)
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.distinct()
        // Full 模式且 Root 守护进程就绪时，无 URI 的文本/HTML/RTF 唯一归属 Root 通道，前台绝不抢采或推进代次
        if (activeMode == AndroidRunMode.FULL && rootMonitor?.isReady() == true && uris.isEmpty()) return

        val uri = uris.firstOrNull()
        val html = item.htmlText?.takeIf(String::isNotBlank)
        val text = item.text?.toString() ?: runCatching { item.coerceToText(appContext)?.toString() }.getOrNull()
        val fallbackSig = "fg:${uris.joinToString(",")}:${html?.hashCode() ?: 0}:${text?.hashCode() ?: 0}:${text?.length ?: 0}"
        if (!tryClaimClip(timestamp, fallbackSig)) return

        val systemSensitive = SensitiveContentClassifier.isSystemSensitive(description)
        if (policy().ignorePasswordManagersAndSystemSensitive && systemSensitive) return

        val selected = captureOrder().firstOrNull { kind ->
            when (kind) {
                "files" -> uris.isNotEmpty() && (uris.size > 1 || !description.hasMimeType("image/*")) && prefs.boolean(PurePastePreferences.CAPTURE_FILES, true)
                "image" -> uris.size == 1 && description.hasMimeType("image/*") && prefs.boolean(PurePastePreferences.CAPTURE_IMAGE, true)
                "html" -> html != null && prefs.boolean(PurePastePreferences.CAPTURE_HTML, true)
                "rtf" -> !text.isNullOrBlank() && description.hasMimeType("text/rtf") && prefs.boolean(PurePastePreferences.CAPTURE_RTF, true)
                "text" -> !text.isNullOrBlank() && prefs.boolean(PurePastePreferences.CAPTURE_TEXT, true)
                else -> false
            }
        } ?: return

        when (selected) {
            "files" -> importSharedUrisOnIo(uris)
            "image" -> saveImageOnIo(requireNotNull(uri), systemSensitive, null)
            "html" -> {
                val sensitive = systemSensitive || SensitiveContentClassifier.contentLooksSensitive(text.orEmpty())
                if (policy().ignorePasswordManagersAndSystemSensitive && sensitive) return
                saveRichText(text.orEmpty(), requireNotNull(html), "html", sensitive, null)
            }
            "rtf" -> {
                val rtfText = requireNotNull(text)
                val sensitive = systemSensitive || SensitiveContentClassifier.contentLooksSensitive(rtfText)
                if (policy().ignorePasswordManagersAndSystemSensitive && sensitive) return
                saveRichText(rtfText, rtfText, "rtf", sensitive, null)
            }
            "text" -> {
                val value = requireNotNull(text)
                val sensitive = systemSensitive || SensitiveContentClassifier.contentLooksSensitive(value)
                if (policy().ignorePasswordManagersAndSystemSensitive && sensitive) return
                if (!loopGuard.shouldSuppressText(value)) saveText(value, sensitive, null)
            }
        }
    }

    suspend fun importSharedText(text: String, sourcePackage: String? = null) = withContext(Dispatchers.IO) {
        saveText(text, SensitiveContentClassifier.contentLooksSensitive(text), sourcePackage)
    }

    suspend fun importSharedUris(uris: List<Uri>, sourcePackage: String? = null) = withContext(Dispatchers.IO) { importSharedUrisOnIo(uris, sourcePackage) }

    private suspend fun importSharedUrisOnIo(uris: List<Uri>, sourcePackage: String? = null) {
        val values = uris.distinct()
        require(values.size <= 1_000) { "share_entry_limit" }
        if (values.isEmpty()) return
        val capturedAtMs = System.currentTimeMillis()
        if (values.size == 1 && appContext.contentResolver.getType(values.first())?.startsWith("image/") == true) {
            saveImageOnIo(values.first(), false, sourcePackage)
            return
        }
        val id = UuidV7.create()
        val revision = UuidV7.create()
        val now = ProtocolTime.now()
        val resolver = appContext.contentResolver
        val source = sourceApp(sourcePackage)

        // 先用 <5ms 元数据秒建占位卡片（prep_state = pending_content），实现分享即现卡片，后台单遍流式落盘转正
        val previewNames = values.take(5).mapIndexed { index, uri -> safeFileName(queryDisplayName(uri), "file-$index") }
        val estimatedSize = if (values.size == 1) queryDisplaySize(values.first()) ?: 0L else 0L
        val draftEntity = ClipboardItemEntity(
            id = id,
            syncKey = "pending-$id",
            kind = "files",
            sourceAppId = source?.first?.id ?: sourcePackage,
            sourceRevision = revision,
            contentDeviceId = deviceId,
            contentDeviceName = deviceNameProvider(),
            updatedByDeviceId = deviceId,
            content = JSONArray(previewNames).toString(),
            contentHash = "pending-$id",
            summary = if (values.size > 1) "${values.size} 个文件" else previewNames.first(),
            fileTypes = values.mapNotNull(resolver::getType).distinct().joinToString(",").takeIf(String::isNotBlank),
            sizeBytes = estimatedSize,
            useCount = 1,
            createdAt = now,
            updatedAt = now,
            metaUpdatedAt = now,
        )
        runCatching { onShareDraftStarted(draftEntity, source?.first) }

        var committed = false
        val staging = File(appContext.cacheDir, "share-import/$id")
        var destination: File? = null
        var ownedLiveFdPath: String? = null
        try {
            // 1. 单文件且支持持久化只读授权（系统 SAF / 文件选择器）时直接 1 遍流式算哈希走 external，零拷贝零配额
            if (values.size == 1) {
                val singleUri = values.first()
                val isDirectory = resolver.getType(singleUri) == DocumentsContract.Document.MIME_TYPE_DIR || DocumentsContract.isTreeUri(singleUri)
                if (!isDirectory && tryPersistableReadGrant(singleUri)) {
                    val hashed = runCatching { hashAndChunkContentUri(singleUri) }.getOrNull()
                    if (hashed != null) {
                        val name = previewNames.first()
                        if (loopGuard.shouldSuppressFiles(hashed.plaintextSha256, name, capturedAtMs)) return
                        val syncKey = ProtocolCrypto.filesSyncKey(hashed.plaintextSha256)
                        val entity = draftEntity.copy(
                            syncKey = syncKey,
                            content = JSONArray().put(name).toString(),
                            contentHash = hashed.plaintextSha256,
                            summary = name,
                            sizeBytes = hashed.plaintextBytes,
                        )
                        onCaptured(
                            CapturedClipboardItem(
                                entity = entity,
                                contentFile = null,
                                sourceUri = singleUri,
                                externalUri = singleUri,
                                isZip = false,
                                isRelayFile = false,
                                preComputedHash = hashed,
                                placeholderDraftId = id,
                                sourceApp = source?.first,
                                sourceIconFile = source?.second,
                            ),
                        )
                        committed = true
                        return
                    }
                }

                // 1.5 第三方临时授权单文件 + 当前已有在线局域网对端：持有只读 ParcelFileDescriptor 零拷贝直发（跳过数 GB 闪存拷贝）
                if (!isDirectory && hasOnlineLanPeer()) {
                    val pfd = runCatching { resolver.openFileDescriptor(singleUri, "r") }.getOrNull()
                    if (pfd != null) {
                        val isReg = runCatching {
                            android.system.OsConstants.S_ISREG(android.system.Os.fstat(pfd.fileDescriptor).st_mode)
                        }.getOrDefault(false)
                        if (isReg) {
                            val hashed = runCatching { hashAndChunkFileDescriptor(pfd.fileDescriptor) }.getOrNull()
                            if (hashed != null) {
                                val name = previewNames.first()
                                if (loopGuard.shouldSuppressFiles(hashed.plaintextSha256, name, capturedAtMs)) {
                                    runCatching { pfd.close() }
                                    return
                                }
                                val fdPath = com.purepaste.app.sync.LiveShareFdStore.register(id, pfd)
                                ownedLiveFdPath = fdPath
                                val syncKey = ProtocolCrypto.filesSyncKey(hashed.plaintextSha256)
                                val entity = draftEntity.copy(
                                    syncKey = syncKey,
                                    content = JSONArray().put(name).toString(),
                                    contentHash = hashed.plaintextSha256,
                                    summary = name,
                                    sizeBytes = hashed.plaintextBytes,
                                )
                                onCaptured(
                                    CapturedClipboardItem(
                                        entity = entity,
                                        contentFile = null,
                                        sourceUri = singleUri,
                                        liveFdPath = fdPath,
                                        isZip = false,
                                        isRelayFile = true,
                                        preComputedHash = hashed,
                                        placeholderDraftId = id,
                                        sourceApp = source?.first,
                                        sourceIconFile = source?.second,
                                    ),
                                )
                                committed = true
                                return
                            }
                        }
                        runCatching { pfd.close() }
                    }
                }
            }

            // 2. 第三方 App 临时授权 URI 或多文件/文件夹分享：落至独立 share-relay/ 中转目录，不进历史缓存配额
            ensureRelayDiskSpace()
            require(staging.mkdirs() || staging.isDirectory) { "share_staging_unavailable" }
            val counters = SnapshotCounters()
            val singleNonDir = values.size == 1 &&
                resolver.getType(values.first()) != DocumentsContract.Document.MIME_TYPE_DIR &&
                !DocumentsContract.isTreeUri(values.first())
            val singleHasher = if (singleNonDir) StreamingChunkHasher() else null
            val snapshots = values.mapIndexed { index, uri -> snapshotUriForRelay(uri, staging, index, counters, singleHasher) }
            val multiple = snapshots.size > 1 || snapshots.single().isDirectory
            shareRelayRoot.mkdirs()
            val published = File(shareRelayRoot.canonicalFile, "$id-$revision.${if (multiple) "zip" else "blob"}")
            destination = published
            if (multiple) {
                val zipSnapshot = File(staging, ".snapshot.zip")
                var lastCheckedZipBytes = 0L
                SafeZip.create(snapshots, staging, zipSnapshot) { zipBytes ->
                    if (zipBytes - lastCheckedZipBytes >= DISK_CHECK_STEP_BYTES) {
                        ensureRelayDiskSpace()
                        lastCheckedZipBytes = zipBytes
                    }
                }
                java.nio.file.Files.move(zipSnapshot.toPath(), published.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            } else {
                java.nio.file.Files.move(snapshots.single().toPath(), published.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            }
            val singlePreHash = if (!multiple && singleHasher != null) singleHasher.finish() else null
            val treeHash = if (multiple) {
                val entries = mutableListOf<FilesTreeManifestEntry>()
                for (snap in snapshots) {
                    val rootName = snap.name
                    if (snap.isDirectory) {
                        entries += FilesTreeManifestEntry(true, rootName, "")
                        snap.walkTopDown().drop(1).forEach { child ->
                            val rel = "$rootName/${child.relativeTo(snap).path.replace(File.separatorChar, '/')}"
                            if (child.isDirectory) {
                                entries += FilesTreeManifestEntry(true, rel, "")
                            } else if (child.isFile) {
                                entries += FilesTreeManifestEntry(false, rel, ProtocolCrypto.sha256File(child))
                            }
                        }
                    } else {
                        entries += FilesTreeManifestEntry(false, rootName, ProtocolCrypto.sha256File(snap))
                    }
                }
                ProtocolCrypto.filesTreeContentHash(entries)
            } else {
                singlePreHash?.plaintextSha256 ?: ProtocolCrypto.sha256File(published)
            }
            val names = JSONArray().apply { snapshots.forEach { put(it.name) } }.toString()
            val namesSignature = snapshots.map { it.name }.sorted().joinToString("\n")
            if (loopGuard.shouldSuppressFiles(treeHash, namesSignature, capturedAtMs)) {
                return
            }
            val syncKey = ProtocolCrypto.filesSyncKey(treeHash)
            val entity = draftEntity.copy(
                syncKey = syncKey,
                content = names,
                contentHash = treeHash,
                summary = if (snapshots.size > 1) "${snapshots.size} 个文件" else snapshots.single().name,
                sizeBytes = published.length(),
            )
            onCaptured(
                CapturedClipboardItem(
                    entity = entity,
                    contentFile = published,
                    isZip = multiple,
                    isRelayFile = true,
                    preComputedHash = singlePreHash,
                    placeholderDraftId = id,
                    sourceApp = source?.first,
                    sourceIconFile = source?.second,
                ),
            )
            committed = true
        } finally {
            staging.deleteRecursively()
            if (!committed) {
                ownedLiveFdPath?.let { com.purepaste.app.sync.LiveShareFdStore.close(it) }
                destination?.let { if (it.isDirectory) it.deleteRecursively() else it.delete() }
                runCatching { onShareDraftAborted(id) }
            }
        }
    }

    private fun hashAndChunkFileDescriptor(fd: java.io.FileDescriptor): PreComputedFileHash {
        val hasher = StreamingChunkHasher()
        val buf = ByteArray(256 * 1024)
        var offset = 0L
        while (true) {
            val n = try {
                android.system.Os.pread(fd, buf, 0, buf.size, offset)
            } catch (err: android.system.ErrnoException) {
                if (err.errno == android.system.OsConstants.EINTR) continue
                throw err
            }
            if (n <= 0) break
            hasher.update(buf, n)
            offset += n.toLong()
        }
        return hasher.finish()
    }

    /** 单遍流式计算整文件 SHA-256 与 4 MiB 块级明文 SHA-256，消除拷贝后二次/三次全盘重读。 */
    private class StreamingChunkHasher {
        private val chunkSize = 4 * 1024 * 1024
        private val fullDigest = java.security.MessageDigest.getInstance("SHA-256")
        private var chunkDigest = java.security.MessageDigest.getInstance("SHA-256")
        private val chunkHashes = JSONArray()
        private var inChunk = 0
        private var totalBytes = 0L
        private var chunkCount = 0

        fun update(buffer: ByteArray, length: Int) {
            if (length <= 0) return
            fullDigest.update(buffer, 0, length)
            totalBytes += length.toLong()
            var offset = 0
            while (offset < length) {
                val take = minOf(length - offset, chunkSize - inChunk)
                chunkDigest.update(buffer, offset, take)
                inChunk += take
                offset += take
                if (inChunk >= chunkSize) {
                    chunkHashes.put(ProtocolCrypto.hex(chunkDigest.digest()))
                    chunkCount++
                    chunkDigest = java.security.MessageDigest.getInstance("SHA-256")
                    inChunk = 0
                }
            }
        }

        fun finish(): PreComputedFileHash {
            if (inChunk > 0 || chunkCount == 0) {
                chunkHashes.put(ProtocolCrypto.hex(chunkDigest.digest()))
                chunkCount++
                inChunk = 0
            }
            return PreComputedFileHash(
                plaintextSha256 = ProtocolCrypto.hex(fullDigest.digest()),
                chunkHashesJson = chunkHashes.toString(),
                plaintextBytes = totalBytes,
                chunkCount = chunkCount,
            )
        }
    }

    private fun tryPersistableReadGrant(uri: Uri): Boolean = runCatching {
        appContext.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        true
    }.getOrDefault(false)

    private fun hashAndChunkContentUri(uri: Uri): PreComputedFileHash {
        val hasher = StreamingChunkHasher()
        appContext.contentResolver.openInputStream(uri)?.use { input ->
            val buf = ByteArray(128 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                if (n > 0) hasher.update(buf, n)
            }
        } ?: throw IllegalArgumentException("share_uri_unreadable")
        return hasher.finish()
    }

    private fun queryDisplaySize(uri: Uri): Long? = runCatching {
        appContext.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
            if (it.moveToFirst() && !it.isNull(0)) it.getLong(0).takeIf { s -> s >= 0L } else null
        }
    }.getOrNull()

    private fun ensureRelayDiskSpace() {
        val usable = appContext.filesDir.usableSpace
        if (usable > 0L && usable < RELAY_MIN_FREE_DISK_BYTES) {
            throw IllegalArgumentException("share_disk_space_low")
        }
    }

    private data class SnapshotCounters(var entries: Int = 0, var bytes: Long = 0, var lastDiskCheckBytes: Long = 0)

    private fun snapshotUriForRelay(
        uri: Uri,
        staging: File,
        index: Int,
        counters: SnapshotCounters,
        singleHasher: StreamingChunkHasher? = null,
    ): File {
        runCatching { appContext.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        val resolver = appContext.contentResolver
        val isDirectory = resolver.getType(uri) == DocumentsContract.Document.MIME_TYPE_DIR || DocumentsContract.isTreeUri(uri)
        val name = safeFileName(queryDisplayName(uri), "file-$index")
        val target = File(staging, name).let { if (it.exists()) File(staging, "${index.toString().padStart(4, '0')}-$name") else it }
        if (!isDirectory) { copyUriFileForRelay(uri, target, counters, singleHasher); return target }
        require(++counters.entries <= 100_000) { "share_entry_limit" }
        target.mkdirs()
        val rootId = if (DocumentsContract.isTreeUri(uri)) DocumentsContract.getTreeDocumentId(uri) else DocumentsContract.getDocumentId(uri)
        snapshotDocumentChildrenForRelay(uri, rootId, target, counters)
        return target
    }

    private fun snapshotDocumentChildrenForRelay(treeUri: Uri, parentDocumentId: String, directory: File, counters: SnapshotCounters) {
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocumentId)
        val columns = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE)
        appContext.contentResolver.query(children, columns, null, null, null)?.use { cursor ->
            val idCol = cursor.getColumnIndexOrThrow(columns[0])
            val nameCol = cursor.getColumnIndexOrThrow(columns[1])
            val mimeCol = cursor.getColumnIndexOrThrow(columns[2])
            while (cursor.moveToNext()) {
                val docId = cursor.getString(idCol)
                val child = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                val target = File(directory, safeFileName(cursor.getString(nameCol), "entry-${counters.entries}"))
                require(target.canonicalFile.toPath().startsWith(directory.canonicalFile.toPath()))
                require(!target.exists()) { "duplicate_share_entry" }
                if (cursor.getString(mimeCol) == DocumentsContract.Document.MIME_TYPE_DIR) {
                    require(++counters.entries <= 100_000) { "share_entry_limit" }
                    target.mkdirs()
                    snapshotDocumentChildrenForRelay(treeUri, docId, target, counters)
                } else copyUriFileForRelay(child, target, counters)
            }
        } ?: throw IllegalArgumentException("share_directory_unreadable")
    }

    private fun copyUriFileForRelay(
        uri: Uri,
        target: File,
        counters: SnapshotCounters,
        hasher: StreamingChunkHasher? = null,
    ) {
        require(++counters.entries <= 100_000) { "share_entry_limit" }
        target.parentFile?.mkdirs()
        appContext.contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(target).use { output ->
                val buffer = ByteArray(128 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    counters.bytes = Math.addExact(counters.bytes, count.toLong())
                    if (counters.bytes - counters.lastDiskCheckBytes >= DISK_CHECK_STEP_BYTES) {
                        ensureRelayDiskSpace()
                        counters.lastDiskCheckBytes = counters.bytes
                    }
                    hasher?.update(buffer, count)
                    output.write(buffer, 0, count)
                }
            }
        } ?: throw IllegalArgumentException("share_uri_unreadable")
    }

    private fun queryDisplayName(uri: Uri): String? = runCatching {
        val queryUri = if (DocumentsContract.isTreeUri(uri)) {
            DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
        } else {
            uri
        }
        appContext.contentResolver.query(queryUri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
    }.getOrNull()

    private fun safeFileName(raw: String?, fallback: String): String = raw.orEmpty().take(160)
        .replace(Regex("[\\x00/\\\\]"), "_").takeIf { it.isNotBlank() && it != "." && it != ".." } ?: fallback

    suspend fun writeText(item: ClipboardItemEntity, origin: LoopOrigin = LoopOrigin.WRITEBACK, plainOnly: Boolean = false): Boolean {
        val html = if (!plainOnly && item.subKind == "html" && !item.richContent.isNullOrBlank()) item.richContent else null
        return writeClipText(item, item.content, html, origin)
    }

    suspend fun writePlainText(item: ClipboardItemEntity, text: String = item.content, origin: LoopOrigin = LoopOrigin.WRITEBACK): Boolean =
        writeClipText(item, text, null, origin)

    private fun writeClipText(item: ClipboardItemEntity, text: String, html: String?, origin: LoopOrigin): Boolean {
        val gen = loopGuard.registerText(text, origin)
        val clip = if (html != null) ClipData.newHtmlText("PurePaste", text, html) else ClipData.newPlainText("PurePaste", text)
        clip.description.extras = PersistableBundle().apply {
            putString(ORIGIN_EXTRA, marker(item.syncKey, gen))
            if (item.isSensitive) putBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, true)
        }
        return setOrRevoke(clip, gen)
    }

    suspend fun writeImage(item: ClipboardItemEntity, origin: LoopOrigin = LoopOrigin.WRITEBACK): Boolean {
        val file = File(appContext.filesDir, item.content)
        if (!file.isFile) return false
        val bitmap = decodeDownsampled(file, 512) ?: return false
        val generation = try { loopGuard.registerImage(bitmap, origin) } finally { bitmap.recycle() }
        val uri = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", file)
        val clip = ClipData.newUri(appContext.contentResolver, "PurePaste", uri).also {
            it.description.extras = PersistableBundle().apply {
                putString(ORIGIN_EXTRA, marker(item.syncKey, generation))
                if (item.isSensitive) putBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
        }
        return setOrRevoke(clip, generation)
    }

    suspend fun writeFiles(item: ClipboardItemEntity, snapshot: File): Boolean {
        val files = if (snapshot.isDirectory) snapshot.walkTopDown().filter(File::isFile).take(1_000).toList() else listOf(snapshot).filter(File::isFile)
        if (files.isEmpty()) return false
        val namesSignature = files.map { it.name }.sorted().joinToString("\n")
        val generation = loopGuard.registerFiles(item.contentHash, namesSignature, LoopOrigin.WRITEBACK)
        val first = FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", files.first())
        val clip = ClipData.newUri(appContext.contentResolver, "PurePaste", first)
        files.drop(1).forEach { file -> clip.addItem(ClipData.Item(FileProvider.getUriForFile(appContext, "${appContext.packageName}.fileprovider", file))) }
        clip.description.extras = PersistableBundle().apply { putString(ORIGIN_EXTRA, marker(item.syncKey, generation)) }
        return setOrRevoke(clip, generation)
    }

    suspend fun writeFilePaths(item: ClipboardItemEntity, snapshot: File): Boolean {
        val files = if (snapshot.isDirectory) snapshot.walkTopDown().filter(File::isFile).take(1_000).toList() else listOf(snapshot).filter(File::isFile)
        if (files.isEmpty()) return false
        return writePlainText(item, files.joinToString("\n") { it.absolutePath })
    }

    private fun marker(syncKey: String, generation: Long) = "$deviceId:$syncKey:$generation:${System.currentTimeMillis() + 5_000}"
    private fun setOrRevoke(clip: ClipData, generation: Long): Boolean =
        runCatching { clipboard.setPrimaryClip(clip); true }.getOrElse { loopGuard.revoke(generation); false }

    private suspend fun saveText(text: String, sensitive: Boolean, sourcePackage: String?): ClipboardItemEntity? =
        saveTextEntry(
            plain = text,
            richText = null,
            subKind = SensitiveContentClassifier.classifyTextSubKind(text),
            sensitive = sensitive,
            sourcePackage = sourcePackage,
        )

    private suspend fun saveRichText(plainText: String, richText: String, subKind: String, sensitive: Boolean, sourcePackage: String?) {
        // 与 macOS / Windows 对齐：优先保留剪贴板原生 plainText，仅为空时回退 Html.fromHtml，杜绝第 2 层防回环穿透与 sync_key 漂移
        val plain = plainText.ifBlank {
            if (subKind == "html") Html.fromHtml(richText, Html.FROM_HTML_MODE_COMPACT).toString() else ""
        }
        if (plain.isEmpty() || loopGuard.shouldSuppressText(plain)) return
        saveTextEntry(plain, richText, subKind, sensitive, sourcePackage)
    }

    private suspend fun saveTextEntry(
        plain: String,
        richText: String?,
        subKind: String?,
        sensitive: Boolean,
        sourcePackage: String?,
    ): ClipboardItemEntity? {
        val maxBytes = prefs.int(PurePastePreferences.MAX_TEXT_MB, 4).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        val totalBytes = plain.toByteArray().size + (richText?.toByteArray()?.size ?: 0)
        if (maxBytes != null && totalBytes > maxBytes) return null
        val id = UuidV7.create()
        val revision = UuidV7.create()
        val now = ProtocolTime.now()
        val contentHash = ProtocolCrypto.textContentHash(plain)
        val syncKey = ProtocolCrypto.textSyncKey(contentHash)
        val summary = plain.codePoints().limit(256).toArray().let { String(it, 0, it.size) }
        val entity = ClipboardItemEntity(
            id = id, syncKey = syncKey, kind = "text", subKind = subKind, sourceAppId = sourcePackage, sourceRevision = revision,
            contentDeviceId = deviceId, contentDeviceName = deviceNameProvider(), updatedByDeviceId = deviceId,
            content = plain, richContent = richText, contentHash = contentHash, summary = summary,
            textCharCount = plain.codePointCount(0, plain.length), searchText = plain, sizeBytes = totalBytes.toLong(),
            useCount = 1, isSensitive = sensitive, createdAt = now, updatedAt = now, metaUpdatedAt = now,
        )
        val source = sourceApp(sourcePackage)
        onCaptured(CapturedClipboardItem(entity, sourceApp = source?.first, sourceIconFile = source?.second))
        return entity
    }

    /** 先单遍流式落盘（同时限额与算 SHA-256），再从私有文件降采样生成指纹与缩略图，避免二次打开瞬态 URI 和大图 OOM。 */
    private suspend fun saveImageOnIo(uri: Uri, sensitive: Boolean, sourcePackage: String?) {
        val capturedAtMs = System.currentTimeMillis()
        val maxBytes = prefs.int(PurePastePreferences.MAX_IMAGE_MB, 100).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        val id = UuidV7.create()
        val revision = UuidV7.create()
        val now = ProtocolTime.now()
        val temporary = File(appContext.cacheDir, "clipboard-staging/.$id-$revision.tmp").also { it.parentFile?.mkdirs() }
        val leaseId = UuidV7.create()
        var leaseStarted = false
        var stored = false
        var target: File? = null
        try {
            quotaLeases.begin(leaseId)
            leaseStarted = true
            val digest = MessageDigest.getInstance("SHA-256")
            var written = 0L
            appContext.contentResolver.openInputStream(uri)?.use { input ->
                FileOutputStream(temporary).use { output ->
                    val buffer = ByteArray(128 * 1024)
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        written = Math.addExact(written, count.toLong())
                        if (maxBytes != null && written > maxBytes) return
                        quotaLeases.reserve(leaseId, written)
                        digest.update(buffer, 0, count)
                        output.write(buffer, 0, count)
                    }
                }
            } ?: return

            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(temporary.absolutePath, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return

            val sampleBitmap = decodeDownsampled(temporary, 512) ?: return
            val fingerprint = try {
                if (loopGuard.shouldSuppressImage(sampleBitmap, capturedAtMs)) return
                loopGuard.fingerprint(sampleBitmap).hex()
            } finally {
                sampleBitmap.recycle()
            }

            // 按魔数使用真实图片扩展名（png/jpg/webp/gif），避免 FileProvider 返回 application/octet-stream 致重采变异为 files
            val ext = StorageFiles.detectImageExtension(temporary)
            val relative = "$id-$revision.$ext"
            val dest = File(contentRoot, relative)
            target = dest
            quotaLeases.preparePublish(leaseId, dest, false)
            java.nio.file.Files.move(temporary.toPath(), dest.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            quotaLeases.commit(leaseId, dest, false)

            val imgHash = ProtocolCrypto.hex(digest.digest())
            val syncKey = ProtocolCrypto.imageSyncKey(imgHash)
            val entity = ClipboardItemEntity(
                id = id, syncKey = syncKey, kind = "image", sourceAppId = sourcePackage, sourceRevision = revision,
                contentDeviceId = deviceId, contentDeviceName = deviceNameProvider(), updatedByDeviceId = deviceId,
                content = "clipboard-content/$relative", contentHash = imgHash, perceptualHash = fingerprint,
                summary = "图片 ${bounds.outWidth}×${bounds.outHeight}", sizeBytes = written,
                width = bounds.outWidth, height = bounds.outHeight, useCount = 1,
                isSensitive = sensitive, createdAt = now, updatedAt = now, metaUpdatedAt = now,
            )
            val source = sourceApp(sourcePackage)
            onCaptured(CapturedClipboardItem(entity, dest, Uri.fromFile(dest), sourceApp = source?.first, sourceIconFile = source?.second, quotaLeaseId = leaseId))
            stored = true
        } finally {
            temporary.delete()
            if (!stored) target?.delete()
            if (leaseStarted) quotaLeases.release(leaseId)
        }
    }

    private fun sourceApp(packageName: String?): Pair<ClipboardAppEntity, File>? {
        val id = packageName?.takeIf(String::isNotBlank) ?: return null
        sourceAppCache[id]?.takeIf { it.second.isFile }?.let { return it }
        return runCatching {
            val info = appContext.packageManager.getApplicationInfo(id, 0)
            val name = appContext.packageManager.getApplicationLabel(info).toString().take(80).ifBlank { id }
            val drawable = appContext.packageManager.getApplicationIcon(info)
            // 自适应和矢量图标直接绘制到目标尺寸，小位图不放大。
            val source = (drawable as? BitmapDrawable)?.bitmap
            val width = source?.width ?: drawable.intrinsicWidth.coerceAtLeast(1)
            val height = source?.height ?: drawable.intrinsicHeight.coerceAtLeast(1)
            val scale = SourceIconFiles.MAX_PIXELS.toFloat() / max(width, height)
            val targetWidth = (width * scale).toInt().coerceAtLeast(1)
            val targetHeight = (height * scale).toInt().coerceAtLeast(1)
            val bitmap = when {
                source == null -> Bitmap.createBitmap(targetWidth, targetHeight, Bitmap.Config.ARGB_8888).also { bmp ->
                    drawable.setBounds(0, 0, bmp.width, bmp.height)
                    drawable.draw(Canvas(bmp))
                }
                scale < 1f -> Bitmap.createScaledBitmap(source, targetWidth, targetHeight, true)
                else -> source
            }
            val bytes = ByteArrayOutputStream().use { out ->
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, out))
                out.toByteArray()
            }
            val hash = ProtocolCrypto.sha256Hex(bytes)
            val (accentStart, accentEnd) = SourceIconFiles.gradient(bitmap)
            if (bitmap !== source) bitmap.recycle()
            val directory = File(appContext.filesDir, "app-icons").apply { mkdirs() }
            val target = File(directory, "$hash.png")
            if (!target.isFile) {
                val temporary = File(directory, ".$hash.tmp")
                temporary.writeBytes(bytes)
                java.nio.file.Files.move(temporary.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
                SourceIconFiles.published(target)
            }
            val now = ProtocolTime.now()
            val pair = ClipboardAppEntity(id, name, hash, accentStart, accentEnd, "android", now, now) to target
            sourceAppCache[id] = pair
            pair
        }.onFailure { if (it is CancellationException) throw it }.getOrNull()
    }
}

internal fun decodeDownsampled(file: File, maxDim: Int): Bitmap? {
    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.absolutePath, opts)
    if (opts.outWidth <= 0 || opts.outHeight <= 0) return null
    var sample = 1
    while (max(opts.outWidth / sample, opts.outHeight / sample) > maxDim) sample *= 2
    return BitmapFactory.decodeFile(file.absolutePath, BitmapFactory.Options().apply { inSampleSize = sample })
}
