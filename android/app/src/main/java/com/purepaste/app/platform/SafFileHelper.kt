package com.purepaste.app.platform

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream

data class ResolvedFileEntry(
    val displayName: String,
    val relativePath: String,
    val sizeBytes: Long?,
    val localFile: File?,
    val zipEntryName: String?,
    val externalUri: Uri? = null,
)

/** Android SAF 另存导出、系统选择器打开与 FileProvider APK 直装（对齐 feature-parity.md §1.4）。 */
object SafFileHelper {
    const val APK_MIME = "application/vnd.android.package-archive"

    fun guessMimeType(name: String): String {
        val ext = name.substringAfterLast('.', "").lowercase()
        if (ext == "apk") return APK_MIME
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
    }

    fun isApkFile(name: String): Boolean = name.lowercase().endsWith(".apk")

    suspend fun listSnapshotEntries(snapshot: File?, fallbackNames: List<String>): List<ResolvedFileEntry> = withContext(Dispatchers.IO) {
        if (snapshot == null || !snapshot.exists()) {
            return@withContext fallbackNames.map { ResolvedFileEntry(it, it, null, null, null) }
        }
        if (snapshot.isFile && snapshot.name.lowercase().endsWith(".zip")) {
            val entries = runCatching {
                ZipFile(snapshot).use { zip ->
                    val list = mutableListOf<ResolvedFileEntry>()
                    val en = zip.entries()
                    while (en.hasMoreElements()) {
                        val item = en.nextElement()
                        if (item.isDirectory) continue
                        val clean = item.name.replace('\\', '/').trimStart('/')
                        if (clean.isEmpty() || clean.split('/').any { it == ".." }) continue
                        list += ResolvedFileEntry(
                            displayName = clean.substringAfterLast('/'),
                            relativePath = clean,
                            sizeBytes = item.size.takeIf { it >= 0L },
                            localFile = null,
                            zipEntryName = item.name,
                        )
                    }
                    list
                }
            }.getOrNull()
            if (!entries.isNullOrEmpty()) return@withContext entries
        }
        if (snapshot.isDirectory) {
            val files = snapshot.walkTopDown().filter(File::isFile).take(500).map { f ->
                val rel = f.relativeTo(snapshot).invariantSeparatorsPath
                ResolvedFileEntry(
                    displayName = f.name,
                    relativePath = rel,
                    sizeBytes = f.length(),
                    localFile = f,
                    zipEntryName = null,
                )
            }.toList()
            if (files.isNotEmpty()) return@withContext files
        }
        val singleName = fallbackNames.firstOrNull()?.takeIf(String::isNotBlank) ?: snapshot.name
        listOf(ResolvedFileEntry(singleName, singleName, snapshot.length().takeIf { snapshot.isFile }, snapshot.takeIf(File::isFile), null))
    }

    suspend fun extractZipEntryToCache(context: Context, zipFile: File, entryName: String): File? = withContext(Dispatchers.IO) {
        if (!zipFile.isFile) return@withContext null
        runCatching {
            val cleanName = entryName.replace('\\', '/').substringAfterLast('/').replace(Regex("[\\x00/\\\\]"), "_").ifBlank { "file" }
            val outDir = File(context.cacheDir, "opened-files").apply { mkdirs() }
            val target = File(outDir, "${zipFile.name.hashCode().toUInt()}-$cleanName")
            ZipFile(zipFile).use { zip ->
                val entry = zip.getEntry(entryName) ?: return@use null
                zip.getInputStream(entry).use { input ->
                    FileOutputStream(target).use { output -> input.copyTo(output) }
                }
                target
            }
        }.getOrNull()
    }

