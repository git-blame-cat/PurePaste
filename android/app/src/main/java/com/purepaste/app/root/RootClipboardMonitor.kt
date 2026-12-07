package com.purepaste.app.root

import android.content.Context
import android.util.Base64
import android.util.Log
import java.nio.charset.StandardCharsets

/** 管理 Root 后台剪贴板监听守护进程；仅在进程意外退出时按 2/5/15/30/60/300s 退避重试。 */
class RootClipboardMonitor(
    context: Context,
    private val onReadyChanged: (Boolean) -> Unit = {},
    private val onClipboard: (text: String, timestamp: Long, sensitive: Boolean, sourcePackage: String?) -> Unit,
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

    fun requestCapture() = daemon.sendLine("CAPTURE")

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
        val parts = line.split(' ', limit = 5)
        if (parts.size != 5) return
        val timestamp = parts[1].toLongOrNull() ?: 0L
        val sensitive = parts[2] == "1"
        runCatching {
            val sourcePackage = String(Base64.decode(parts[3], Base64.DEFAULT), StandardCharsets.UTF_8).ifBlank { null }
            val text = String(Base64.decode(parts[4], Base64.DEFAULT), StandardCharsets.UTF_8)
            if (text.isNotEmpty()) onClipboard(text, timestamp, sensitive, sourcePackage)
        }
    }
}
