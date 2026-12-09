package com.purepaste.app.update

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import com.purepaste.app.BuildConfig
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.platform.PurePastePreferences
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.ConnectionPool
import okhttp3.OkHttpClient
import okhttp3.Protocol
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
    val speedBytesPerSec: Long? = null,
    val statusText: String = "点击下方按钮检查是否有新版本",
    val pendingInstallAfterPermission: Boolean = false,
) {
    val isReadyToInstall: Boolean get() = available != null && readyApk != null && readyApk.isFile
    val isDownloading: Boolean get() = progress != null
}

fun formatUpdateSpeed(bps: Long?): String {
    val v = bps ?: return ""
    if (v <= 0L) return ""
    return when {
        v >= 1024L * 1024L -> String.format(java.util.Locale.US, "%.1f MB/s", v / (1024.0 * 1024.0))
        v >= 1024L -> String.format(java.util.Locale.US, "%.0f KB/s", v / 1024.0)
        else -> "${v} B/s"
    }
}

/** Android 独立更新清单客户端：只接受 v3/HTTPS，支持 4 路独立 TCP Range 并发分段下载与 SHA-256 强校验。 */
class AndroidUpdateClient(private val context: Context) {
    private val manifestClient = OkHttpClient.Builder()
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .build()

    // 锁定 HTTP/1.1 确保 4 路 Range 工人走 4 条独立 TCP 连接，彻底绕开跨境单流 HTTP/2 复用限速
    private val downloadClient = OkHttpClient.Builder()
        .protocols(listOf(Protocol.HTTP_1_1))
        .connectionPool(ConnectionPool(8, 2, TimeUnit.MINUTES))
        .connectTimeout(12, TimeUnit.SECONDS)
        .readTimeout(20, TimeUnit.SECONDS)
        .build()

    private val updateDir = File(context.cacheDir, "updates").apply { mkdirs() }

