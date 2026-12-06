package com.purepaste.app.platform

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Environment
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.purepaste.app.PurePasteApplication
import com.purepaste.app.service.PurePasteAccessibilityService
import com.purepaste.app.service.PurePasteKeepAliveService
import com.purepaste.app.service.PurePasteOverlayService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

enum class AndroidRunMode(val value: String, val title: String) {
    FULL("full", "完整模式（Root）"),
    BASIC("basic", "基础模式（免 Root）");

    companion object {
        fun from(raw: String?): AndroidRunMode = if (raw == "full" || raw == "root") FULL else BASIC
    }
}

enum class RootAuthStatus(val label: String) {
    UNKNOWN("未检测"),
    AUTHORIZED("已授权"),
    UNAVAILABLE("未取得 Root"),
}

data class AndroidPermissionSnapshot(
    val mode: AndroidRunMode = AndroidRunMode.BASIC,
    val modeSelected: Boolean = false,
    val rootStatus: RootAuthStatus = RootAuthStatus.UNKNOWN,
    val overlayGranted: Boolean = false,
    val notificationGranted: Boolean = false,
    val batteryIgnored: Boolean = false,
    val storageGranted: Boolean = false,
    val installPackagesGranted: Boolean = false,
    val accessibilityEnabled: Boolean = false,
    val clipboardMonitorRunning: Boolean = false,
    val gestureMonitorRunning: Boolean = false,
    val foregroundCaptureRunning: Boolean = false,
) {
    val rootAuthorized: Boolean get() = rootStatus == RootAuthStatus.AUTHORIZED
    val fullModeReady: Boolean get() = modeSelected && mode == AndroidRunMode.FULL && overlayGranted && clipboardMonitorRunning
}

/** 统一管理 Android 完整/基础双模式、Root 授权与全部系统权限的实时认证状态。 */
object AndroidModeManager {
    private const val TAG = "PurePasteMode"

    @Volatile private var rootStatus: RootAuthStatus = RootAuthStatus.UNKNOWN
    @Volatile private var rootClipboardReady: Boolean = false
    @Volatile private var foregroundCaptureReady: Boolean = false
    @Volatile private var modeChangedListener: ((AndroidRunMode) -> Unit)? = null

    private val snapshotMutable = MutableStateFlow(AndroidPermissionSnapshot())
    val snapshot = snapshotMutable.asStateFlow()

    fun setModeChangedListener(listener: (AndroidRunMode) -> Unit) {
        modeChangedListener = listener
    }

    fun updateRuntimeFlags(context: Context, rootClipboard: Boolean? = null, foregroundCapture: Boolean? = null) {
        rootClipboard?.let {
            rootClipboardReady = it
            if (it) rootStatus = RootAuthStatus.AUTHORIZED
        }
        foregroundCapture?.let { foregroundCaptureReady = it }
        refreshStatus(context)
    }

    fun currentMode(context: Context): AndroidRunMode {
        val prefs = PurePastePreferences.get(context)
        return AndroidRunMode.from(prefs.string(PurePastePreferences.ANDROID_MODE, "basic"))
    }

    fun isModeSelected(context: Context): Boolean =
        PurePastePreferences.get(context).boolean(PurePastePreferences.ANDROID_MODE_SELECTED, false)

