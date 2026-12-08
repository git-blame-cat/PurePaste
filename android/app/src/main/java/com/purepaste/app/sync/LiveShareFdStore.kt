package com.purepaste.app.sync

import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.FileDescriptor
import java.util.concurrent.ConcurrentHashMap

/**
 * 在线局域网大文件分享的零拷贝内存句柄池（fd://<id>）：
 * - 当第三方 App 分享单文件且当前已有在线局域网对端时，直接持有只读 ParcelFileDescriptor 避免数 GB 闪存拷贝；
 * - 多路并发 LAN 传输通过 POSIX Os.pread 按 offset 无锁并发读取，互不干扰文件指针；
 * - 全部在线对端确认 complete、超时或进程停止时自动关闭释放内核 fd。
 */
object LiveShareFdStore {
    const val PREFIX = "fd://"

    private data class Entry(val pfd: ParcelFileDescriptor, val createdAtMs: Long)

    private val entries = ConcurrentHashMap<String, Entry>()

    fun isLivePath(path: String?): Boolean = path?.startsWith(PREFIX) == true

    fun register(id: String, pfd: ParcelFileDescriptor): String {
        entries.put(id, Entry(pfd, System.currentTimeMillis()))?.pfd?.let { old ->
            runCatching { old.close() }
        }
        return "$PREFIX$id"
    }

    fun get(localPath: String): ParcelFileDescriptor? {
        if (!localPath.startsWith(PREFIX)) return null
        return entries[localPath.removePrefix(PREFIX)]?.pfd
    }

    fun createdAtMs(localPath: String): Long? {
        if (!localPath.startsWith(PREFIX)) return null
        return entries[localPath.removePrefix(PREFIX)]?.createdAtMs
    }

    fun close(localPath: String) {
        if (!localPath.startsWith(PREFIX)) return
        entries.remove(localPath.removePrefix(PREFIX))?.pfd?.let { pfd ->
            runCatching { pfd.close() }
        }
    }

    fun closeAll() {
        val snapshot = entries.keys.toList()
        for (key in snapshot) {
            entries.remove(key)?.pfd?.let { pfd ->
                runCatching { pfd.close() }
            }
        }
    }

    /** 通过 POSIX pread 无锁按绝对偏移填满目标缓冲，支持 4 路并发读取同一只读 fd。 */
    fun readFullyPread(fd: FileDescriptor, dest: ByteArray, fileOffset: Long) {
        var done = 0
        while (done < dest.size) {
            val n = try {
                Os.pread(fd, dest, done, dest.size - done, fileOffset + done.toLong())
            } catch (err: ErrnoException) {
                if (err.errno == OsConstants.EINTR) continue
                throw ProtocolFailure("blob_source_read_failed")
            }
            if (n <= 0) throw ProtocolFailure("blob_source_eof")
            done += n
        }
    }
}
