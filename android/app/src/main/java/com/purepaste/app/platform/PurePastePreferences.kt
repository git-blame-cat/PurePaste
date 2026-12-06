package com.purepaste.app.platform

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.provider.Settings
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** 单一全局偏好存储；统一 UI、策略与 Android 双模式配置，消除多实例监听器泄漏。 */
class PurePastePreferences private constructor(context: Context) : SharedPreferences.OnSharedPreferenceChangeListener {
    private val appContext = context.applicationContext
    private val app = appContext.getSharedPreferences("purepaste_ui", Context.MODE_PRIVATE)
    private val policy = appContext.getSharedPreferences("purepaste_policy", Context.MODE_PRIVATE)
    private val generationMutable = MutableStateFlow(0)
    val generation = generationMutable.asStateFlow()

    init {
        app.registerOnSharedPreferenceChangeListener(this)
        policy.registerOnSharedPreferenceChangeListener(this)
    }

    override fun onSharedPreferenceChanged(sharedPreferences: SharedPreferences?, key: String?) {
        generationMutable.value += 1
    }

    fun boolean(key: String, default: Boolean = false): Boolean = when (key) {
        Keys.COLLECT_SECRETS, Keys.SYNC_SENSITIVE -> !target(key).getBoolean(mapped(key), !default)
        else -> target(key).getBoolean(mapped(key), default)
    }

    fun int(key: String, default: Int = 0): Int = target(key).getInt(mapped(key), default)
    fun long(key: String, default: Long = 0): Long = target(key).getLong(mapped(key), default)
    fun string(key: String, default: String = ""): String = target(key).getString(mapped(key), default) ?: default
    fun stringSet(key: String, default: Set<String> = emptySet()): Set<String> =
        target(key).getStringSet(mapped(key), default)?.toSet() ?: default

    fun putBoolean(key: String, value: Boolean) {
        val stored = if (key == Keys.COLLECT_SECRETS || key == Keys.SYNC_SENSITIVE) !value else value
        target(key).edit().putBoolean(mapped(key), stored).apply()
    }

    fun putInt(key: String, value: Int) { target(key).edit().putInt(mapped(key), value).apply() }
    fun putLong(key: String, value: Long) { target(key).edit().putLong(mapped(key), value).apply() }
    fun putString(key: String, value: String) { target(key).edit().putString(mapped(key), value).apply() }
    fun putStringSet(key: String, value: Set<String>) { target(key).edit().putStringSet(mapped(key), value).apply() }

    fun resetUiPreferences() {
        val onboarding = boolean(Keys.ONBOARDING_COMPLETE)
        val mode = string(Keys.ANDROID_MODE, "basic")
        val modeSelected = boolean(Keys.ANDROID_MODE_SELECTED, false)
        app.edit().clear()
            .putBoolean(Keys.ONBOARDING_COMPLETE, onboarding)
            .putString(Keys.ANDROID_MODE, mode)
            .putBoolean(Keys.ANDROID_MODE_SELECTED, modeSelected)
            .apply {
                if (mode == "full") {
                    putBoolean(Keys.OVERLAY_GESTURE, true)
                }
            }
            .apply()
        policy.edit().clear().apply()
    }

    /** 与 EcoPaste 一致：优先读取系统设置的可见设备名，未配置时回退厂商 + 型号。 */
    fun defaultSystemDeviceName(): String {
        val configured = runCatching {
            Settings.Global.getString(appContext.contentResolver, Settings.Global.DEVICE_NAME)?.trim()
        }.getOrNull()
        if (!configured.isNullOrEmpty()) return configured.take(80)
        val manufacturer = Build.MANUFACTURER.trim()
        val model = Build.MODEL.trim()
        val fallback = if (manufacturer.isEmpty() || model.startsWith(manufacturer, ignoreCase = true)) {
            model
        } else {
            "$manufacturer $model"
        }
        return fallback.take(80)
    }

    fun resolvedDeviceName(): String =
        string(Keys.CUSTOM_DEVICE_NAME, "").trim().ifEmpty { defaultSystemDeviceName() }.take(80)

    fun resolvedUpdateManifestUrl(): String =
        string(Keys.UPDATE_MANIFEST_URL, "").trim().ifEmpty { Keys.DEFAULT_UPDATE_MANIFEST_URL }

    fun hideOverlayHandle(mode: AndroidRunMode): Boolean =
        boolean(Keys.HIDE_OVERLAY_HANDLE, default = mode == AndroidRunMode.FULL)

    private fun target(key: String): SharedPreferences = if (key in policyKeys) policy else app
    private fun mapped(key: String): String = policyMap[key] ?: key

