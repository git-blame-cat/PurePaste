package com.purepaste.app.clipboard

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.net.Uri
import android.os.PersistableBundle
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.text.Html
import androidx.core.content.FileProvider
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardAppEntity
import com.purepaste.app.sync.SafeZip
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import org.json.JSONArray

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

class ClipboardCaptureController(
    private val context: Context,
    private val scope: CoroutineScope,
    private val deviceId: String,
    private val policy: () -> ClipboardPolicy,
    private val loopGuard: ClipboardLoopGuard,
    private val quotaLeases: ContentQuotaLeaseStore,
    private val onCaptured: suspend (CapturedClipboardItem) -> Unit,
) : ClipboardManager.OnPrimaryClipChangedListener {
    companion object {
        const val ORIGIN_EXTRA = "com.purepaste.origin"
        const val SOURCE_PACKAGE_EXTRA = "com.purepaste.source_package"
    }

    private val clipboard = context.getSystemService(ClipboardManager::class.java)
    private val uiPreferences = context.getSharedPreferences("purepaste_ui", Context.MODE_PRIVATE)
    private val contentRoot = File(context.filesDir, "clipboard-content").apply { mkdirs() }
    @Volatile private var running = false

    fun start() {
        if (running) return
        running = true; clipboard.addPrimaryClipChangedListener(this); capture()
    }
    fun stop() { if (running) { running = false; clipboard.removePrimaryClipChangedListener(this) } }
    override fun onPrimaryClipChanged() = capture()

    fun capture() {
        if (!running) return
        val clip = clipboard.primaryClip ?: return; val description = clip.description
        if (description.extras?.getString(ORIGIN_EXTRA) != null || clip.itemCount == 0) return
        val sourcePackage = description.extras?.getString(SOURCE_PACKAGE_EXTRA)
        val ignored = uiPreferences.getString("ignored_apps", "").orEmpty().split(',').map(String::trim).filter(String::isNotEmpty).toSet()
        if (sourcePackage != null && sourcePackage in ignored) return
        val systemSensitive = SensitiveContentClassifier.isSystemSensitive(description)
        if (policy().ignorePasswordManagersAndSystemSensitive && (systemSensitive || SensitiveContentClassifier.isPasswordManager(sourcePackage))) return
        val item = clip.getItemAt(0)
        val text = item.text?.toString() ?: item.coerceToText(context)?.toString()
        val html = item.htmlText?.takeIf(String::isNotBlank)
        val uri = item.uri
        val orderNames = mapOf("文件" to "files", "图片" to "image", "纯文本" to "text")
        val order = uiPreferences.getString("capture_order", "files,image,html,rtf,text").orEmpty()
            .split(Regex("[,>\\s]+"))
            .mapNotNull { value -> (orderNames[value] ?: value.lowercase()).takeIf { it in setOf("files", "image", "html", "rtf", "text") } }
            .let { parsed -> parsed + listOf("files", "image", "html", "rtf", "text").filterNot(parsed::contains) }
        val selected = order.firstOrNull { kind -> when (kind) {
            "files" -> uri != null && !description.hasMimeType("image/*") && uiPreferences.getBoolean("capture_files", true)
            "image" -> uri != null && description.hasMimeType("image/*") && uiPreferences.getBoolean("capture_image", true)
            "html" -> html != null && uiPreferences.getBoolean("capture_html", true)
            "rtf" -> !text.isNullOrBlank() && description.hasMimeType("text/rtf") && uiPreferences.getBoolean("capture_rtf", true)
            "text" -> !text.isNullOrBlank() && uiPreferences.getBoolean("capture_text", true)
            else -> false
        } } ?: return
        when (selected) {
            "files" -> scope.launch { importSharedUris(listOf(requireNotNull(uri))) }
            "image" -> scope.launch { saveImage(requireNotNull(uri), systemSensitive, sourcePackage) }
            "html" -> scope.launch { saveRichText(text.orEmpty(), requireNotNull(html), "html", systemSensitive || SensitiveContentClassifier.contentLooksSensitive(text.orEmpty()), sourcePackage) }
            "rtf" -> scope.launch { saveRichText(requireNotNull(text), text, "rtf", systemSensitive || SensitiveContentClassifier.contentLooksSensitive(text), sourcePackage) }
            "text" -> if (!loopGuard.shouldSuppressText(requireNotNull(text))) scope.launch { saveText(text, systemSensitive || SensitiveContentClassifier.contentLooksSensitive(text), sourcePackage) }
        }
    }

    suspend fun importSharedText(text: String) = saveText(text, SensitiveContentClassifier.contentLooksSensitive(text), null)

    suspend fun importSharedUris(uris: List<Uri>) = withContext(Dispatchers.IO) { importSharedUrisOnIo(uris) }

    private suspend fun importSharedUrisOnIo(uris: List<Uri>) {
        val values = uris.distinct()
        require(values.size <= 1_000) { "share_entry_limit" }
        if (values.isEmpty()) return
        if (values.size == 1 && context.contentResolver.getType(values.first())?.startsWith("image/") == true) {
            saveImage(values.first(), false, null)
            return
        }
        val id = UuidV7.create(); val revision = UuidV7.create(); val now = ProtocolTime.now()
        val leaseId = UuidV7.create()
        val staging = File(context.cacheDir, "share-import/$id")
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
                    val reserveUnit = 1024L * 1024L
                    val required = Math.multiplyExact(Math.floorDiv(Math.addExact(zipBytes, reserveUnit - 1), reserveUnit), reserveUnit)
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
            val names = JSONArray().apply { snapshots.forEach { put(it.name.substringAfter('-')) } }.toString()
            val types = values.mapNotNull(context.contentResolver::getType).distinct().joinToString(",").takeIf(String::isNotBlank)
            val entity = ClipboardItemEntity(
                id = id, syncKey = id, kind = "files", sourceRevision = revision,
                contentDeviceId = deviceId, contentDeviceName = android.os.Build.MODEL, updatedByDeviceId = deviceId,
                content = names, contentHash = sha256File(published), summary = if (multiple) "${snapshots.size} 个文件" else snapshots.single().name.substringAfter('-'),
                fileTypes = types, sizeBytes = published.length(), createdAt = now, updatedAt = now, metaUpdatedAt = now,
            )
            onCaptured(CapturedClipboardItem(entity, published, isZip = multiple, quotaLeaseId = leaseId, reservedBytes = published.length()))
            committed = true
        } finally {
            staging.deleteRecursively()
            if (!committed) destination?.let { if (it.isDirectory) it.deleteRecursively() else it.delete() }
            if (leaseStarted) quotaLeases.release(leaseId)
        }
    }

    private data class SnapshotCounters(var entries: Int = 0, var bytes: Long = 0)

    /** ACTION_SEND 的授权可能不可持久化，因此在冷启动处理链内立即复制为应用私有不可变快照。 */
    private fun snapshotUri(uri: Uri, staging: File, index: Int, counters: SnapshotCounters, leaseId: String): File {
        runCatching { context.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        val resolver = context.contentResolver
        val isDirectory = resolver.getType(uri) == DocumentsContract.Document.MIME_TYPE_DIR || DocumentsContract.isTreeUri(uri)
        val name = safeFileName(queryDisplayName(uri), "file-$index")
        val target = File(staging, "${index.toString().padStart(4, '0')}-$name")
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
        context.contentResolver.query(children, columns, null, null, null)?.use { cursor ->
            val idColumn = cursor.getColumnIndexOrThrow(columns[0]); val nameColumn = cursor.getColumnIndexOrThrow(columns[1]); val mimeColumn = cursor.getColumnIndexOrThrow(columns[2])
            while (cursor.moveToNext()) {
                val documentId = cursor.getString(idColumn)
                val child = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
                val target = File(directory, safeFileName(cursor.getString(nameColumn), "entry-${counters.entries}"))
                require(target.canonicalFile.toPath().startsWith(directory.canonicalFile.toPath()))
                require(!target.exists()) { "duplicate_share_entry" }
                if (cursor.getString(mimeColumn) == DocumentsContract.Document.MIME_TYPE_DIR) {
                    require(++counters.entries <= 100_000) { "share_entry_limit" }
                    target.mkdirs(); snapshotDocumentChildren(treeUri, documentId, target, counters, leaseId)
                } else copyUriFile(child, target, counters, leaseId)
            }
        } ?: throw IllegalArgumentException("share_directory_unreadable")
    }

    private fun copyUriFile(uri: Uri, target: File, counters: SnapshotCounters, leaseId: String) {
        require(++counters.entries <= 100_000) { "share_entry_limit" }
        target.parentFile?.mkdirs()
        context.contentResolver.openInputStream(uri)?.use { input ->
            FileOutputStream(target).use { output ->
                val buffer = ByteArray(128 * 1024)
                while (true) {
                    val count = input.read(buffer); if (count < 0) break
                    counters.bytes = Math.addExact(counters.bytes, count.toLong())
                    quotaLeases.reserve(leaseId, counters.bytes)
                    output.write(buffer, 0, count)
                }
                output.fd.sync()
            }
        } ?: throw IllegalArgumentException("share_uri_unreadable")
    }

    private fun queryDisplayName(uri: Uri): String? = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
        if (cursor.moveToFirst()) cursor.getString(0) else null
    }

    private fun safeFileName(raw: String?, fallback: String): String = raw.orEmpty().take(160)
        .replace(Regex("[\\x00/\\\\]"), "_").takeIf { it.isNotBlank() && it != "." && it != ".." } ?: fallback

    suspend fun writeText(item: ClipboardItemEntity, origin: LoopOrigin = LoopOrigin.WRITEBACK, plainOnly: Boolean = false): Boolean {
        val token = marker(item.syncKey, loopGuard.registerText(item.content, origin))
        val clip = if (!plainOnly && item.subKind == "html" && !item.richContent.isNullOrBlank()) {
            ClipData.newHtmlText("PurePaste", item.content, item.richContent)
        } else ClipData.newPlainText("PurePaste", item.content)
        clip.description.extras = PersistableBundle().apply { putString(ORIGIN_EXTRA, token) }
        return setOrRevoke(clip)
    }

    suspend fun writePlainText(item: ClipboardItemEntity, text: String = item.content, origin: LoopOrigin = LoopOrigin.WRITEBACK): Boolean {
        val token = marker(item.syncKey, loopGuard.registerText(text, origin))
        val clip = ClipData.newPlainText("PurePaste", text).also {
            it.description.extras = PersistableBundle().apply { putString(ORIGIN_EXTRA, token) }
        }
        return setOrRevoke(clip)
    }

    suspend fun writeImage(item: ClipboardItemEntity, origin: LoopOrigin = LoopOrigin.WRITEBACK): Boolean {
        val file = File(context.filesDir, item.content); if (!file.isFile) return false
        val bitmap = BitmapFactory.decodeFile(file.absolutePath) ?: return false
        val generation = try { loopGuard.registerImage(bitmap, origin) } finally { bitmap.recycle() }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val clip = ClipData.newUri(context.contentResolver, "PurePaste", uri).also {
            it.description.extras = PersistableBundle().apply { putString(ORIGIN_EXTRA, marker(item.syncKey, generation)) }
        }
        return setOrRevoke(clip)
    }

    suspend fun writeFiles(item: ClipboardItemEntity, snapshot: File): Boolean {
        val files = if (snapshot.isDirectory) snapshot.walkTopDown().filter(File::isFile).take(1_000).toList() else listOf(snapshot).filter(File::isFile)
        if (files.isEmpty()) return false
        val first = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", files.first())
        val clip = ClipData.newUri(context.contentResolver, "PurePaste", first)
        files.drop(1).forEach { file -> clip.addItem(ClipData.Item(FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file))) }
        clip.description.extras = PersistableBundle().apply { putString(ORIGIN_EXTRA, marker(item.syncKey, System.nanoTime())) }
        return setOrRevoke(clip)
    }

    suspend fun writeFilePaths(item: ClipboardItemEntity, snapshot: File): Boolean {
        val files = if (snapshot.isDirectory) snapshot.walkTopDown().filter(File::isFile).take(1_000).toList() else listOf(snapshot).filter(File::isFile)
        if (files.isEmpty()) return false
        return writePlainText(item, files.joinToString("\n") { it.absolutePath })
    }

    private fun marker(syncKey: String, generation: Long) = "$deviceId:$syncKey:$generation:${System.currentTimeMillis() + 5_000}"
    private fun setOrRevoke(clip: ClipData): Boolean = runCatching { clipboard.setPrimaryClip(clip); true }.getOrElse { loopGuard.revokeLatest(); false }

    private suspend fun saveText(text: String, sensitive: Boolean, sourcePackage: String?): ClipboardItemEntity {
        val maxBytes = uiPreferences.getInt("max_text_mb", 4).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        require(maxBytes == null || text.toByteArray().size <= maxBytes) { "text_capture_too_large" }
        val id = UuidV7.create(); val revision = UuidV7.create(); val now = ProtocolTime.now()
        val summary = text.codePoints().limit(256).toArray().let { String(it, 0, it.size) }
        val entity = ClipboardItemEntity(
            id = id, syncKey = id, kind = "text", sourceAppId = sourcePackage, sourceRevision = revision,
            contentDeviceId = deviceId, contentDeviceName = android.os.Build.MODEL, updatedByDeviceId = deviceId,
            content = text, contentHash = ProtocolCrypto.sha256Hex("text:$text".toByteArray()), summary = summary,
            textCharCount = text.codePointCount(0, text.length), searchText = text,
            sizeBytes = text.toByteArray().size.toLong(), isSensitive = sensitive,
            createdAt = now, updatedAt = now, metaUpdatedAt = now,
        )
        val source = sourceApp(sourcePackage)
        onCaptured(CapturedClipboardItem(entity, sourceApp = source?.first, sourceIconFile = source?.second)); return entity
    }

    private suspend fun saveRichText(plainText: String, richText: String, subKind: String, sensitive: Boolean, sourcePackage: String?) {
        val plain = if (subKind == "html") Html.fromHtml(richText, Html.FROM_HTML_MODE_COMPACT).toString().ifBlank { plainText } else plainText
        val maxBytes = uiPreferences.getInt("max_text_mb", 4).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        require(maxBytes == null || plain.toByteArray().size + richText.toByteArray().size <= maxBytes) { "rich_text_capture_too_large" }
        if (loopGuard.shouldSuppressText(plain)) return
        val id = UuidV7.create(); val revision = UuidV7.create(); val now = ProtocolTime.now()
        val summary = plain.codePoints().limit(256).toArray().let { String(it, 0, it.size) }
        val entity = ClipboardItemEntity(
            id = id, syncKey = id, kind = "text", subKind = subKind, sourceAppId = sourcePackage, sourceRevision = revision,
            contentDeviceId = deviceId, contentDeviceName = android.os.Build.MODEL, updatedByDeviceId = deviceId,
            content = plain, richContent = richText, contentHash = ProtocolCrypto.sha256Hex("$subKind:$richText".toByteArray()), summary = summary,
            textCharCount = plain.codePointCount(0, plain.length), searchText = plain, sizeBytes = (plain.toByteArray().size + richText.toByteArray().size).toLong(),
            isSensitive = sensitive, createdAt = now, updatedAt = now, metaUpdatedAt = now,
        )
        val source = sourceApp(sourcePackage)
        onCaptured(CapturedClipboardItem(entity, sourceApp = source?.first, sourceIconFile = source?.second))
    }

    private suspend fun saveImage(uri: Uri, sensitive: Boolean, sourcePackage: String?) = withContext(Dispatchers.IO) {
        saveImageOnIo(uri, sensitive, sourcePackage)
    }

    private suspend fun saveImageOnIo(uri: Uri, sensitive: Boolean, sourcePackage: String?) {
        val maxBytes = uiPreferences.getInt("max_image_mb", 100).takeIf { it > 0 }?.toLong()?.times(1024 * 1024)
        val knownSize = runCatching { context.contentResolver.openAssetFileDescriptor(uri, "r")?.use { it.length } }.getOrNull()
        require(maxBytes == null || knownSize == null || knownSize < 0 || knownSize <= maxBytes) { "image_capture_too_large" }
        val bitmap = context.contentResolver.openInputStream(uri)?.use(BitmapFactory::decodeStream)
            ?: throw IllegalArgumentException("share_uri_unreadable")
        try {
            if (loopGuard.shouldSuppressImage(bitmap)) return
            val id = UuidV7.create(); val revision = UuidV7.create(); val now = ProtocolTime.now()
            val relative = "$id-$revision.image"; val target = File(contentRoot, relative)
            val temporary = File(context.cacheDir, "clipboard-staging/.$relative.tmp").also { it.parentFile?.mkdirs() }
            val leaseId = UuidV7.create()
            var leaseStarted = false
            var stored = false
            try {
                quotaLeases.begin(leaseId)
                leaseStarted = true
                context.contentResolver.openInputStream(uri)?.use { input -> FileOutputStream(temporary).use { output ->
                    val buffer = ByteArray(128 * 1024); var written = 0L
                    while (true) {
                        val count = input.read(buffer); if (count < 0) break
                        written = Math.addExact(written, count.toLong()); quotaLeases.reserve(leaseId, written)
                        output.write(buffer, 0, count)
                    }
                    output.fd.sync()
                } } ?: throw IllegalArgumentException("share_uri_unreadable")
                quotaLeases.preparePublish(leaseId, target, false)
                java.nio.file.Files.move(temporary.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
                quotaLeases.commit(leaseId, target, false)
                val digest = sha256File(target); val fingerprint = loopGuard.fingerprint(bitmap).hex()
                val entity = ClipboardItemEntity(
                    id = id, syncKey = id, kind = "image", sourceAppId = sourcePackage, sourceRevision = revision,
                    contentDeviceId = deviceId, contentDeviceName = android.os.Build.MODEL, updatedByDeviceId = deviceId,
                    content = "clipboard-content/$relative", contentHash = digest, perceptualHash = fingerprint,
                    summary = "图片 ${bitmap.width}×${bitmap.height}", sizeBytes = target.length(), width = bitmap.width, height = bitmap.height,
                    isSensitive = sensitive, createdAt = now, updatedAt = now, metaUpdatedAt = now,
                )
                val inline = if (target.length() <= 512 * 1024) target.readBytes() else null
                val source = sourceApp(sourcePackage)
                onCaptured(CapturedClipboardItem(entity, target, inline, uri, sourceApp = source?.first, sourceIconFile = source?.second,
                    quotaLeaseId = leaseId, reservedBytes = target.length()))
                stored = true
            } finally {
                temporary.delete()
                if (!stored) target.delete()
                if (leaseStarted) quotaLeases.release(leaseId)
            }
        } finally {
            bitmap.recycle()
        }
    }

    private fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input -> val buffer = ByteArray(128 * 1024); while (true) { val count = input.read(buffer); if (count < 0) break; digest.update(buffer, 0, count) } }
        return ProtocolCrypto.hex(digest.digest())
    }

    private fun sourceApp(packageName: String?): Pair<ClipboardAppEntity, File>? {
        val id = packageName?.takeIf(String::isNotBlank) ?: return null
        return runCatching {
            val info = context.packageManager.getApplicationInfo(id, 0)
            val name = context.packageManager.getApplicationLabel(info).toString().take(80).ifBlank { id }
            val drawable = context.packageManager.getApplicationIcon(info)
            val ownsSource = drawable !is BitmapDrawable
            val source = (drawable as? BitmapDrawable)?.bitmap ?: Bitmap.createBitmap(
                drawable.intrinsicWidth.coerceAtLeast(1), drawable.intrinsicHeight.coerceAtLeast(1), Bitmap.Config.ARGB_8888
            ).also { bitmap -> drawable.setBounds(0, 0, bitmap.width, bitmap.height); drawable.draw(Canvas(bitmap)) }
            val bitmap = if (source.width > 128 || source.height > 128) {
                val scale = minOf(128f / source.width, 128f / source.height)
                Bitmap.createScaledBitmap(source, (source.width * scale).toInt().coerceAtLeast(1), (source.height * scale).toInt().coerceAtLeast(1), true)
            } else source
            val bytes = ByteArrayOutputStream().use { output -> check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)); output.toByteArray() }
            if (bitmap !== source) bitmap.recycle()
            if (ownsSource) source.recycle()
            val hash = ProtocolCrypto.sha256Hex(bytes)
            val directory = File(context.filesDir, "app-icons").apply { mkdirs() }
            val target = File(directory, "$hash.png")
            if (!target.isFile) {
                val temporary = File(directory, ".$hash.tmp"); temporary.writeBytes(bytes)
                java.nio.file.Files.move(temporary.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            val now = ProtocolTime.now()
            ClipboardAppEntity(id, name, hash, "#2B8FF7", "#1B80F4", "android", now, now) to target
        }.getOrNull()
    }
}
