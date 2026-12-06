package com.purepaste.app.root

import android.content.Context
import android.util.Log
import java.io.BufferedWriter
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/** 管理独立 Root app_process 全局 SPY InputMonitor。 */
class RootInputMonitor(
    context: Context,
    private val onReady: (Boolean) -> Unit,
    private val onSwipe: () -> Unit,
    private val onBackSwipe: (Long?) -> Unit,
    private val onHomeSwipe: (Long?) -> Unit,
) {
    companion object {
        private const val TAG = "PurePasteRootInput"
        private const val DAEMON_CLASS = "com.purepaste.app.root.RootInputMonitorDaemon"
    }

    private val appContext = context.applicationContext
    private val generation = AtomicInteger(0)
    private val writerLock = Any()

    @Volatile private var panelSessionId: Long? = null
    @Volatile private var daemonWriter: BufferedWriter? = null
    @Volatile private var process: Process? = null
    @Volatile private var daemonPid: Int? = null
    @Volatile private var worker: Thread? = null

    fun start(
        displayId: Int,
        displayWidth: Int,
        displayHeight: Int,
        leftSensorWidth: Int,
        leftSensorHeight: Int,
        rightSensorWidth: Int,
        rightSensorHeight: Int,
        systemGestureHeight: Int,
        swipeThreshold: Float,
        maxDurationMs: Long,
        panelTop: Int,
        backEdgeWidth: Int,
        backThreshold: Float,
    ) {
        stop()
        val runId = generation.incrementAndGet()
        worker = thread(name = "purepaste-root-input", isDaemon = true, start = true) {
            runDaemon(
                runId, displayId, displayWidth, displayHeight,
                leftSensorWidth, leftSensorHeight, rightSensorWidth, rightSensorHeight,
                systemGestureHeight, swipeThreshold, maxDurationMs, panelTop, backEdgeWidth, backThreshold,
            )
        }
    }

    fun setPanelSession(sessionId: Long?) {
        panelSessionId = sessionId
        sendPanelState()
    }

    fun stop() {
        generation.incrementAndGet()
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
            thread(name = "purepaste-root-input-stop", isDaemon = true, start = true) {
                runCatching {
                    ProcessBuilder("su", "-c", "kill $currentPid").redirectErrorStream(true).start().waitFor()
                }
            }
        }
    }

    private fun runDaemon(
        runId: Int, displayId: Int, displayWidth: Int, displayHeight: Int,
        leftSensorWidth: Int, leftSensorHeight: Int, rightSensorWidth: Int, rightSensorHeight: Int,
        systemGestureHeight: Int, swipeThreshold: Float, maxDurationMs: Long,
        panelTop: Int, backEdgeWidth: Int, backThreshold: Float,
    ) {
        try {
            val apkPath = appContext.applicationInfo.sourceDir
            val quotedApk = "'${apkPath.replace("'", "'\\''")}'"
            val command = buildString {
                append("CLASSPATH=").append(quotedApk)
                append(" exec app_process -Xhidden-api-policy:disabled /system/bin ").append(DAEMON_CLASS)
                append(" --owner-pid ").append(android.os.Process.myPid())
                append(" --display-id ").append(displayId)
                append(" --display-width ").append(displayWidth)
                append(" --display-height ").append(displayHeight)
                append(" --left-sensor-width ").append(leftSensorWidth)
                append(" --left-sensor-height ").append(leftSensorHeight)
                append(" --right-sensor-width ").append(rightSensorWidth)
                append(" --right-sensor-height ").append(rightSensorHeight)
                append(" --system-gesture-height ").append(systemGestureHeight)
                append(" --swipe-threshold ").append(swipeThreshold)
                append(" --max-duration-ms ").append(maxDurationMs)
                append(" --panel-top ").append(panelTop)
                append(" --back-edge-width ").append(backEdgeWidth)
                append(" --back-threshold ").append(backThreshold)
            }
            val daemon = ProcessBuilder("su", "-c", command).redirectErrorStream(true).start()
            if (generation.get() != runId) {
                daemon.destroy()
                return
            }
            process = daemon
            synchronized(writerLock) { daemonWriter = daemon.outputStream.bufferedWriter() }
            daemon.inputStream.bufferedReader().use { reader ->
                while (generation.get() == runId) {
                    val line = reader.readLine() ?: break
                    when {
                        line.startsWith("READY ") -> {
                            daemonPid = Regex("""(?:^|\s)pid=(\d+)(?:\s|$)""").find(line)?.groupValues?.get(1)?.toIntOrNull()
                            sendPanelState()
                            onReady(true)
                        }
                        line.startsWith("PILFERED ") -> onSwipe()
                        line.startsWith("PILFERED_BACK ") -> onBackSwipe(parseSession(line))
                        line.startsWith("DISMISS_HOME ") -> onHomeSwipe(parseSession(line))
                        line.startsWith("ERROR ") -> Log.e(TAG, line)
                    }
                }
            }
            daemon.waitFor()
            if (generation.get() == runId) onReady(false)
        } catch (error: Exception) {
            if (generation.get() == runId) {
                Log.w(TAG, "root input daemon failed: ${error.message}")
                onReady(false)
            }
        } finally {
            if (generation.get() == runId) {
                process = null
                daemonPid = null
                worker = null
                synchronized(writerLock) { daemonWriter = null }
            }
        }
    }

    private fun sendPanelState() {
        synchronized(writerLock) {
            runCatching {
                daemonWriter?.apply {
                    write("PANEL ${panelSessionId ?: 0L}")
                    newLine()
                    flush()
                }
            }
        }
    }

    private fun parseSession(line: String): Long? =
        Regex("""(?:^|\s)session=(\d+)(?:\s|$)""").find(line)?.groupValues?.get(1)?.toLongOrNull()?.takeIf { it > 0L }
}
