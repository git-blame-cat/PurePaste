package com.purepaste.app.sync

import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.File
import java.io.OutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream

object SafeZip {
    data class Limits(val maxEntries: Int = 100_000, val maxEntryBytes: Long = 16L * 1024 * 1024 * 1024, val maxTotalBytes: Long = 64L * 1024 * 1024 * 1024, val maxCompressionRatio: Long = 1_000)

    fun create(inputs: List<File>, root: File, destination: File, limits: Limits = Limits(), onArchiveBytes: (Long) -> Unit = {}) {
        require(inputs.size <= limits.maxEntries)
        val canonicalRoot = root.canonicalFile
        val temporary = File(destination.parentFile, ".${destination.name}.${System.nanoTime()}.tmp")
        var total = 0L
        try {
            val counted = object : OutputStream() {
                private val delegate = temporary.outputStream()
                private var written = 0L
                override fun write(value: Int) { onArchiveBytes(Math.addExact(written, 1)); delegate.write(value); written++ }
                override fun write(buffer: ByteArray, offset: Int, length: Int) {
                    val next = Math.addExact(written, length.toLong()); onArchiveBytes(next)
                    delegate.write(buffer, offset, length); written = next
                }
                override fun flush() = delegate.flush()
                override fun close() = delegate.close()
            }
            ZipOutputStream(BufferedOutputStream(counted)).use { zip ->
                inputs.flatMap { input -> if (input.isDirectory) input.walkTopDown().toList() else listOf(input) }
                    .distinctBy { it.canonicalPath }
                    .sortedBy { it.relativeTo(canonicalRoot).invariantSeparatorsPath }
                    .forEach { input ->
                    val canonical = input.canonicalFile
                    require(canonical.toPath().startsWith(canonicalRoot.toPath()) && !Files.isSymbolicLink(input.toPath()))
                    val name = validateName(canonical.relativeTo(canonicalRoot).invariantSeparatorsPath + if (canonical.isDirectory) "/" else "")
                    total += if (canonical.isFile) canonical.length() else 0
                    require(total <= limits.maxTotalBytes && canonical.length() <= limits.maxEntryBytes)
                    val entry = ZipEntry(name).apply {
                        if (canonical.isDirectory) {
                            method = ZipEntry.STORED
                            size = 0L
                            compressedSize = 0L
                            crc = 0L
                        }
                    }
                    zip.putNextEntry(entry)
                    if (canonical.isFile) canonical.inputStream().use { it.copyTo(zip, 128 * 1024) }
                    zip.closeEntry()
                }
            }
            Files.move(temporary.toPath(), destination.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally { temporary.delete() }
    }

    fun extract(archive: File, destination: File, limits: Limits = Limits()) {
        preflight(archive, limits)
        val staging = File(destination.parentFile, ".${destination.name}.${System.nanoTime()}.extract")
        staging.mkdirs()
        var entries = 0
        var total = 0L
        val seen = mutableSetOf<String>()
        try {
            ZipInputStream(BufferedInputStream(archive.inputStream())).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    require(++entries <= limits.maxEntries)
                    val name = validateName(entry.name)
                    require(seen.add(name)) { "duplicate_zip_entry" }
                    require(entry.size < 0 || entry.size <= limits.maxEntryBytes)
                    require(entry.compressedSize <= 0 || entry.size <= 0 || entry.size / maxOf(1, entry.compressedSize) <= limits.maxCompressionRatio)
                    val target = File(staging, name).canonicalFile
                    require(target.toPath().startsWith(staging.canonicalFile.toPath()))
                    if (entry.isDirectory) target.mkdirs() else {
                        target.parentFile?.mkdirs()
                        target.outputStream().use { output ->
                            val buffer = ByteArray(128 * 1024)
                            var itemBytes = 0L
                            while (true) {
                                val count = zip.read(buffer); if (count < 0) break
                                itemBytes += count; total += count
                                require(itemBytes <= limits.maxEntryBytes && total <= limits.maxTotalBytes)
                                output.write(buffer, 0, count)
                            }
                        }
                    }
                    zip.closeEntry()
                }
            }
            require(!destination.exists())
            check(staging.renameTo(destination)) { "zip_atomic_publish_failed" }
        } finally { if (staging.exists()) staging.deleteRecursively() }
    }

    /** ZipFile 读取中央目录，ZipInputStream 读取本地头；逐项交叉验证以覆盖 ZIP64 与头部矛盾。 */
    fun preflight(archive: File, limits: Limits = Limits()) {
        data class Central(val name: String, val size: Long, val compressed: Long, val crc: Long, val directory: Boolean)
        val central = ZipFile(archive).use { zip ->
            val entries = zip.entries().asSequence().toList()
            require(entries.size <= limits.maxEntries)
            var total = 0L
            entries.map { entry ->
                val name = validateName(entry.name)
                require(entry.size in 0..limits.maxEntryBytes && entry.compressedSize >= 0)
                total = Math.addExact(total, entry.size); require(total <= limits.maxTotalBytes)
                require(entry.size == 0L || entry.compressedSize == 0L || entry.size / maxOf(1, entry.compressedSize) <= limits.maxCompressionRatio)
                Central(name, entry.size, entry.compressedSize, entry.crc, entry.isDirectory)
            }
        }
        val local = mutableListOf<Central>()
        ZipInputStream(BufferedInputStream(archive.inputStream())).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val crc = CRC32(); var size = 0L; val buffer = ByteArray(128 * 1024)
                while (true) {
                    val count = zip.read(buffer); if (count < 0) break
                    size = Math.addExact(size, count.toLong()); require(size <= limits.maxEntryBytes)
                    crc.update(buffer, 0, count)
                }
                local += Central(validateName(entry.name), size, entry.compressedSize, crc.value, entry.isDirectory)
                zip.closeEntry()
            }
        }
        require(local.size == central.size)
        central.indices.forEach { index ->
            val expected = central[index]; val actual = local[index]
            require(actual.name == expected.name && actual.directory == expected.directory && actual.size == expected.size && actual.crc == expected.crc) { "zip_header_mismatch" }
            if (actual.compressed >= 0) require(actual.compressed == expected.compressed) { "zip64_size_mismatch" }
        }
    }

    private fun validateName(raw: String): String {
        require(raw.isNotBlank() && '\u0000' !in raw && !raw.startsWith('/') && !raw.startsWith('\\'))
        require(!Regex("^[A-Za-z]:").containsMatchIn(raw) && !raw.startsWith("//") && !raw.startsWith("\\\\"))
        val normalized = raw.replace('\\', '/').split('/').filter { it.isNotEmpty() && it != "." }
        require(normalized.none { it == ".." })
        return normalized.joinToString("/") + if (raw.endsWith('/')) "/" else ""
    }
}