    /** 实时重新认证全部系统权限状态（严禁在此自动执行 su）。 */
    fun refreshStatus(context: Context): AndroidPermissionSnapshot {
        val app = context.applicationContext
        val prefs = PurePastePreferences.get(app)
        val mode = AndroidRunMode.from(prefs.string(PurePastePreferences.ANDROID_MODE, "basic"))
        val modeSelected = prefs.boolean(PurePastePreferences.ANDROID_MODE_SELECTED, mode == AndroidRunMode.FULL)
        val overlayGranted = Settings.canDrawOverlays(app)
        val notificationGranted = ContextCompat.checkSelfPermission(app, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        val batteryIgnored = app.getSystemService(PowerManager::class.java)?.isIgnoringBatteryOptimizations(app.packageName) == true
        val storageGranted = Environment.isExternalStorageManager()
        val installGranted = app.packageManager.canRequestPackageInstalls()
        val accessibilityEnabled = isAccessibilityServiceEnabled(app)
        val gestureRunning = PurePasteOverlayService.isGestureMonitorReady()
        if (rootClipboardReady || gestureRunning) {
            rootStatus = RootAuthStatus.AUTHORIZED
        }
        val next = AndroidPermissionSnapshot(
            mode = mode,
            modeSelected = modeSelected,
            rootStatus = rootStatus,
            overlayGranted = overlayGranted,
            notificationGranted = notificationGranted,
            batteryIgnored = batteryIgnored,
            storageGranted = storageGranted,
            installPackagesGranted = installGranted,
            accessibilityEnabled = accessibilityEnabled,
            clipboardMonitorRunning = rootClipboardReady,
            gestureMonitorRunning = gestureRunning,
            foregroundCaptureRunning = foregroundCaptureReady,
        )
        snapshotMutable.value = next
        return next
    }

    /** 仅在用户主动点击「授权 Root」或启用完整模式时执行 su -c id 认证。 */
    suspend fun authorizeRoot(context: Context): Pair<Boolean, String> = withContext(Dispatchers.IO) {
        val authorized = checkRootSync()
        refreshStatus(context)
        if (authorized) true to "Root 授权已就绪"
        else false to "未取得 Root 授权（请确认 Magisk / KernelSU / APatch 已放行 PurePaste）"
    }

    fun checkRootSync(): Boolean {
        val ok = runCatching {
            val proc = ProcessBuilder("su", "-c", "id").redirectErrorStream(true).start()
            if (!proc.waitFor(3, TimeUnit.SECONDS)) {
                proc.destroy()
                false
            } else {
                proc.inputStream.bufferedReader().use { it.readText().contains("uid=0") } && proc.exitValue() == 0
            }
        }.getOrDefault(false)
        rootStatus = if (ok) RootAuthStatus.AUTHORIZED else RootAuthStatus.UNAVAILABLE
        return ok
    }

    /** 在完整模式（Root）与基础模式（免 Root）之间切换，立即生效并刷新服务状态。 */
    suspend fun selectMode(context: Context, mode: AndroidRunMode): Pair<Boolean, String> {
        val app = context.applicationContext
        val prefs = PurePastePreferences.get(app)
        if (mode == AndroidRunMode.FULL) {
            if (rootStatus != RootAuthStatus.AUTHORIZED) {
                val (ok, msg) = authorizeRoot(app)
                if (!ok) return false to msg
            }
            if (!Settings.canDrawOverlays(app)) {
                refreshStatus(app)
                return false to "完整模式需要先授予悬浮窗权限"
            }
            prefs.putBoolean(PurePastePreferences.OVERLAY_GESTURE, true)
        } else {
            prefs.putBoolean(PurePastePreferences.OVERLAY_GESTURE, false)
        }
        prefs.putString(PurePastePreferences.ANDROID_MODE, mode.value)
        prefs.putBoolean(PurePastePreferences.ANDROID_MODE_SELECTED, true)
        modeChangedListener?.invoke(mode)
        reconcileBackgroundServices(app)
        refreshStatus(app)
        return true to if (mode == AndroidRunMode.FULL) "已切换至完整模式（Root 后台监听 + 手势唤起）" else "已切换至基础模式（免 Root 前台采集）"
    }

    /** 统一协调单前台服务保活：开启悬浮手势时仅由 PurePasteOverlayService 保活并停掉冗余 KeepAliveService；未开悬浮手势时才回退到 KeepAliveService。 */
    fun reconcileBackgroundServices(context: Context) {
        val app = context.applicationContext
        val prefs = PurePastePreferences.get(app)
        val keepAlive = prefs.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true)
        val overlayActive = prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false) && Settings.canDrawOverlays(app)
        ensureOverlayService(app)
        val keepAliveIntent = Intent(app, PurePasteKeepAliveService::class.java)
        val timedOut = (app as? PurePasteApplication)?.isRecentlyTimedOut() == true
        if (keepAlive && !overlayActive && !timedOut) {
            runCatching { ContextCompat.startForegroundService(app, keepAliveIntent) }
                .onFailure { Log.w(TAG, "start keep-alive service failed: ${it.message}") }
        } else {
            runCatching { app.stopService(keepAliveIntent) }
        }
    }

    fun ensureOverlayService(context: Context) {
        val app = context.applicationContext
        val prefs = PurePastePreferences.get(app)
        val gestureEnabled = prefs.boolean(PurePastePreferences.OVERLAY_GESTURE, false)
        val overlayGranted = Settings.canDrawOverlays(app)
        val shouldRun = gestureEnabled && overlayGranted
        val intent = Intent(app, PurePasteOverlayService::class.java)
        if (shouldRun) {
            if (PurePasteOverlayService.isRunning()) {
                PurePasteOverlayService.notifyConfigChanged(app)
            } else {
                val keepAlive = prefs.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true)
                intent.putExtra(PurePasteOverlayService.EXTRA_FOREGROUND_REQUESTED, keepAlive)
                runCatching {
                    if (keepAlive) ContextCompat.startForegroundService(app, intent)
                    else app.startService(intent)
                }.onFailure { Log.w(TAG, "start overlay service failed: ${it.message}") }
            }
        } else {
            runCatching { app.stopService(intent) }
        }
    }

    /** Root 模式直接向原应用输入框注入系统粘贴键（KEYCODE_PASTE = 279 / Ctrl+V）。 */
    suspend fun triggerRootAutoPaste(context: Context): Boolean = withContext(Dispatchers.IO) {
        if (currentMode(context) != AndroidRunMode.FULL) return@withContext false
        runRootCommand("input keyevent 279") || runRootCommand("input keycombination 113 50")
    }

    private fun runRootCommand(cmd: String): Boolean = runCatching {
        val proc = ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start()
        if (!proc.waitFor(2, TimeUnit.SECONDS)) {
            proc.destroy()
            false
        } else proc.exitValue() == 0
    }.getOrDefault(false)

    // --- 各系统权限跳转入口（含完整兜底） ---

    fun requestOverlayPermission(context: Context) {
        launchSettingsIntent(
            context,
            Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:${context.packageName}")),
            Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION),
        )
    }

    fun requestBatteryOptimization(context: Context) {
        launchSettingsIntent(
            context,
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${context.packageName}")),
            Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS),
        )
    }

    fun requestStoragePermission(context: Context) {
        launchSettingsIntent(
            context,
            Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:${context.packageName}")),
            Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
        )
    }

    fun requestInstallPackagesPermission(context: Context) {
        launchSettingsIntent(
            context,
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}")),
        )
    }

    fun requestAccessibilityPermission(context: Context) {
        launchSettingsIntent(context, Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
    }

    fun openNotificationSettings(context: Context) {
        launchSettingsIntent(
            context,
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")),
        )
    }

    fun requestNotificationPermission(context: Context) {
        openNotificationSettings(context)
    }

    private fun launchSettingsIntent(context: Context, vararg intents: Intent) {
        val needsNewTask = context !is Activity
        for (intent in intents) {
            if (needsNewTask) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (runCatching { context.startActivity(intent) }.isSuccess) return
        }
        val fallback = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")).apply {
            if (needsNewTask) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        runCatching { context.startActivity(fallback) }
    }

    private fun isAccessibilityServiceEnabled(context: Context): Boolean {
        val enabled = Settings.Secure.getString(context.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES).orEmpty()
        val expected = "${context.packageName}/${PurePasteAccessibilityService::class.java.name}"
        val shortExpected = "${context.packageName}/.service.PurePasteAccessibilityService"
        return enabled.split(':').any { it.equals(expected, ignoreCase = true) || it.equals(shortExpected, ignoreCase = true) }
    }
}
