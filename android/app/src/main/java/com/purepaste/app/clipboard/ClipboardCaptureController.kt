package com.purepaste.app.clipboard

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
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
import com.purepaste.app.root.RootClipboardMonitor
import com.purepaste.app.storage.ClipboardAppEntity
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.sync.SafeZip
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

data class CapturedClipboardItem(
    val entity: ClipboardItemEntity,
    val contentFile: File? = null,
    val inlineContent: ByteArray? = null,
    val sourceUri: Uri? = null,
    val isZip: Boolean = false,
    val sourceApp: ClipboardAppEntity? = null,
    val sourceIconFile: File? = null,
    val quotaLeaseId: String? = null,
    val reservedBytes: Long = 0,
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
    private val onCaptured: suspend (CapturedClipboardItem) -> Unit,
) : ClipboardManager.OnPrimaryClipChangedListener {
    companion object {
        private const val TAG = "PurePasteCapture"
        const val ORIGIN_EXTRA = "com.purepaste.origin"
    }

    private val appContext = context.applicationContext
    private val clipboard = appContext.getSystemService(ClipboardManager::class.java)
    private val prefs = PurePastePreferences.get(appContext)
    private val contentRoot = File(appContext.filesDir, "clipboard-content").apply { mkdirs() }
    private val sourceAppCache = ConcurrentHashMap<String, Pair<ClipboardAppEntity, File>>()

    @Volatile private var running = false
    @Volatile private var activeMode: AndroidRunMode = AndroidRunMode.BASIC
    @Volatile private var rootMonitor: RootClipboardMonitor? = null
    @Volatile private var lastRootKey: String? = null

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
        if (activeMode == AndroidRunMode.FULL) {
            if (rootMonitor?.isReady() == true) {
                rootMonitor?.requestCapture()
            } else {
                startRootMonitor()
            }
        }
        // 前台时同时尝试读取一次（兼容图片/URI 等剪贴板类型）
        capture()
    }

    private fun startRootMonitor() {
        if (rootMonitor != null) return
        val monitor = RootClipboardMonitor(
            context = appContext,
            onReadyChanged = { ready ->
                AndroidModeManager.updateRuntimeFlags(appContext, rootClipboard = ready)
            },
            onClipboard = { text, timestamp, systemSensitive, sourcePackage ->
                handleRootTextEvent(text, timestamp, systemSensitive, sourcePackage)
            },
        )
        rootMonitor = monitor
        monitor.start()
    }

    private fun stopRootMonitor() {
        rootMonitor?.stop()
        rootMonitor = null
        AndroidModeManager.updateRuntimeFlags(appContext, rootClipboard = false)
    }

    private fun handleRootTextEvent(text: String, timestamp: Long, systemSensitive: Boolean, sourcePackage: String?) {
        if (!running || text.isEmpty()) return
        if (sourcePackage == appContext.packageName) return
        val dedupKey = "$timestamp:${text.hashCode()}:${text.length}"
        if (dedupKey == lastRootKey) return
        lastRootKey = dedupKey
        if (!prefs.boolean(PurePastePreferences.CAPTURE_TEXT, true)) return
        val ignored = prefs.string(PurePastePreferences.IGNORED_APPS, "").split(',').map(String::trim).filter(String::isNotEmpty).toSet()
        if (sourcePackage != null && sourcePackage in ignored) return
        val sensitive = systemSensitive || SensitiveContentClassifier.isPasswordManager(sourcePackage) || SensitiveContentClassifier.contentLooksSensitive(text)
        if (policy().ignorePasswordManagersAndSystemSensitive && sensitive) return
        if (loopGuard.shouldSuppressText(text)) return
        scope.launch(Dispatchers.IO) {
            runCatching { saveText(text, sensitive, sourcePackage) }
                .onFailure { Log.w(TAG, "root text capture skipped: ${it.message}") }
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
        val clip = runCatching { clipboard.primaryClip }.getOrNull() ?: return
        val description = clip.description
        if (description.extras?.getString(ORIGIN_EXTRA) != null || clip.itemCount == 0) return
        val systemSensitive = SensitiveContentClassifier.isSystemSensitive(description)
        if (policy().ignorePasswordManagersAndSystemSensitive && systemSensitive) return

        val item = clip.getItemAt(0)
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.distinct()
        val uri = uris.firstOrNull()
        val html = item.htmlText?.takeIf(String::isNotBlank)
        val text = item.text?.toString() ?: runCatching { item.coerceToText(appContext)?.toString() }.getOrNull()

        val orderNames = mapOf("文件" to "files", "图片" to "image", "纯文本" to "text")
        val order = prefs.string(PurePastePreferences.CAPTURE_ORDER, "files,image,html,rtf,text")
            .split(Regex("[,>\\s]+"))
            .mapNotNull { value -> (orderNames[value] ?: value.lowercase()).takeIf { it in setOf("files", "image", "html", "rtf", "text") } }
            .let { parsed -> parsed + listOf("files", "image", "html", "rtf", "text").filterNot(parsed::contains) }

        val selected = order.firstOrNull { kind ->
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
        val leaseId = UuidV7.create()
        val staging = File(appContext.cacheDir, "share-import/$id")
        var destination: File? = null
        var committed = false
        var leaseStarted = false
        try {
            quotaLeases.begin(leaseId)
            leaseStarted = true
            require(staging.mkdirs() || staging.isDirectory) { "share_staging_unavailable" }
            val counters = SnapshotCounters()
            val snapshots = values.mapIndexed { index, uri -> snapshotUri(uri, staging, index, counters, leaseId) }
            val multiple = snapshots.size > 1 || snapshots.single().isDirectory
            val published = File(contentRoot, "$id-$revision.${if (multiple) "zip" else "blob"}")
            destination = published
            quotaLeases.preparePublish(leaseId, published, multiple)
            if (multiple) {
                val zipSnapshot = File(staging, ".snapshot.zip")
                var reservedZipBytes = 0L
                SafeZip.create(snapshots, staging, zipSnapshot) { zipBytes ->
                    val unit = 4L * 1024 * 1024
                    val required = ((zipBytes + unit - 1) / unit) * unit
                    if (required > reservedZipBytes) {
                        quotaLeases.reserve(leaseId, Math.addExact(counters.bytes, required))
                        reservedZipBytes = required
                    }
                }
                java.nio.file.Files.move(zipSnapshot.toPath(), published.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            } else {
                java.nio.file.Files.move(snapshots.single().toPath(), published.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            }
            quotaLeases.commit(leaseId, published, multiple)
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
                                entries += FilesTreeManifestEntry(false, rel, sha256File(child))
                            }
                        }
                    } else {
                        entries += FilesTreeManifestEntry(false, rootName, sha256File(snap))
                    }
                }
                ProtocolCrypto.filesTreeContentHash(entries)
            } else {
                sha256File(published)
            }
            val names = JSONArray().apply { snapshots.forEach { put(it.name) } }.toString()
            val namesSignature = snapshots.map { it.name }.sorted().joinToString("\n")
            if (loopGuard.shouldSuppressFiles(treeHash, namesSignature, capturedAtMs)) {
                return
            }
            val syncKey = ProtocolCrypto.filesSyncKey(treeHash)
            val types = values.mapNotNull(appContext.contentResolver::getType).distinct().joinToString(",").takeIf(String::isNotBlank)
            val source = sourceApp(sourcePackage)
            val entity = ClipboardItemEntity(
                id = id, syncKey = syncKey, kind = "files", sourceAppId = source?.first?.id ?: sourcePackage, sourceRevision = revision,
                contentDeviceId = deviceId, contentDeviceName = deviceNameProvider(), updatedByDeviceId = deviceId,
                content = names, contentHash = treeHash,
                summary = if (snapshots.size > 1) "${snapshots.size} 个文件" else snapshots.single().name,
                fileTypes = types, sizeBytes = published.length(), useCount = 1, createdAt = now, updatedAt = now, metaUpdatedAt = now,
            )
            onCaptured(CapturedClipboardItem(entity, published, isZip = multiple, sourceApp = source?.first, sourceIconFile = source?.second, quotaLeaseId = leaseId, reservedBytes = published.length()))
            committed = true
        } finally {
            staging.deleteRecursively()
            if (!committed) destination?.let { if (it.isDirectory) it.deleteRecursively() else it.delete() }
            if (leaseStarted) quotaLeases.release(leaseId)
        }
    }

    private data class SnapshotCounters(var entries: Int = 0, var bytes: Long = 0)

    private fun snapshotUri(uri: Uri, staging: File, index: Int, counters: SnapshotCounters, leaseId: String): File {
        runCatching { appContext.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        val resolver = appContext.contentResolver
        val isDirectory = resolver.getType(uri) == DocumentsContract.Document.MIME_TYPE_DIR || DocumentsContract.isTreeUri(uri)
        val name = safeFileName(queryDisplayName(uri), "file-$index")
        val target = File(staging, name).let { if (it.exists()) File(staging, "${index.toString().padStart(4, '0')}-$name") else it }
        if (!isDirectory) { copyUriFile(uri, target, counters, leaseId); return target }
        require(++counters.entries <= 100_000) { "share_entry_limit" }
        target.mkdirs()
        val rootId = if (DocumentsContract.isTreeUri(uri)) DocumentsContract.getTreeDocumentId(uri) else DocumentsContract.getDocumentId(uri)
        snapshotDocumentChildren(uri, rootId, target, counters, leaseId)
        return target
    }

    private fun snapshotDocumentChildren(treeUri: Uri, parentDocumentId: String, directory: File, counters: SnapshotCounters, leaseId: String) {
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
                    snapshotDocumentChildren(treeUri, docId, target, counters, leaseId)
                } else copyUriFile(child, target, counters, leaseId)
            }
        } ?: throw IllegalArgumentException("share_directory_unreadable")
    }

    private fun copyUriFile(uri: Uri, target: File, counters: SnapshotCounters, leaseId: String) {
        require(++counters.entries <= 100_000) { "share_entry_limit" }
        target.parentFile?.mkdirs()
        appContext.contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(target).use { output ->
                val buffer = ByteArray(128 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    counters.bytes = Math.addExact(counters.bytes, count.toLong())
                    quotaLeases.reserve(leaseId, counters.bytes)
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
        val gen = loopGuard.registerText(item.content, origin)
        val token = marker(item.syncKey, gen)
        val clip = if (!plainOnly && item.subKind == "html" && !item.richContent.isNullOrBlank()) {
            ClipData.newHtmlText("PurePaste", item.content, item.richContent)
        } else ClipData.newPlainText("PurePaste", item.content)
        clip.description.extras = PersistableBundle().apply {
            putString(ORIGIN_EXTRA, token)
            if (item.isSensitive) putBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, true)
        }
        return setOrRevoke(clip, gen)
    }

    suspend fun writePlainText(item: ClipboardItemEntity, text: String = item.content, origin: LoopOrigin = LoopOrigin.WRITEBACK): Boolean {
        val gen = loopGuard.registerText(text, origin)
        val token = marker(item.syncKey, gen)
        val clip = ClipData.newPlainText("PurePaste", text).also {
            it.description.extras = PersistableBundle().apply {
                putString(ORIGIN_EXTRA, token)
                if (item.isSensitive) putBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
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

    private suspend fun saveText(text: String, sensitive: Boolean, sourcePackage: String?): ClipboardItemEntity? {
        val maxBytes = prefs.int(PurePastePreferences.MAX_TEXT_MB, 4).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        val rawBytes = text.toByteArray()
        if (maxBytes != null && rawBytes.size > maxBytes) return null
        val id = UuidV7.create()
        val revision = UuidV7.create()
        val now = ProtocolTime.now()
        val contentHash = ProtocolCrypto.textContentHash(text)
        val syncKey = ProtocolCrypto.textSyncKey(contentHash)
        val summary = text.codePoints().limit(256).toArray().let { String(it, 0, it.size) }
        val subKind = SensitiveContentClassifier.classifyTextSubKind(text)
        val entity = ClipboardItemEntity(
            id = id, syncKey = syncKey, kind = "text", subKind = subKind, sourceAppId = sourcePackage, sourceRevision = revision,
            contentDeviceId = deviceId, contentDeviceName = deviceNameProvider(), updatedByDeviceId = deviceId,
            content = text, contentHash = contentHash, summary = summary,
            textCharCount = text.codePointCount(0, text.length), searchText = text,
            sizeBytes = rawBytes.size.toLong(), useCount = 1, isSensitive = sensitive,
            createdAt = now, updatedAt = now, metaUpdatedAt = now,
        )
        val source = sourceApp(sourcePackage)
        onCaptured(CapturedClipboardItem(entity, sourceApp = source?.first, sourceIconFile = source?.second))
        return entity
    }

    private suspend fun saveRichText(plainText: String, richText: String, subKind: String, sensitive: Boolean, sourcePackage: String?) {
        // 与 macOS / Windows 对齐：优先保留剪贴板原生 plainText，仅为空时回退 Html.fromHtml，杜绝第 2 层防回环穿透与 sync_key 漂移
        val plain = plainText.ifBlank {
            if (subKind == "html") Html.fromHtml(richText, Html.FROM_HTML_MODE_COMPACT).toString() else ""
        }
        if (plain.isEmpty()) return
        val maxBytes = prefs.int(PurePastePreferences.MAX_TEXT_MB, 4).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        val totalBytes = plain.toByteArray().size + richText.toByteArray().size
        if (maxBytes != null && totalBytes > maxBytes) return
        if (loopGuard.shouldSuppressText(plain)) return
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
            val ext = detectImageExtension(temporary)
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
            val inline = if (written <= 512 * 1024) dest.readBytes() else null
            val source = sourceApp(sourcePackage)
            onCaptured(CapturedClipboardItem(entity, dest, inline, Uri.fromFile(dest), sourceApp = source?.first, sourceIconFile = source?.second, quotaLeaseId = leaseId, reservedBytes = written))
            stored = true
        } finally {
            temporary.delete()
            if (!stored) target?.delete()
            if (leaseStarted) quotaLeases.release(leaseId)
        }
    }

    private fun detectImageExtension(file: File): String {
        val header = ByteArray(12)
        val read = runCatching { file.inputStream().use { it.read(header) } }.getOrDefault(0)
        if (read >= 8 && header[0] == 0x89.toByte() && header[1] == 0x50.toByte() && header[2] == 0x4E.toByte() && header[3] == 0x47.toByte()) return "png"
        if (read >= 3 && header[0] == 0xFF.toByte() && header[1] == 0xD8.toByte() && header[2] == 0xFF.toByte()) return "jpg"
        if (read >= 12 && header[0] == 0x52.toByte() && header[1] == 0x49.toByte() && header[2] == 0x46.toByte() && header[3] == 0x46.toByte() &&
            header[8] == 0x57.toByte() && header[9] == 0x45.toByte() && header[10] == 0x42.toByte() && header[11] == 0x50.toByte()
        ) return "webp"
        if (read >= 6 && header[0] == 0x47.toByte() && header[1] == 0x49.toByte() && header[2] == 0x46.toByte() && header[3] == 0x38.toByte()) return "gif"
        return "png"
    }

    private fun decodeDownsampled(file: File, maxDim: Int): Bitmap? {
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, opts)
        if (opts.outWidth <= 0 || opts.outHeight <= 0) return null
        var sample = 1
        while (max(opts.outWidth / sample, opts.outHeight / sample) > maxDim) sample *= 2
        return BitmapFactory.decodeFile(file.absolutePath, BitmapFactory.Options().apply { inSampleSize = sample })
    }

    private fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return ProtocolCrypto.hex(digest.digest())
    }

    private fun sourceApp(packageName: String?): Pair<ClipboardAppEntity, File>? {
        val id = packageName?.takeIf(String::isNotBlank) ?: return null
        sourceAppCache[id]?.takeIf { it.second.isFile }?.let { return it }
        return runCatching {
            val info = appContext.packageManager.getApplicationInfo(id, 0)
            val name = appContext.packageManager.getApplicationLabel(info).toString().take(80).ifBlank { id }
            val drawable = appContext.packageManager.getApplicationIcon(info)
            val ownsSource = drawable !is BitmapDrawable
            val source = (drawable as? BitmapDrawable)?.bitmap ?: Bitmap.createBitmap(
                drawable.intrinsicWidth.coerceAtLeast(1), drawable.intrinsicHeight.coerceAtLeast(1), Bitmap.Config.ARGB_8888,
            ).also { bmp -> drawable.setBounds(0, 0, bmp.width, bmp.height); drawable.draw(Canvas(bmp)) }
            val bitmap = if (source.width > 128 || source.height > 128) {
                val scale = minOf(128f / source.width, 128f / source.height)
                Bitmap.createScaledBitmap(source, (source.width * scale).toInt().coerceAtLeast(1), (source.height * scale).toInt().coerceAtLeast(1), true)
            } else source
            val (accentStart, accentEnd) = extractAccentGradient(bitmap)
            val bytes = ByteArrayOutputStream().use { out -> check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)); out.toByteArray() }
            if (bitmap !== source) bitmap.recycle()
            if (ownsSource) source.recycle()
            val hash = ProtocolCrypto.sha256Hex(bytes)
            val directory = File(appContext.filesDir, "app-icons").apply { mkdirs() }
            val target = File(directory, "$hash.png")
            if (!target.isFile) {
                val temporary = File(directory, ".$hash.tmp")
                temporary.writeBytes(bytes)
                java.nio.file.Files.move(temporary.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            val now = ProtocolTime.now()
            val pair = ClipboardAppEntity(id, name, hash, accentStart, accentEnd, "android", now, now) to target
            sourceAppCache[id] = pair
            pair
        }.getOrNull()
    }

    /** 从来源应用图标采样提取主色渐变，让不同 App 的卡片顶栏拥有 EcoPaste 原版辨识度。 */
    private fun extractAccentGradient(bitmap: Bitmap): Pair<String, String> {
        val sample = Bitmap.createScaledBitmap(bitmap, 24, 24, true)
        var bestR = 43; var bestG = 143; var bestB = 247; var bestScore = -1f
        val hsv = FloatArray(3)
        for (y in 0 until sample.height) {
            for (x in 0 until sample.width) {
                val pixel = sample.getPixel(x, y)
                if (Color.alpha(pixel) < 160) continue
                Color.colorToHSV(pixel, hsv)
                val sat = hsv[1]; val value = hsv[2]
                if (sat < 0.22f || value < 0.22f || value > 0.96f) continue
                val score = sat * 0.7f + (1f - kotlin.math.abs(value - 0.62f)) * 0.3f
                if (score > bestScore) {
                    bestScore = score
                    bestR = Color.red(pixel); bestG = Color.green(pixel); bestB = Color.blue(pixel)
                }
            }
        }
        if (sample !== bitmap) sample.recycle()
        Color.RGBToHSV(bestR, bestG, bestB, hsv)
        val startColor = Color.HSVToColor(floatArrayOf(hsv[0], hsv[1].coerceIn(0.45f, 0.85f), hsv[2].coerceIn(0.55f, 0.82f)))
        val endColor = Color.HSVToColor(floatArrayOf((hsv[0] + 10f) % 360f, (hsv[1] + 0.08f).coerceIn(0.50f, 0.92f), (hsv[2] - 0.14f).coerceIn(0.38f, 0.70f)))
        return String.format("#%06X", 0xFFFFFF and startColor) to String.format("#%06X", 0xFFFFFF and endColor)
    }
}