    companion object {
        private const val MAX_APK_BYTES = 500L * 1024 * 1024
        private const val RANGE_MIN_TOTAL_BYTES = 2L * 1024 * 1024
        private const val RANGE_CHUNK_BYTES = 2L * 1024 * 1024
        private const val RANGE_WORKERS = 4
        private const val CHUNK_MAX_ATTEMPTS = 3
        private const val SLOW_CHECK_MIN_ELAPSED_MS = 10_000L
        private const val SLOW_THRESHOLD_BPS = 48L * 1024L
    }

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
        val sha = runCatching { ProtocolCrypto.sha256File(candidate) }.getOrNull()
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
        val text = manifestClient.newCall(Request.Builder().url(trimmed).get().build()).execute().use { response ->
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

    private class SpeedTracker {
        private val samples = ArrayDeque<Pair<Long, Long>>(24)
        private val lock = Any()

        fun sample(nowMs: Long, totalBytes: Long): Long = synchronized(lock) {
            if (samples.isEmpty()) {
                samples.addLast(nowMs to totalBytes)
                return 0L
            }
            val last = samples.last()
            if (nowMs - last.first >= 120L) {
                samples.addLast(nowMs to totalBytes)
            }
            while (samples.size >= 2 && nowMs - samples[1].first >= 1_500L) {
                samples.removeFirst()
            }
            val anchor = samples.first()
            val dtMs = nowMs - anchor.first
            if (dtMs < 150L) return 0L
            val delta = (totalBytes - anchor.second).coerceAtLeast(0L)
            (delta * 1000L) / dtMs
        }
    }

    private data class ProbeResult(val finalUrl: String, val totalBytes: Long, val supportsRange: Boolean)

    private fun probeRangeSupport(url: String, fallbackSize: Long?, activeCalls: MutableSet<Call>): ProbeResult {
        val req = Request.Builder().url(url).header("Range", "bytes=0-0").get().build()
        val call = downloadClient.newCall(req)
        activeCalls += call
        try {
            call.execute().use { resp ->
                val resolved = resp.request.url.toString()
                require(resolved.startsWith("https://")) { "update_apk_https_required" }
                if (resp.code == 206) {
                    val cr = resp.header("Content-Range").orEmpty()
                    val parsedTotal = cr.substringAfter('/', "").toLongOrNull()
                    val total = parsedTotal ?: fallbackSize ?: -1L
                    return ProbeResult(resolved, total, total > 0L)
                }
                if (!resp.isSuccessful) error("update_apk_http_${resp.code}")
                val cl = resp.body?.contentLength()?.takeIf { it > 0L }
                val total = fallbackSize ?: cl ?: -1L
                return ProbeResult(resolved, total, false)
            }
        } finally {
            activeCalls -= call
        }
    }

    suspend fun download(release: AndroidRelease, onProgress: (Float, Long) -> Unit): File = withContext(Dispatchers.IO) {
        findVerifiedCachedApk(release)?.let {
            onProgress(1f, 0L)
            return@withContext it
        }
        val target = File(updateDir, "PurePaste-${release.versionName}.apk")
        val temporary = File(updateDir, ".${target.name}.part")
        temporary.delete()
        val activeCalls = Collections.newSetFromMap(ConcurrentHashMap<Call, Boolean>())
        val speedTracker = SpeedTracker()
        val lastEmitMs = AtomicLong(0L)
        val writtenTotal = AtomicLong(0L)

        fun emitProgress(totalBytes: Long, force: Boolean = false) {
            if (totalBytes <= 0L) return
            val now = System.currentTimeMillis()
            val prev = lastEmitMs.get()
            if (!force && now - prev < 150L) return
            if (!force && !lastEmitMs.compareAndSet(prev, now)) return
            val done = writtenTotal.get().coerceIn(0L, totalBytes)
            val bps = speedTracker.sample(now, done)
            onProgress((done.toFloat() / totalBytes).coerceIn(0f, 1f), bps)
        }

        try {
            val probe = probeRangeSupport(release.apkUrl, release.size, activeCalls)
            val total = if (probe.totalBytes > 0L) probe.totalBytes else (release.size ?: -1L)
            require(total == -1L || total in 1..MAX_APK_BYTES) { "update_apk_size_invalid" }

            if (probe.supportsRange && total >= RANGE_MIN_TOTAL_BYTES) {
                RandomAccessFile(temporary, "rw").use { it.setLength(total) }
                val chunks = ArrayList<Pair<Long, Long>>()
                var cursor = 0L
                while (cursor < total) {
                    val end = minOf(total - 1L, cursor + RANGE_CHUNK_BYTES - 1L)
                    chunks += cursor to end
                    cursor = end + 1L
                }
                val nextIndex = AtomicInteger(0)
                val workerCount = minOf(RANGE_WORKERS, chunks.size)
                coroutineScope {
                    (0 until workerCount).map {
                        async(Dispatchers.IO) {
                            while (true) {
                                ensureActive()
                                val idx = nextIndex.getAndIncrement()
                                if (idx >= chunks.size) break
                                val (start, end) = chunks[idx]
                                val expectedLen = end - start + 1L
                                var lastErr: Throwable? = null
                                var succeeded = false
                                for (attempt in 0 until CHUNK_MAX_ATTEMPTS) {
                                    ensureActive()
                                    var attemptWritten = 0L
                                    val reqBuilder = Request.Builder()
                                        .url(probe.finalUrl)
                                        .header("Range", "bytes=$start-$end")
                                        .get()
                                    // 重试时强制新建 TCP 连接，避开已限速的慢速跨境连接
                                    if (attempt > 0) reqBuilder.header("Connection", "close")
                                    val call = downloadClient.newCall(reqBuilder.build())
                                    activeCalls += call
                                    try {
                                        val startNs = System.nanoTime()
                                        call.execute().use { resp ->
                                            if (resp.code != 206) error("update_chunk_http_${resp.code}")
                                            val body = resp.body ?: error("update_chunk_empty")
                                            RandomAccessFile(temporary, "rw").use { raf ->
                                                raf.seek(start)
                                                body.byteStream().use { input ->
                                                    val buffer = ByteArray(128 * 1024)
                                                    while (true) {
                                                        ensureActive()
                                                        val n = input.read(buffer)
                                                        if (n < 0) break
                                                        if (n == 0) continue
                                                        raf.write(buffer, 0, n)
                                                        attemptWritten += n.toLong()
                                                        writtenTotal.addAndGet(n.toLong())
                                                        emitProgress(total)
                                                        // 非末次尝试若长时间跌破 48 KB/s，主动断开换新连接
                                                        if (attempt + 1 < CHUNK_MAX_ATTEMPTS && attemptWritten < expectedLen / 2) {
                                                            val elapsedMs = (System.nanoTime() - startNs) / 1_000_000L
                                                            if (elapsedMs >= SLOW_CHECK_MIN_ELAPSED_MS) {
                                                                val avgBps = (attemptWritten * 1000L) / elapsedMs
                                                                if (avgBps < SLOW_THRESHOLD_BPS) {
                                                                    error("update_chunk_too_slow")
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                        if (attemptWritten != expectedLen) error("update_chunk_short_read")
                                        succeeded = true
                                        break
                                    } catch (ce: CancellationException) {
                                        call.cancel()
                                        throw ce
                                    } catch (err: Throwable) {
                                        call.cancel()
                                        if (attemptWritten > 0L) {
                                            writtenTotal.addAndGet(-attemptWritten)
                                        }
                                        lastErr = err
                                    } finally {
                                        activeCalls -= call
                                    }
                                }
                                if (!succeeded) throw (lastErr ?: IllegalStateException("update_chunk_failed"))
                            }
                        }
                    }.awaitAll()
                }
                RandomAccessFile(temporary, "rw").use { it.fd.sync() }
                emitProgress(total, force = true)
                if (release.size != null && release.size > 0L && temporary.length() != release.size) {
                    error("update_apk_size_mismatch")
                }
                require(ProtocolCrypto.sha256File(temporary) == release.sha256) { "update_sha256_mismatch" }
            } else {
                val call = downloadClient.newCall(Request.Builder().url(probe.finalUrl).get().build())
                activeCalls += call
                try {
                    call.execute().use { response ->
                        if (!response.isSuccessful) error("update_apk_http_${response.code}")
                        val body = response.body ?: error("update_apk_empty")
                        val streamTotal = if (total > 0L) total else body.contentLength()
                        require(streamTotal == -1L || streamTotal in 1..MAX_APK_BYTES) { "update_apk_size_invalid" }
                        val digest = MessageDigest.getInstance("SHA-256")
                        body.byteStream().use { input ->
                            FileOutputStream(temporary).use { output ->
                                val buffer = ByteArray(128 * 1024)
                                var written = 0L
                                while (true) {
                                    ensureActive()
                                    val count = input.read(buffer)
                                    if (count < 0) break
                                    written += count
                                    require(written <= MAX_APK_BYTES) { "update_apk_too_large" }
                                    output.write(buffer, 0, count)
                                    digest.update(buffer, 0, count)
                                    writtenTotal.set(written)
                                    emitProgress(streamTotal)
                                }
                                output.fd.sync()
                            }
                        }
                        if (release.size != null && release.size > 0L && temporary.length() != release.size) {
                            error("update_apk_size_mismatch")
                        }
                        require(digest.digest().joinToString("") { "%02x".format(it) } == release.sha256) { "update_sha256_mismatch" }
                    }
                } finally {
                    activeCalls -= call
                }
            }
            if (target.exists()) target.delete()
            require(temporary.renameTo(target)) { "update_publish_failed" }
            cleanupOldApks(release.versionName)
        } catch (error: Throwable) {
            activeCalls.toList().forEach { runCatching { it.cancel() } }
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
}

/** 进程级共享自动更新控制器：主页轻横幅、设置页与权限返回自动续装共用同一状态流。 */
class AndroidUpdateManager private constructor(context: Context) {
    private val appContext = context.applicationContext
    private val client = AndroidUpdateClient(appContext)
    private val preferences = PurePastePreferences.get(appContext)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val mutex = Mutex()
    @Volatile private var downloadJob: Job? = null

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
        val cur = _state.value
        val release = cur.available ?: return
        if (cur.isReadyToInstall) {
            val apk = cur.readyApk ?: return
            scope.launch { launchApkInternal(apk) }
            return
        }
        if (downloadJob?.isActive == true) return
        downloadJob = scope.launch {
            val apk = ensureDownloadedInternal(release) ?: return@launch
            launchApkInternal(apk)
        }
    }

    fun cancelDownload() {
        downloadJob?.cancel()
        downloadJob = null
        val rel = _state.value.available
        _state.value = _state.value.copy(
            busy = false,
            progress = null,
            speedBytesPerSec = null,
            statusText = if (rel != null) "已取消下载 v${rel.versionName}，可随时重试" else "已取消下载",
        )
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
        // 先清空当前目标与状态再中止下载，防止下载协程的取消/完成分支覆写“已跳过”文案或回填安装包
        _state.value = AndroidUpdateState(statusText = "已跳过 v${release.versionName}")
        downloadJob?.cancel()
        downloadJob = null
        scope.launch { runCatching { client.cleanupOldApks(null) } }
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
                                // 自动预下载仅作用于后台定时检查，手动点击“检查更新”时先展示说明由用户决定下载或跳过
                                val autoDl = !manual && preferences.boolean(PurePastePreferences.UPDATE_AUTO_DOWNLOAD, true)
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
        shouldWifiPredownload?.let { rel ->
            if (downloadJob?.isActive != true) {
                downloadJob = scope.launch { ensureDownloadedInternal(rel) }
            }
        }
    }

    private fun isStillCurrentRelease(versionName: String): Boolean =
        _state.value.available?.versionName == versionName

    private suspend fun ensureDownloadedInternal(release: AndroidRelease): File? = mutex.withLock {
        if (!isStillCurrentRelease(release.versionName)) return@withLock null
        client.findVerifiedCachedApk(release)?.let { cached ->
            if (!isStillCurrentRelease(release.versionName)) return@withLock null
            _state.value = _state.value.copy(
                available = release,
                readyApk = cached,
                busy = false,
                progress = null,
                speedBytesPerSec = null,
                statusText = "新版本 v${release.versionName} 已下载就绪，点击即可安装",
            )
            return@withLock cached
        }
        _state.value = _state.value.copy(
            busy = true,
            progress = 0f,
            speedBytesPerSec = null,
            statusText = "正在下载 v${release.versionName}…",
        )
        return@withLock try {
            val apk = client.download(release) { pct, bps ->
                if (!isStillCurrentRelease(release.versionName)) return@download
                val speedText = formatUpdateSpeed(bps)
                val suffix = if (speedText.isNotEmpty()) " · $speedText" else ""
                _state.value = _state.value.copy(
                    progress = pct,
                    speedBytesPerSec = bps.takeIf { it > 0L },
                    statusText = "正在下载 v${release.versionName}… ${(pct * 100f).toInt()}%$suffix",
                )
            }
            if (!isStillCurrentRelease(release.versionName)) {
                runCatching { client.cleanupOldApks(null) }
                return@withLock null
            }
            _state.value = _state.value.copy(
                available = release,
                readyApk = apk,
                busy = false,
                progress = null,
                speedBytesPerSec = null,
                statusText = "新版本 v${release.versionName} 已下载就绪，点击即可安装",
            )
            apk
        } catch (ce: CancellationException) {
            if (isStillCurrentRelease(release.versionName)) {
                _state.value = _state.value.copy(
                    busy = false,
                    progress = null,
                    speedBytesPerSec = null,
                    statusText = "已取消下载 v${release.versionName}，可随时重试",
                )
            }
            throw ce
        } catch (err: Throwable) {
            if (isStillCurrentRelease(release.versionName)) {
                _state.value = _state.value.copy(
                    busy = false,
                    progress = null,
                    speedBytesPerSec = null,
                    statusText = "下载失败：${err.message}",
                )
            }
            null
        }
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
