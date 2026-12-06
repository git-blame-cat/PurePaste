package com.purepaste.app.root

import android.content.Context
import android.util.Base64
import android.util.Log
import java.io.BufferedWriter
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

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

    private val appContext = context.applicationContext
    private val generation = AtomicInteger(0)
    private val writerLock = Any()

    @Volatile private var daemonWriter: BufferedWriter? = null
    @Volatile private var process: Process? = null
    @Volatile private var daemonPid: Int? = null
    @Volatile private var worker: Thread? = null
    @Volatile private var ready = false

    fun isReady(): Boolean = ready

    fun start() {
        if (worker?.isAlive == true) return
        setReady(false)
        val runId = generation.incrementAndGet()
        worker = thread(name = "purepaste-root-clipboard", isDaemon = true, start = true) {
            runLoop(runId)
        }
    }

    fun requestCapture() {
        synchronized(writerLock) {
            runCatching {
                daemonWriter?.apply {
                    write("CAPTURE")
                    newLine()
                    flush()
                }
            }
        }
    }

    fun stop() {
        generation.incrementAndGet()
        setReady(false)
        val currentProcess = process.also { process = null }
        val currentPid = daemonPid.also { daemonPid = null }
        worker?.interrupt()
        worker = null

        synchronized(writerLock) {
            runCatching { daemonWriter?.close() }
            daemonWriter = null
        }
        runCatching { currentProcess?.inputStream?.close() }
        currentProcess?.destroy()
        if (currentPid != null) {
            thread(name = "purepaste-root-clipboard-stop", isDaemon = true, start = true) {
                runCatching {
                    ProcessBuilder("su", "-c", "kill $currentPid").redirectErrorStream(true).start().waitFor()
                }
            }
        }
    }

    private fun setReady(value: Boolean) {
        if (ready != value) {
            ready = value
            onReadyChanged(value)
        }
    }

    private fun runLoop(runId: Int) {
        var failureCount = 0
        while (generation.get() == runId) {
            val ranCleanly = runDaemon(runId)
            if (generation.get() != runId) break
            if (ranCleanly) failureCount = 0
            val delayMs = RETRY_DELAYS_MS.getOrNull(failureCount++) ?: break
            Log.w(TAG, "root clipboard daemon retry in ${delayMs}ms")
            try {
                Thread.sleep(delayMs)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                break
            }
        }
        if (generation.get() == runId) {
            worker = null
        }
    }

    private fun runDaemon(runId: Int): Boolean {
        var readyAt = 0L
        try {
            val apkPath = appContext.applicationInfo.sourceDir
            val quotedApk = "'${apkPath.replace("'", "'\\''")}'"
            val command = "CLASSPATH=$quotedApk exec app_process -Xhidden-api-policy:disabled /system/bin $DAEMON_CLASS"
            val daemon = ProcessBuilder("su", "1000", "-c", command).redirectErrorStream(true).start()
            if (generation.get() != runId) {
                daemon.destroy()
                return false
            }
            process = daemon
            synchronized(writerLock) { daemonWriter = daemon.outputStream.bufferedWriter() }
            daemon.inputStream.bufferedReader().use { reader ->
                while (generation.get() == runId) {
                    val line = reader.readLine() ?: break
                    when {
                        line.startsWith("READY ") -> {
                            readyAt = System.nanoTime()
                            daemonPid = Regex("""(?:^|\s)pid=(\d+)(?:\s|$)""").find(line)?.groupValues?.get(1)?.toIntOrNull()
                            setReady(true)
                            Log.i(TAG, line)
                        }
                        line.startsWith("CLIPBOARD ") -> dispatchClipboard(line)
                        line.startsWith("CAPTURE_ERROR ") -> Log.w(TAG, line)
                        line.startsWith("ERROR ") -> Log.e(TAG, line)
                    }
                }
            }
            daemon.waitFor()
        } catch (error: Exception) {
            if (generation.get() == runId) {
                Log.w(TAG, "root clipboard daemon failed: ${error.message}")
            }
        } finally {
            if (generation.get() == runId) {
                setReady(false)
                process = null
                daemonPid = null
                synchronized(writerLock) { daemonWriter = null }
            }
        }
        return readyAt > 0L && System.nanoTime() - readyAt >= 30_000_000_000L
    }

    private fun dispatchClipboard(line: String) {
        val parts = line.split(' ', limit = 5)
        if (parts.size != 5) return
        val timestamp = parts[1].toLongOrNull() ?: 0L
        val sensitive = parts[2] == "1"
        runCatching {
            val sourcePackage = String(Base64.decode(parts[3], Base64.DEFAULT), StandardCharsets.UTF_8).ifBlank { null }
            val text = String(Base64.decode(parts[4], Base64.DEFAULT), StandardCharsets.UTF_8)
            if (text.isNotEmpty()) {
                onClipboard(text, timestamp, sensitive, sourcePackage)
            }
        }
    }
}
