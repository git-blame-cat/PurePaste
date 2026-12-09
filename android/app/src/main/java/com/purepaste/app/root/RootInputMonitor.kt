package com.purepaste.app.root

import android.content.Context
import android.os.Process
import android.util.Log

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
        private val SESSION_REGEX = Regex("""(?:^|\s)session=(\d+)(?:\s|$)""")
    }

    @Volatile private var panelSessionId: Long? = null

    private val daemon = RootDaemonProcess(
        context = context,
        tag = TAG,
        threadName = "purepaste-root-input",
        suPrefix = listOf("su", "-c"),
        daemonClass = DAEMON_CLASS,
        retryDelaysMs = null,
        onLine = ::handleLine,
        onProcessExit = { onReady(false) },
    )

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
        val args = listOf(
            "--owner-pid ${Process.myPid()}",
            "--display-id $displayId",
            "--display-width $displayWidth",
            "--display-height $displayHeight",
            "--left-sensor-width $leftSensorWidth",
            "--left-sensor-height $leftSensorHeight",
            "--right-sensor-width $rightSensorWidth",
            "--right-sensor-height $rightSensorHeight",
            "--system-gesture-height $systemGestureHeight",
            "--swipe-threshold $swipeThreshold",
            "--max-duration-ms $maxDurationMs",
            "--panel-top $panelTop",
            "--back-edge-width $backEdgeWidth",
            "--back-threshold $backThreshold",
        ).joinToString(" ")
        daemon.start(extraArgs = args, restartIfRunning = true)
    }

    fun setPanelSession(sessionId: Long?) {
        panelSessionId = sessionId
        sendPanelState()
    }

    fun isAlive(): Boolean = daemon.isAlive()

    fun stop() = daemon.stop()

    private fun handleLine(line: String) {
        when {
            line.startsWith("READY ") -> {
                sendPanelState()
                onReady(true)
            }
            line.startsWith("PILFERED ") -> onSwipe()
            line.startsWith("PILFERED_BACK ") -> onBackSwipe(parseSession(line))
            line.startsWith("DISMISS_HOME ") -> onHomeSwipe(parseSession(line))
            line.startsWith("ERROR ") -> Log.e(TAG, line)
        }
    }

    private fun sendPanelState() = daemon.sendLine("PANEL ${panelSessionId ?: 0L}")

    private fun parseSession(line: String): Long? =
        SESSION_REGEX.find(line)?.groupValues?.get(1)?.toLongOrNull()?.takeIf { it > 0L }
}
