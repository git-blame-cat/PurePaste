package com.purepaste.app.root

import android.content.Context
import android.util.Log
import java.io.BufferedWriter
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/** 管理 `su ... app_process` Root 守护进程生命周期、stdin 写入、generation 隔离与安全停止的公共底座。 */
internal class RootDaemonProcess(
    private val context: Context,
    private val tag: String,
    private val threadName: String,
    private val suPrefix: List<String>,
    private val daemonClass: String,
    private val retryDelaysMs: LongArray? = null,
    private val onLine: (line: String) -> Unit,
    private val onProcessExit: () -> Unit = {},
) {
    private val appContext = context.applicationContext
    private val generation = AtomicInteger(0)
    private val writerLock = Any()

    @Volatile private var daemonWriter: BufferedWriter? = null
    @Volatile private var process: Process? = null
    @Volatile private var daemonPid: Int? = null
    @Volatile private var worker: Thread? = null

    fun isAlive(): Boolean = worker?.isAlive == true

    fun start(extraArgs: String = "", restartIfRunning: Boolean = false) {
        if (!restartIfRunning && worker?.isAlive == true) return
        if (restartIfRunning) stop()
        val runId = generation.incrementAndGet()
        worker = thread(name = threadName, isDaemon = true, start = true) {
            runLoop(runId, extraArgs)
        }
    }

    fun sendLine(command: String) {
        synchronized(writerLock) {
            runCatching {
                daemonWriter?.apply {
                    write(command)
                    newLine()
                    flush()
                }
            }
        }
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
            thread(name = "$threadName-stop", isDaemon = true, start = true) {
                runCatching {
                    ProcessBuilder("su", "-c", "kill $currentPid").redirectErrorStream(true).start().waitFor()
                }
            }
        }
    }

    private fun runLoop(runId: Int, extraArgs: String) {
        var failureCount = 0
        while (generation.get() == runId) {
            val ranCleanly = runOnce(runId, extraArgs)
            if (generation.get() != runId) break
            val delays = retryDelaysMs ?: break
            if (ranCleanly) failureCount = 0
            val delayMs = delays.getOrNull(failureCount++) ?: break
            Log.w(tag, "root daemon retry in ${delayMs}ms")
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

    private fun runOnce(runId: Int, extraArgs: String): Boolean {
        var readyAt = 0L
        try {
            val apkPath = appContext.applicationInfo.sourceDir
            val quotedApk = "'${apkPath.replace("'", "'\\''")}'"
            val command = buildString {
                append("CLASSPATH=").append(quotedApk)
                append(" exec app_process -Xhidden-api-policy:disabled /system/bin ").append(daemonClass)
                if (extraArgs.isNotEmpty()) append(' ').append(extraArgs)
            }
            val daemon = ProcessBuilder(suPrefix + command).redirectErrorStream(true).start()
            if (generation.get() != runId) {
                daemon.destroy()
                return false
            }
            process = daemon
            synchronized(writerLock) { daemonWriter = daemon.outputStream.bufferedWriter() }
            daemon.inputStream.bufferedReader().use { reader ->
                while (generation.get() == runId) {
                    val line = reader.readLine() ?: break
                    if (line.startsWith("READY ")) {
                        readyAt = System.nanoTime()
                        daemonPid = PID_REGEX.find(line)?.groupValues?.get(1)?.toIntOrNull()
                    }
                    onLine(line)
                }
            }
            daemon.waitFor()
        } catch (error: Exception) {
            if (generation.get() == runId) {
                Log.w(tag, "root daemon failed: ${error.message}")
            }
        } finally {
            if (generation.get() == runId) {
                process = null
                daemonPid = null
                synchronized(writerLock) { daemonWriter = null }
                onProcessExit()
            }
        }
        return readyAt > 0L && System.nanoTime() - readyAt >= 30_000_000_000L
    }

    companion object {
        private val PID_REGEX = Regex("""(?:^|\s)pid=(\d+)(?:\s|$)""")
    }
}
