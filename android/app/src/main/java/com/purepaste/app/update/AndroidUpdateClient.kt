package com.purepaste.app.update

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import com.purepaste.app.BuildConfig
import com.purepaste.app.platform.PurePastePreferences
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject

data class AndroidRelease(
    val versionName: String,
    val versionCode: Long,
    val apkUrl: String,
    val sha256: String,
    val size: Long?,
    val notes: String,
    val prerelease: Boolean,
) {
    val isNewer: Boolean get() = versionCode > BuildConfig.VERSION_CODE
}

sealed interface UpdateCheckResult {
    data class Available(val release: AndroidRelease) : UpdateCheckResult
    data class Skipped(val release: AndroidRelease) : UpdateCheckResult
    data object UpToDate : UpdateCheckResult
}

enum class InstallerLaunchResult { STARTED, PERMISSION_REQUIRED, UNAVAILABLE }

data class AndroidUpdateState(
    val available: AndroidRelease? = null,
    val readyApk: File? = null,
    val busy: Boolean = false,
    val progress: Float? = null,
    val statusText: String = "点击下方按钮检查是否有新版本",
    val pendingInstallAfterPermission: Boolean = false,
) {
    val isReadyToInstall: Boolean get() = available != null && readyApk != null && readyApk.isFile
}

