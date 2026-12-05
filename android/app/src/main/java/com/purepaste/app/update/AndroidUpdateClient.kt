package com.purepaste.app.update

import android.content.Context
import android.content.Intent
import android.provider.Settings
import android.net.Uri
import androidx.core.content.FileProvider
import com.purepaste.app.BuildConfig
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONObject

data class AndroidRelease(
    val versionName: String,
    val versionCode: Long,
    val apkUrl: String,
    val sha256: String,
    val notes: String,
    val prerelease: Boolean,
) {
    val isNewer: Boolean get() = versionCode > BuildConfig.VERSION_CODE
}

enum class InstallerLaunchResult { STARTED, PERMISSION_REQUIRED, UNAVAILABLE }

/** Android 独立更新清单客户端：只接受 v2/HTTPS，下载完成并校验摘要后才向 FileProvider 发布。 */
class AndroidUpdateClient(private val context: Context) {
    private val client = OkHttpClient.Builder().connectTimeout(15, TimeUnit.SECONDS).readTimeout(90, TimeUnit.SECONDS).build()
    private val updateDir = File(context.cacheDir, "updates").apply { mkdirs() }

    suspend fun check(manifestUrl: String, acceptPrerelease: Boolean): AndroidRelease = withContext(Dispatchers.IO) {
        require(manifestUrl.startsWith("https://")) { "update_manifest_https_required" }
        val text = client.newCall(Request.Builder().url(manifestUrl).get().build()).execute().use { response ->
            if (!response.isSuccessful) error("update_manifest_http_${response.code}")
            response.body?.string() ?: error("update_manifest_empty")
        }
        val root = JSONObject(text)
        require(root.getInt("protocol_version") == 2) { "unsupported_update_manifest" }
        val platform = root.optJSONObject("android") ?: root
        val release = AndroidRelease(
            versionName = platform.getString("version_name"),
            versionCode = platform.getLong("version_code"),
            apkUrl = platform.optString("apk_url", platform.optString("url")),
            sha256 = platform.getString("sha256").lowercase(),
            notes = platform.optString("release_notes_zh", platform.optString("notes", "")),
            prerelease = platform.optBoolean("prerelease", false),
        )
        require(release.versionCode > 0 && Regex("^[0-9A-Za-z._+-]{1,64}$").matches(release.versionName)) { "update_version_invalid" }
        require(release.apkUrl.startsWith("https://") && Regex("^[0-9a-f]{64}$").matches(release.sha256))
        require(acceptPrerelease || !release.prerelease) { "prerelease_disabled" }
        release
    }

    suspend fun download(release: AndroidRelease, onProgress: (Float) -> Unit): File = withContext(Dispatchers.IO) {
        val target = File(updateDir, "PurePaste-${release.versionName}.apk")
        val temporary = File(updateDir, ".${target.name}.part")
        temporary.delete()
        try {
            client.newCall(Request.Builder().url(release.apkUrl).get().build()).execute().use { response ->
            if (!response.isSuccessful) error("update_apk_http_${response.code}")
            val body = response.body ?: error("update_apk_empty")
            val total = body.contentLength()
            require(total in 1..(500L * 1024 * 1024)) { "update_apk_size_invalid" }
            val digest = MessageDigest.getInstance("SHA-256")
            body.byteStream().use { input ->
                FileOutputStream(temporary).use { output ->
                    val buffer = ByteArray(128 * 1024); var written = 0L
                    while (true) {
                        val count = input.read(buffer); if (count < 0) break
                        written += count; require(written <= 500L * 1024 * 1024) { "update_apk_too_large" }
                        output.write(buffer, 0, count); digest.update(buffer, 0, count)
                        if (total > 0) onProgress((written.toFloat() / total).coerceIn(0f, 1f))
                    }
                    output.fd.sync()
                }
            }
            require(digest.digest().joinToString("") { "%02x".format(it) } == release.sha256) { "update_sha256_mismatch" }
            }
            if (target.exists()) target.delete()
            require(temporary.renameTo(target)) { "update_publish_failed" }
        } catch (error: Throwable) {
            temporary.delete()
            throw error
        }
        target
    }

    fun launchInstaller(apk: File): InstallerLaunchResult = runCatching {
        require(apk.isFile && apk.canonicalPath.startsWith(updateDir.canonicalPath + File.separator))
        if (!context.packageManager.canRequestPackageInstalls()) {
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