    /** 打开本地文件：APK 直接唤起系统安装器，普通文件唤起系统选择器。 */
    fun openLocalFile(context: Context, file: File, displayName: String = file.name): Pair<Boolean, String> {
        if (!file.isFile) return false to "文件不存在或尚未下载"
        return runCatching {
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
            val isApk = isApkFile(displayName) || isApkFile(file.name)
            val mime = if (isApk) APK_MIME else guessMimeType(displayName)
            val baseIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (isApk) {
                context.startActivity(baseIntent)
                true to "正在唤起系统安装器…"
            } else {
                val chooser = Intent.createChooser(baseIntent, "打开文件").apply {
                    if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(chooser)
                true to "已打开"
            }
        }.getOrElse { err ->
            if (err is ActivityNotFoundException) false to "系统未找到可打开此文件的应用"
            else false to "打开失败：${err.message.orEmpty()}"
        }
    }

    /** 调用系统分享面板转发纯文本给其他应用。 */
    fun shareText(context: Context, text: String): Pair<Boolean, String> {
        if (text.isEmpty()) return false to "文本内容为空"
        return runCatching {
            val sendIntent = Intent(Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(Intent.EXTRA_TEXT, text)
            }
            val chooser = Intent.createChooser(sendIntent, "分享内容").apply {
                if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true to "已唤起系统分享"
        }.getOrElse { err ->
            false to "分享失败：${err.message.orEmpty()}"
        }
    }

    /** 将待分享文件按真实展示名暂存至 FileProvider 可访问的 cache 目录，确保微信等应用显示正确文件名。 */
    private fun stageForShare(context: Context, source: File, displayName: String, batchDir: File): File {
        val safeName = displayName.replace('\\', '/').substringAfterLast('/')
            .replace(Regex("[\\x00/\\\\]"), "_").ifBlank { source.name.ifBlank { "file" } }
        val inAppStorage = runCatching {
            val cPath = source.canonicalPath
            cPath.startsWith(context.filesDir.canonicalPath) || cPath.startsWith(context.cacheDir.canonicalPath)
        }.getOrDefault(false)
        if (inAppStorage && source.name == safeName) return source
        batchDir.mkdirs()
        var target = File(batchDir, safeName)
        var idx = 1
        val base = safeName.substringBeforeLast('.', safeName)
        val ext = safeName.substringAfterLast('.', "")
        while (target.exists()) {
            val renamed = if (ext.isNotEmpty() && safeName.contains('.')) "${base}_$idx.$ext" else "${base}_$idx"
            target = File(batchDir, renamed)
            idx++
        }
        source.inputStream().use { input -> FileOutputStream(target).use { output -> input.copyTo(output) } }
        return target
    }

    /** 调用系统分享面板转发单个本地图片或文件。 */
    suspend fun shareLocalFile(context: Context, file: File, displayName: String = file.name): Pair<Boolean, String> {
        if (!file.isFile) return false to "文件不存在或尚未下载"
        val staged = withContext(Dispatchers.IO) {
            runCatching {
                val root = File(context.cacheDir, "shared-files").apply { mkdirs() }
                // 清理 6 小时前的旧分享临时目录
                val cutoff = System.currentTimeMillis() - 6L * 3600_000L
                root.listFiles()?.forEach { child -> if (child.lastModified() < cutoff) child.deleteRecursively() }
                stageForShare(context, file, displayName, File(root, "${System.currentTimeMillis()}"))
            }.getOrNull()
        } ?: return false to "准备分享文件失败"
        return runCatching {
            val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", staged)
            val mime = guessMimeType(displayName)
            val sendIntent = Intent(Intent.ACTION_SEND).apply {
                type = mime
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newRawUri(displayName, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(sendIntent, "分享文件").apply {
                if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true to "已唤起系统分享"
        }.getOrElse { err ->
            false to "分享失败：${err.message.orEmpty()}"
        }
    }

    /** 调用系统分享面板转发多文件/目录或 ZIP 归档（小体积多文件自动解出逐个转发，超限时直接转发 ZIP）。 */
    suspend fun shareZipOrDirectory(context: Context, source: File, fallbackName: String = source.name): Pair<Boolean, String> {
        if (!source.exists()) return false to "文件不存在或尚未下载"
        if (source.isFile && !source.name.lowercase().endsWith(".zip")) {
            return shareLocalFile(context, source, fallbackName)
        }
        val prepared: List<Pair<File, String>> = withContext(Dispatchers.IO) {
            runCatching {
                val root = File(context.cacheDir, "shared-files").apply { mkdirs() }
                val batchDir = File(root, "${System.currentTimeMillis()}").apply { mkdirs() }
                val out = mutableListOf<Pair<File, String>>()
                var totalBytes = 0L
                val maxFiles = 20
                val maxBytes = 100L * 1024L * 1024L
                if (source.isDirectory) {
                    val files = source.walkTopDown().filter(File::isFile).toList()
                    if (files.size in 1..maxFiles && files.sumOf { it.length() } <= maxBytes) {
                        for (f in files) {
                            val staged = stageForShare(context, f, f.name, batchDir)
                            out += staged to f.name
                        }
                    }
                } else {
                    ZipFile(source).use { zip ->
                        val entries = zip.entries().asSequence().filter { !it.isDirectory && !it.name.contains("..") }.toList()
                        if (entries.size in 1..maxFiles) {
                            var overflow = false
                            for (e in entries) {
                                val clean = e.name.replace('\\', '/').substringAfterLast('/').ifBlank { "file" }
                                val target = File(batchDir, "${out.size}-$clean")
                                zip.getInputStream(e).use { input ->
                                    FileOutputStream(target).use { output ->
                                        val buf = ByteArray(16 * 1024)
                                        while (true) {
                                            val n = input.read(buf)
                                            if (n <= 0) break
                                            totalBytes += n
                                            if (totalBytes > maxBytes) { overflow = true; break }
                                            output.write(buf, 0, n)
                                        }
                                    }
                                }
                                if (overflow) { out.clear(); break }
                                val finalFile = stageForShare(context, target, clean, File(batchDir, "named"))
                                out += finalFile to clean
                            }
                        }
                    }
                }
                out
            }.getOrDefault(emptyList())
        }
        if (prepared.isEmpty()) {
            return if (source.isFile) shareLocalFile(context, source, fallbackName)
            else false to "文件夹为空或体积过大，请使用「批量导出」"
        }
        if (prepared.size == 1) {
            return shareLocalFile(context, prepared.first().first, prepared.first().second)
        }
        return runCatching {
            val uris = ArrayList<Uri>(prepared.size)
            var clip: ClipData? = null
            var allImages = true
            for ((f, name) in prepared) {
                val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f)
                uris.add(uri)
                if (!guessMimeType(name).startsWith("image/")) allImages = false
                if (clip == null) clip = ClipData.newRawUri(name, uri) else clip.addItem(ClipData.Item(uri))
            }
            val sendIntent = Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                type = if (allImages) "image/*" else "*/*"
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(sendIntent, "分享 ${prepared.size} 个文件").apply {
                if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true to "已唤起系统分享"
        }.getOrElse { err ->
            false to "分享失败：${err.message.orEmpty()}"
        }
    }

    /** 校验已保存的 SAF 外置文件或目录树 URI 是否仍存在且可读（用于检测用户手动删除并自动降级为可重下态）。 */
    fun isExternalUriReadable(context: Context, uri: Uri, isTree: Boolean): Boolean = runCatching {
        val resolver = context.contentResolver
        if (isTree) {
            val docId = DocumentsContract.getTreeDocumentId(uri)
            val docUri = DocumentsContract.buildDocumentUriUsingTree(uri, docId)
            resolver.query(docUri, arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID), null, null, null)?.use { c ->
                c.moveToFirst()
            } ?: false
        } else {
            resolver.openAssetFileDescriptor(uri, "r")?.use { true } ?: false
        }
    }.getOrDefault(false)

    /** 列出 SAF 外部目录树下已导出的文件列表（最多 200 项，供详情抽屉与系统分享复用）。 */
    fun listExternalTreeFiles(context: Context, treeUri: Uri, limit: Int = 200): List<Triple<Uri, String, Long?>> = runCatching {
        val resolver = context.contentResolver
        val out = mutableListOf<Triple<Uri, String, Long?>>()
        val queue = ArrayDeque<String>()
        queue.add(DocumentsContract.getTreeDocumentId(treeUri))
        val cols = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
        )
        while (queue.isNotEmpty() && out.size < limit) {
            val parentId = queue.removeFirst()
            val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
            resolver.query(childrenUri, cols, null, null, null)?.use { c ->
                while (c.moveToNext() && out.size < limit) {
                    val docId = c.getString(0) ?: continue
                    val name = c.getString(1) ?: docId
                    val mime = c.getString(2) ?: ""
                    val size = if (!c.isNull(3)) c.getLong(3) else null
                    if (mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                        queue.add(docId)
                    } else {
                        val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                        out.add(Triple(docUri, name, size))
                    }
                }
            }
        }
        out
    }.getOrDefault(emptyList())

    /** 直接打开已保存到外部存储的 SAF 文件或目录（APK 直唤安装器，目录唤起系统文件管理器）。 */
    fun openExternalUri(context: Context, uri: Uri, displayName: String, isTree: Boolean): Pair<Boolean, String> {
        if (!isExternalUriReadable(context, uri, isTree)) return false to "外置文件已被移动或删除"
        return runCatching {
            if (isTree) {
                val docUri = DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
                val intent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(docUri, DocumentsContract.Document.MIME_TYPE_DIR)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(intent)
                true to "已打开保存目录"
            } else {
                val isApk = isApkFile(displayName)
                val mime = if (isApk) APK_MIME else guessMimeType(displayName)
                val baseIntent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, mime)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                if (isApk) {
                    context.startActivity(baseIntent)
                    true to "正在唤起系统安装器…"
                } else {
                    val chooser = Intent.createChooser(baseIntent, "打开文件").apply {
                        if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    context.startActivity(chooser)
                    true to "已打开"
                }
            }
        }.getOrElse { err ->
            if (err is ActivityNotFoundException) false to "系统未找到可打开此文件的应用"
            else false to "打开失败：${err.message.orEmpty()}"
        }
    }

    /** 零拷贝直接通过外部 SAF URI 唤起系统分享面板（单文件或目录树多文件）。 */
    suspend fun shareExternalUri(context: Context, uri: Uri, displayName: String, isTree: Boolean): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        if (!isExternalUriReadable(context, uri, isTree)) return@withContext false to "外置文件已被移动或删除"
        if (!isTree) {
            return@withContext runCatching {
                val mime = guessMimeType(displayName)
                val sendIntent = Intent(Intent.ACTION_SEND).apply {
                    type = mime
                    putExtra(Intent.EXTRA_STREAM, uri)
                    clipData = ClipData.newRawUri(displayName, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                val chooser = Intent.createChooser(sendIntent, "分享文件").apply {
                    if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(chooser)
                true to "已唤起系统分享"
            }.getOrElse { err -> false to "分享失败：${err.message.orEmpty()}" }
        }
        val files = listExternalTreeFiles(context, uri, limit = 20)
        if (files.isEmpty()) return@withContext false to "外部目录为空"
        if (files.size == 1) {
            val (singleUri, singleName, _) = files.first()
            return@withContext shareExternalUri(context, singleUri, singleName, isTree = false)
        }
        runCatching {
            val uris = ArrayList<Uri>(files.size)
            var clip: ClipData? = null
            var allImages = true
            for ((docUri, name, _) in files) {
                uris.add(docUri)
                if (!guessMimeType(name).startsWith("image/")) allImages = false
                if (clip == null) clip = ClipData.newRawUri(name, docUri) else clip.addItem(ClipData.Item(docUri))
            }
            val sendIntent = Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                type = if (allImages) "image/*" else "*/*"
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = Intent.createChooser(sendIntent, "分享 ${files.size} 个文件").apply {
                if (context !is android.app.Activity) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true to "已唤起系统分享"
        }.getOrElse { err -> false to "分享失败：${err.message.orEmpty()}" }
    }

    /** 将本地文件/图片拷贝到用户选择的 SAF 文档 URI。 */
    suspend fun exportFileToUri(context: Context, source: File, targetUri: Uri): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        if (!source.isFile) return@withContext false to "源文件不存在"
        runCatching {
            FileInputStream(source).use { input ->
                context.contentResolver.openOutputStream(targetUri, "w")?.use { output ->
                    input.copyTo(output)
                } ?: error("无法打开目标写入流")
            }
            true to "已另存文件"
        }.getOrElse { false to "另存失败：${it.message.orEmpty()}" }
    }

    /** 将多文件/目录 ZIP 归档（或已解压目录）原子导出到用户选择的 SAF 目录树，失败时回滚清理。 */
    suspend fun exportZipToTree(context: Context, zipFile: File, treeUri: Uri): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        if (zipFile.isDirectory) return@withContext exportDirectoryToTree(context, zipFile, treeUri)
        if (!zipFile.isFile) return@withContext false to "归档文件或目录不存在"
        val created = mutableListOf<Uri>()
        runCatching {
            val resolver = context.contentResolver
            val rootDoc = DocumentsContract.buildDocumentUriUsingTree(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
            val dirs = mutableMapOf("" to rootDoc)
            fun ensureDir(relDir: String): Uri {
                if (relDir.isEmpty()) return rootDoc
                dirs[relDir]?.let { return it }
                val parentPath = relDir.substringBeforeLast('/', "")
                val name = relDir.substringAfterLast('/')
                val parentUri = ensureDir(parentPath)
                val dirUri = DocumentsContract.createDocument(resolver, parentUri, DocumentsContract.Document.MIME_TYPE_DIR, name)
                    ?: error("无法创建目录 $name")
                dirs[relDir] = dirUri
                created.add(dirUri)
                return dirUri
            }
            ZipInputStream(FileInputStream(zipFile)).use { zis ->
                while (true) {
                    val entry = zis.nextEntry ?: break
                    val clean = entry.name.replace('\\', '/').trimStart('/')
                    if (clean.isEmpty() || clean.split('/').any { it == ".." }) continue
                    if (entry.isDirectory) {
                        ensureDir(clean.trimEnd('/'))
                    } else {
                        val parent = clean.substringBeforeLast('/', "")
                        val name = clean.substringAfterLast('/')
                        val parentUri = ensureDir(parent)
                        val docUri = DocumentsContract.createDocument(resolver, parentUri, guessMimeType(name), name)
                            ?: error("无法创建文件 $name")
                        created.add(docUri)
                        resolver.openOutputStream(docUri, "w")?.use { out -> zis.copyTo(out) }
                            ?: error("无法写入文件 $name")
                    }
                    zis.closeEntry()
                }
            }
            true to "已批量导出到所选文件夹"
        }.getOrElse { err ->
            created.asReversed().forEach { uri -> runCatching { DocumentsContract.deleteDocument(context.contentResolver, uri) } }
            false to "批量导出失败：${err.message.orEmpty()}"
        }
    }

    /** 将已解压的本地目录树复制到用户选择的 SAF 目录，失败时回滚。 */
    suspend fun exportDirectoryToTree(context: Context, directory: File, treeUri: Uri): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        if (!directory.isDirectory) return@withContext false to "目录不存在"
        val created = mutableListOf<Uri>()
        runCatching {
            val resolver = context.contentResolver
            val rootDoc = DocumentsContract.buildDocumentUriUsingTree(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
            val dirs = mutableMapOf("" to rootDoc)
            fun ensureDir(relDir: String): Uri {
                if (relDir.isEmpty()) return rootDoc
                dirs[relDir]?.let { return it }
                val parentPath = relDir.substringBeforeLast('/', "")
                val name = relDir.substringAfterLast('/')
                val dirUri = DocumentsContract.createDocument(resolver, ensureDir(parentPath), DocumentsContract.Document.MIME_TYPE_DIR, name)
                    ?: error("无法创建目录 $name")
                dirs[relDir] = dirUri
                created.add(dirUri)
                return dirUri
            }
            directory.walkTopDown().forEach { entry ->
                val rel = entry.relativeTo(directory).invariantSeparatorsPath
                if (rel.isEmpty()) return@forEach
                if (entry.isDirectory) {
                    ensureDir(rel)
                } else {
                    val parent = rel.substringBeforeLast('/', "")
                    val docUri = DocumentsContract.createDocument(resolver, ensureDir(parent), guessMimeType(entry.name), entry.name)
                        ?: error("无法创建文件 ${entry.name}")
                    created.add(docUri)
                    FileInputStream(entry).use { input ->
                        resolver.openOutputStream(docUri, "w")?.use { out -> input.copyTo(out) }
                            ?: error("无法写入文件 ${entry.name}")
                    }
                }
            }
            true to "已批量导出到所选文件夹"
        }.getOrElse { err ->
            created.asReversed().forEach { uri -> runCatching { DocumentsContract.deleteDocument(context.contentResolver, uri) } }
            false to "批量导出失败：${err.message.orEmpty()}"
        }
    }
}