    companion object Keys {
        @Volatile private var instance: PurePastePreferences? = null

        fun get(context: Context): PurePastePreferences =
            instance ?: synchronized(this) {
                instance ?: PurePastePreferences(context.applicationContext).also { instance = it }
            }

        const val ONBOARDING_COMPLETE = "onboarding_complete"
        const val ANDROID_MODE = "android_mode"
        const val ANDROID_MODE_SELECTED = "android_mode_selected"
        const val CAPTURE_TEXT = "capture_text"
        const val CAPTURE_HTML = "capture_html"
        const val CAPTURE_RTF = "capture_rtf"
        const val CAPTURE_IMAGE = "capture_image"
        const val CAPTURE_FILES = "capture_files"
        const val CAPTURE_ORDER = "capture_order"
        const val MAX_TEXT_MB = "max_text_mb"
        const val MAX_IMAGE_MB = "max_image_mb"
        const val COLLECT_SECRETS = "collect_secrets"
        const val REDACT_SECRETS = "redact_secrets"
        const val SYNC_SENSITIVE = "sync_sensitive"
        const val AUTO_WRITE_CLIPBOARD = "auto_write_clipboard"
        const val BACKGROUND_KEEP_ALIVE = "background_keep_alive"
        const val OVERLAY_GESTURE = "overlay_gesture"
        const val HIDE_OVERLAY_HANDLE = "hide_overlay_handle"
        const val OVERLAY_HEIGHT = "overlay_height"
        const val LEFT_TRIGGER_WIDTH = "left_trigger_width"
        const val LEFT_TRIGGER_HEIGHT = "left_trigger_height"
        const val RIGHT_TRIGGER_WIDTH = "right_trigger_width"
        const val RIGHT_TRIGGER_HEIGHT = "right_trigger_height"
        const val TRIGGER_WIDTH = "trigger_width"
        const val TRIGGER_HEIGHT = "trigger_height"
        const val TRIGGER_EDGE = "trigger_edge"
        const val DEFAULT_SORT = "default_sort"
        const val FILE_CARD_LIMIT = "file_card_limit"
        const val RETENTION_VALUE = "retention_value"
        const val RETENTION_UNIT = "retention_unit"
        const val MAX_COUNT = "max_count"
        const val MAX_STORAGE_MB = "max_storage_mb"
        const val STORAGE_TRIGGER_PERCENT = "storage_cleanup_trigger_percent"
        const val STORAGE_TARGET_PERCENT = "storage_cleanup_target_percent"
        const val ALLOW_DELETE_FAVORITE = "allow_delete_favorite"
        const val ALLOW_DELETE_PINNED = "allow_delete_pinned"
        const val DELETE_FAVORITE_ONLY_IN_FAVORITE = "delete_favorite_only_in_favorite_group"
        const val DELETE_CONFIRM = "delete_confirm"
        const val DELETE_FAVORITE_CONFIRM = "delete_favorite_confirm"
        const val DELETE_PINNED_CONFIRM = "delete_pinned_confirm"
        const val COPY_PLAIN = "copy_plain"
        const val PASTE_PLAIN = "paste_plain"
        const val PASTE_FILES_AS_PATH = "paste_files_as_path"
        const val UPDATE_ON_REUSE = "update_on_reuse"
        const val AUTO_FAVORITE = "auto_favorite"
        const val GESTURE_HANDLE_SIZE = "gesture_handle_size"
        const val CUSTOM_DEVICE_NAME = "custom_device_name"
        const val AUTO_UPLOAD_MB = "auto_upload_mb"
        const val AUTO_DOWNLOAD_MB = "auto_download_mb"
        const val UPDATE_AUTO = "update_auto"
        const val UPDATE_FREQUENCY = "update_frequency"
        const val UPDATE_BETA = "update_beta"
        const val UPDATE_MANIFEST_URL = "update_manifest_url"
        const val UPDATE_LAST_CHECK_AT = "update_last_check_at"
        const val SKIPPED_VERSION = "skipped_version"
        const val LAN_ENABLED = "lan_enabled_ui"
        const val IGNORED_APPS = "ignored_apps"
        const val DEFAULT_UPDATE_MANIFEST_URL = "https://github.com/git-blame-cat/PurePaste/releases/download/updates/android-update.json"
        const val GITHUB_REPOSITORY_URL = "https://github.com/git-blame-cat/PurePaste"
    }
}

private val policyMap = mapOf(
    PurePastePreferences.COLLECT_SECRETS to "ignore_sensitive_sources",
    PurePastePreferences.REDACT_SECRETS to "redact_sensitive_display",
    PurePastePreferences.SYNC_SENSITIVE to "prevent_sensitive_sync",
    PurePastePreferences.AUTO_WRITE_CLIPBOARD to "auto_write_clipboard",
    PurePastePreferences.ALLOW_DELETE_FAVORITE to "allow_delete_favorite",
    PurePastePreferences.ALLOW_DELETE_PINNED to "allow_delete_pinned",
    PurePastePreferences.DELETE_FAVORITE_ONLY_IN_FAVORITE to "delete_favorite_only_in_favorite_group",
)
private val policyKeys = policyMap.keys
