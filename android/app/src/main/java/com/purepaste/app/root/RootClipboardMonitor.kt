package com.purepaste.app.root

import android.content.Context
import android.util.Base64
import android.util.Log
import java.nio.charset.StandardCharsets

data class RootClipboardEvent(
    val text: String,
    val html: String?,
    val isRtf: Boolean,
    val timestamp: Long,
    val sensitive: Boolean,
    val sourcePackage: String?,
)

/** 管理 Root 后台剪贴板监听守护进程；仅在进程意外退出时按 2/5/15/30/60/300s 退避重试。 */
class RootClipboardMonitor(
    context: Context,
    private val onReadyChanged: (Boolean) -> Unit = {},
    private val onClipboard: (RootClipboardEvent) -> Unit,
) {
    companion object {
        private const val TAG = "PurePasteRootClipboard"
        private const val DAEMON_CLASS = "com.purepaste.app.root.RootClipboardMonitorDaemon"
        private val RETRY_DELAYS_MS = longArrayOf(2_000L, 5_000L, 15_000L, 30_000L, 60_000L, 300_000L)
    }

    @Volatile private var ready = false

    private val daemon = RootDaemonProcess(
        context = context,
        tag = TAG,
        threadName = "purepaste-root-clipboard",
        suPrefix = listOf("su", "1000", "-c"),
        daemonClass = DAEMON_CLASS,
        retryDelaysMs = RETRY_DELAYS_MS,
        onLine = ::handleLine,
        onProcessExit = { setReady(false) },
    )

    fun isReady(): Boolean = ready

    fun start() {
        if (daemon.isAlive()) return
        setReady(false)
        daemon.start()
    }

    fun stop() {
        setReady(false)
        daemon.stop()
    }

    private fun setReady(value: Boolean) {
        if (ready != value) {
            ready = value
            onReadyChanged(value)
        }
    }

    private fun handleLine(line: String) {
        when {
            line.startsWith("READY ") -> {
                setReady(true)
                Log.i(TAG, line)
            }
            line.startsWith("CLIPBOARD ") -> dispatchClipboard(line)
            line.startsWith("CAPTURE_ERROR ") -> Log.w(TAG, line)
            line.startsWith("ERROR ") -> Log.e(TAG, line)
        }
    }

    private fun dispatchClipboard(line: String) {
        val parts = line.split(' ', limit = 7)
        if (parts.size != 7) return
        val timestamp = parts[1].toLongOrNull() ?: 0L
        val sensitive = parts[2] == "1"
        val isRtf = parts[3] == "1"
        runCatching {
            val sourcePackage = decodeBase64(parts[4]).ifBlank { null }
            val html = decodeBase64(parts[5]).takeIf(String::isNotBlank)
            val text = decodeBase64(parts[6])
            if (text.isNotEmpty() || html != null) {
                onClipboard(RootClipboardEvent(text, html, isRtf, timestamp, sensitive, sourcePackage))
            }
        }
    }

    private fun decodeBase64(raw: String): String =
        if (raw.isEmpty()) "" else String(Base64.decode(raw, Base64.DEFAULT), StandardCharsets.UTF_8)
}