/** Android 独立更新清单客户端：只接受 v3/HTTPS，下载完成并校验 SHA-256 后缓存并发布到 FileProvider。 */
class AndroidUpdateClient(private val context: Context) {
    private val client = OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).readTimeout(90, TimeUnit.SECONDS).build()
    private val updateDir = File(context.cacheDir, "updates").apply { mkdirs() }

    fun shouldAutoCheck(preferences: PurePastePreferences): Boolean {
        if (!preferences.boolean(PurePastePreferences.UPDATE_AUTO, true)) return false
        val lastAt = preferences.long(PurePastePreferences.UPDATE_LAST_CHECK_AT, 0L)
        if (lastAt <= 0L) return true
        val intervalMs = when (preferences.string(PurePastePreferences.UPDATE_FREQUENCY, "daily")) {
            "weekly" -> 7L * 24 * 60 * 60 * 1000
            "monthly" -> 30L * 24 * 60 * 60 * 1000
            else -> 24L * 60 * 60 * 1000
        }
        return System.currentTimeMillis() - lastAt >= intervalMs
    }

    fun isUnmeteredWifi(): Boolean = runCatching {
        val cm = context.getSystemService(ConnectivityManager::class.java) ?: return false
        val active = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(active) ?: return false
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
    }.getOrDefault(false)

    suspend fun checkResult(
        skippedVersion: String = "",
        preferences: PurePastePreferences? = null,
    ): UpdateCheckResult {
        val release = checkRaw(PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL)
        preferences?.putLong(PurePastePreferences.UPDATE_LAST_CHECK_AT, System.currentTimeMillis())
        if (release.prerelease) return UpdateCheckResult.UpToDate
        if (!release.isNewer) return UpdateCheckResult.UpToDate
        if (skippedVersion.isNotBlank() && skippedVersion == release.versionName) {
            return UpdateCheckResult.Skipped(release)
        }
        return UpdateCheckResult.Available(release)
    }

    suspend fun findVerifiedCachedApk(release: AndroidRelease): File? = withContext(Dispatchers.IO) {
        val candidate = File(updateDir, "PurePaste-${release.versionName}.apk")
        if (!candidate.isFile) return@withContext null
        if (release.size != null && release.size > 0L && candidate.length() != release.size) {
            candidate.delete()
            return@withContext null
        }
        val sha = runCatching { sha256File(candidate) }.getOrNull()
        if (sha != release.sha256) {
            candidate.delete()
            return@withContext null
        }
        candidate
    }

    fun cleanupOldApks(keepVersionName: String?) {
        val keepName = keepVersionName?.let { "PurePaste-$it.apk" }
        updateDir.listFiles()?.forEach { file ->
            if (file.name != keepName) file.delete()
        }
    }

    private suspend fun checkRaw(manifestUrl: String): AndroidRelease = withContext(Dispatchers.IO) {
        val trimmed = manifestUrl.trim()
        require(trimmed.startsWith("https://")) { "update_manifest_https_required" }
        val text = client.newCall(Request.Builder().url(trimmed).get().build()).execute().use { response ->
            if (!response.isSuccessful) error("update_manifest_http_${response.code}")
            response.body?.string() ?: error("update_manifest_empty")
        }
        val root = JSONObject(text)
        require(root.getInt("protocol_version") == 3) { "unsupported_update_manifest" }
        val platform = root.optJSONObject("android") ?: root
        val sizeVal = platform.optLong("size", root.optLong("size", -1L)).takeIf { it > 0L }
        val release = AndroidRelease(
            versionName = platform.optString("version_name", root.optString("version")),
            versionCode = platform.optLong("version_code", root.optLong("version_code", 0L)),
            apkUrl = platform.optString("apk_url", platform.optString("url", root.optString("url"))),
            sha256 = platform.optString("sha256", root.optString("sha256")).lowercase(),
            size = sizeVal,
            notes = platform.optString("release_notes_zh", platform.optString("notes", root.optString("notes", ""))),
            prerelease = platform.optBoolean("prerelease", false),
        )
        require(release.versionCode > 0 && Regex("^[0-9A-Za-z._+-]{1,64}$").matches(release.versionName)) { "update_version_invalid" }
        require(release.apkUrl.startsWith("https://") && Regex("^[0-9a-f]{64}$").matches(release.sha256))
        release
    }

    suspend fun download(release: AndroidRelease, onProgress: (Float) -> Unit): File = withContext(Dispatchers.IO) {
        findVerifiedCachedApk(release)?.let {
            onProgress(1f)
            return@withContext it
        }
        val target = File(updateDir, "PurePaste-${release.versionName}.apk")
        val temporary = File(updateDir, ".${target.name}.part")
        temporary.delete()
        try {
            client.newCall(Request.Builder().url(release.apkUrl).get().build()).execute().use { response ->
                if (!response.isSuccessful) error("update_apk_http_${response.code}")
                val body = response.body ?: error("update_apk_empty")
                val total = release.size ?: body.contentLength()
                require(total == -1L || total in 1..(500L * 1024 * 1024)) { "update_apk_size_invalid" }
                val digest = MessageDigest.getInstance("SHA-256")
                body.byteStream().use { input ->
                    FileOutputStream(temporary).use { output ->
                        val buffer = ByteArray(128 * 1024)
                        var written = 0L
                        var lastEmit = 0L
                        while (true) {
                            val count = input.read(buffer)
                            if (count < 0) break
                            written += count
                            require(written <= 500L * 1024 * 1024) { "update_apk_too_large" }
                            output.write(buffer, 0, count)
                            digest.update(buffer, 0, count)
                            val now = System.currentTimeMillis()
                            if (total > 0 && now - lastEmit >= 120L) {
                                lastEmit = now
                                onProgress((written.toFloat() / total).coerceIn(0f, 1f))
                            }
                        }
                        output.fd.sync()
                    }
                }
                if (release.size != null && release.size > 0L && temporary.length() != release.size) {
                    error("update_apk_size_mismatch")
                }
                require(digest.digest().joinToString("") { "%02x".format(it) } == release.sha256) { "update_sha256_mismatch" }
            }
            if (target.exists()) target.delete()
            require(temporary.renameTo(target)) { "update_publish_failed" }
            cleanupOldApks(release.versionName)
        } catch (error: Throwable) {
            temporary.delete()
            throw error
        }
        target
    }

    fun canInstallPackages(): Boolean = context.packageManager.canRequestPackageInstalls()

    fun launchInstaller(apk: File): InstallerLaunchResult = runCatching {
        require(apk.isFile && apk.canonicalPath.startsWith(updateDir.canonicalPath + File.separator))
        if (!canInstallPackages()) {
            val settings = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${context.packageName}"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (settings.resolveActivity(context.packageManager) == null) return@runCatching InstallerLaunchResult.UNAVAILABLE
            context.startActivity(settings)
            return@runCatching InstallerLaunchResult.PERMISSION_REQUIRED
        }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", apk)
        val installer = Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        if (installer.resolveActivity(context.packageManager) == null) return@runCatching InstallerLaunchResult.UNAVAILABLE
        context.startActivity(installer)
        InstallerLaunchResult.STARTED
    }.getOrDefault(InstallerLaunchResult.UNAVAILABLE)

    private fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buf = ByteArray(128 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                digest.update(buf, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }
}

/** 进程级共享自动更新控制器：主页轻横幅、设置页与权限返回自动续装共用同一状态流。 */
class AndroidUpdateManager private constructor(context: Context) {
    private val appContext = context.applicationContext
    private val client = AndroidUpdateClient(appContext)
    private val preferences = PurePastePreferences.get(appContext)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val mutex = Mutex()

    private val _state = MutableStateFlow(AndroidUpdateState())
    val state: StateFlow<AndroidUpdateState> = _state.asStateFlow()

    fun autoCheckIfDue() {
        if (!client.shouldAutoCheck(preferences)) return
        scope.launch { checkInternal(manual = false) }
    }

    fun checkNow() {
        scope.launch { checkInternal(manual = true) }
    }

    fun downloadAndInstall() {
        scope.launch {
            val release = _state.value.available ?: return@launch
            val apk = ensureDownloadedInternal(release) ?: return@launch
            launchApkInternal(apk)
        }
    }

    fun resumePendingInstallIfPermitted() {
        val cur = _state.value
        val apk = cur.readyApk ?: return
        if (!cur.pendingInstallAfterPermission || !client.canInstallPackages()) return
        scope.launch { launchApkInternal(apk) }
    }

