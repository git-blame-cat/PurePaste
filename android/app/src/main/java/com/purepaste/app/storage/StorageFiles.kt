package com.purepaste.app.storage

import java.io.File

/** 托管文件/来源图标清理与图片魔数识别共用工具。 */
object StorageFiles {
    suspend fun cleanupItemFiles(
        filesRoot: File?,
        clipboardDao: ClipboardDao,
        syncKey: String,
        blobs: List<SyncItemBlobDetail>,
        extraImagePath: String? = null,
        thumbnailFile: String? = null,
        thumbnailRoot: File? = null,
    ) {
        for (b in blobs) {
            // 共享来源应用图标若仍被 clipboard_apps 引用则绝不删除
            if (b.role == "source_icon" && clipboardDao.countAppsUsingIcon(b.plaintextSha256) > 0) {
                continue
            }
            b.localPath?.let { cleanupManagedPath(filesRoot, it) }
        }
        // 同步清理 received/<syncKey> 整目录（覆盖 archive.zip + extracted/ 展开视图）
        filesRoot?.let { root ->
            runCatching {
                val receivedDir = File(root, "clipboard-content/received/$syncKey")
                if (receivedDir.exists()) receivedDir.deleteRecursively()
            }
        }
        extraImagePath?.let { cleanupManagedPath(filesRoot, it) }
        thumbnailFile?.let { thumbnailRoot?.resolve(it)?.delete() }
    }

    fun cleanupManagedPath(filesRoot: File?, path: String) {
        if (com.purepaste.app.sync.LiveShareFdStore.isLivePath(path)) {
            com.purepaste.app.sync.LiveShareFdStore.close(path)
            return
        }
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

    /** 按文件头魔数识别图片扩展名，避免 FileProvider 返回 application/octet-stream；未命中时可选回退文件名后缀。 */
    fun detectImageExtension(file: File, fileName: String? = null): String {
        val header = ByteArray(12)
        val read = runCatching { file.inputStream().use { it.read(header) } }.getOrDefault(0)
        if (read >= 8 && header[0] == 0x89.toByte() && header[1] == 0x50.toByte() && header[2] == 0x4E.toByte() && header[3] == 0x47.toByte()) return "png"
        if (read >= 3 && header[0] == 0xFF.toByte() && header[1] == 0xD8.toByte() && header[2] == 0xFF.toByte()) return "jpg"
        if (read >= 12 && header[0] == 0x52.toByte() && header[1] == 0x49.toByte() && header[2] == 0x46.toByte() && header[3] == 0x46.toByte() &&
            header[8] == 0x57.toByte() && header[9] == 0x45.toByte() && header[10] == 0x42.toByte() && header[11] == 0x50.toByte()
        ) return "webp"
        if (read >= 6 && header[0] == 0x47.toByte() && header[1] == 0x49.toByte() && header[2] == 0x46.toByte() && header[3] == 0x38.toByte()) return "gif"
        val fromName = fileName?.substringAfterLast('.', "")?.lowercase().orEmpty()
        return if (fromName in setOf("png", "jpg", "jpeg", "webp", "gif", "heic")) fromName else "png"
    }
}