    fun skipAvailable() {
        val release = _state.value.available ?: return
        preferences.putString(PurePastePreferences.SKIPPED_VERSION, release.versionName)
        _state.value = AndroidUpdateState(statusText = "已跳过 v${release.versionName}")
    }

    fun clearSkippedVersion() {
        preferences.putString(PurePastePreferences.SKIPPED_VERSION, "")
    }

    private suspend fun checkInternal(manual: Boolean) {
        var shouldWifiPredownload: AndroidRelease? = null
        mutex.withLock {
            if (_state.value.busy) return
            if (manual) {
                _state.value = _state.value.copy(busy = true, statusText = "正在检查更新…")
            } else {
                _state.value = _state.value.copy(busy = true)
            }
            val skipped = preferences.string(PurePastePreferences.SKIPPED_VERSION, "")
            runCatching { client.checkResult(skippedVersion = if (manual) "" else skipped, preferences = preferences) }
                .onSuccess { result ->
                    when (result) {
                        is UpdateCheckResult.Available -> {
                            val rel = result.release
                            client.cleanupOldApks(rel.versionName)
                            val cached = client.findVerifiedCachedApk(rel)
                            if (cached != null) {
                                _state.value = AndroidUpdateState(
                                    available = rel,
                                    readyApk = cached,
                                    busy = false,
                                    statusText = "新版本 v${rel.versionName} 已下载就绪，点击即可安装",
                                )
                            } else {
                                _state.value = AndroidUpdateState(
                                    available = rel,
                                    busy = false,
                                    statusText = "发现新版本 v${rel.versionName}",
                                )
                                val autoDl = preferences.boolean(PurePastePreferences.UPDATE_AUTO_DOWNLOAD, true)
                                if (autoDl && client.isUnmeteredWifi()) {
                                    shouldWifiPredownload = rel
                                }
                            }
                        }
                        is UpdateCheckResult.Skipped -> {
                            _state.value = AndroidUpdateState(
                                available = null,
                                busy = false,
                                statusText = "版本 v${result.release.versionName} 已按设置跳过",
                            )
                        }
                        is UpdateCheckResult.UpToDate -> {
                            client.cleanupOldApks(null)
                            _state.value = AndroidUpdateState(
                                available = null,
                                busy = false,
                                statusText = "已是最新版本 (v${BuildConfig.VERSION_NAME})",
                            )
                        }
                    }
                }
                .onFailure { err ->
                    _state.value = _state.value.copy(
                        busy = false,
                        statusText = if (manual || _state.value.available == null) "检查失败：${err.message}" else _state.value.statusText,
                    )
                }
        }
        shouldWifiPredownload?.let { rel -> ensureDownloadedInternal(rel) }
    }

    private suspend fun ensureDownloadedInternal(release: AndroidRelease): File? = mutex.withLock {
        client.findVerifiedCachedApk(release)?.let { cached ->
            _state.value = _state.value.copy(
                available = release,
                readyApk = cached,
                busy = false,
                progress = null,
                statusText = "新版本 v${release.versionName} 已下载就绪，点击即可安装",
            )
            return@withLock cached
        }
        _state.value = _state.value.copy(
            busy = true,
            progress = 0f,
            statusText = "正在下载 v${release.versionName}…",
        )
        return@withLock runCatching {
            client.download(release) { pct ->
                _state.value = _state.value.copy(
                    progress = pct,
                    statusText = "正在下载 v${release.versionName}… ${(pct * 100f).toInt()}%",
                )
            }
        }.onSuccess { apk ->
            _state.value = _state.value.copy(
                available = release,
                readyApk = apk,
                busy = false,
                progress = null,
                statusText = "新版本 v${release.versionName} 已下载就绪，点击即可安装",
            )
        }.onFailure { err ->
            _state.value = _state.value.copy(
                busy = false,
                progress = null,
                statusText = "下载失败：${err.message}",
            )
        }.getOrNull()
    }

    private suspend fun launchApkInternal(apk: File) = withContext(Dispatchers.Main) {
        when (client.launchInstaller(apk)) {
            InstallerLaunchResult.STARTED -> {
                _state.value = _state.value.copy(
                    pendingInstallAfterPermission = false,
                    statusText = "已唤起系统安装器",
                )
            }
            InstallerLaunchResult.PERMISSION_REQUIRED -> {
                _state.value = _state.value.copy(
                    pendingInstallAfterPermission = true,
                    statusText = "请开启「允许安装未知应用」，返回后将自动继续安装",
                )
            }
            InstallerLaunchResult.UNAVAILABLE -> {
                _state.value = _state.value.copy(
                    pendingInstallAfterPermission = false,
                    statusText = "无法唤起系统安装器",
                )
            }
        }
    }

    companion object {
        @Volatile private var instance: AndroidUpdateManager? = null

        fun get(context: Context): AndroidUpdateManager =
            instance ?: synchronized(this) {
                instance ?: AndroidUpdateManager(context.applicationContext).also { instance = it }
            }
    }
}
