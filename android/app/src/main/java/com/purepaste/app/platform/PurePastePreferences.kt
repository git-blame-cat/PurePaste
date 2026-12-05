package com.purepaste.app.platform

import android.content.Context
import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

/** 纯中文设置的轻量持久层；敏感规则沿用采集引擎既有键，避免 UI 与运行时产生两份事实。 */
class PurePastePreferences(context: Context) : SharedPreferences.OnSharedPreferenceChangeListener {
    private val app = context.getSharedPreferences("purepaste_ui", Context.MODE_PRIVATE)
    private val policy = context.getSharedPreferences("purepaste_policy", Context.MODE_PRIVATE)
    private val generationMutable = MutableStateFlow(0)
    val generation = generationMutable.asStateFlow()

    init { app.registerOnSharedPreferenceChangeListener(this); policy.registerOnSharedPreferenceChangeListener(this) }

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
    fun stringSet(key: String, default: Set<String> = emptySet()): Set<String> = target(key).getStringSet(mapped(key), default)?.toSet() ?: default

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
        app.edit().clear().putBoolean(Keys.ONBOARDING_COMPLETE, onboarding).apply()
    }

    private fun target(key: String): SharedPreferences = if (key in policyKeys) policy else app
    private fun mapped(key: String): String = policyMap[key] ?: key

    companion object Keys {
        const val ONBOARDING_COMPLETE = "onboarding_complete"
        const val CAPTURE_TEXT = "capture_text"
        const val CAPTURE_HTML = "capture_html"
        const val CAPTURE_RTF = "capture_rtf"
        const val CAPTURE_IMAGE = "capture_image"
        const val CAPTURE_FILES = "capture_files"
        const val CAPTURE_ORDER = "capture_order"
        const val COLLECT_SECRETS = "collect_secrets"
        const val REDACT_SECRETS = "redact_secrets"
        const val SYNC_SENSITIVE = "sync_sensitive"
        const val AUTO_WRITE_CLIPBOARD = "auto_write_clipboard"
        const val BACKGROUND_KEEP_ALIVE = "background_keep_alive"
        const val OVERLAY_GESTURE = "overlay_gesture"
        const val HIDE_OVERLAY_HANDLE = "hide_overlay_handle"
        const val OVERLAY_HEIGHT = "overlay_height"
        const val TRIGGER_WIDTH = "trigger_width"
        const val TRIGGER_HEIGHT = "trigger_height"
        const val TRIGGER_EDGE = "trigger_edge"
        const val CARD_ACTIONS = "card_actions"
        const val CARD_ACTIONS_ENABLED = "card_actions_enabled"
        const val CARD_ACTIONS_ALWAYS = "card_actions_always"
        const val REDACT_REVEALED = "redact_revealed"
        const val DEFAULT_SORT = "default_sort"
        const val FILE_CARD_LIMIT = "file_card_limit"
        const val RETENTION_VALUE = "retention_value"
        const val RETENTION_UNIT = "retention_unit"
        const val MAX_COUNT = "max_count"
        const val MAX_STORAGE_MB = "max_storage_mb"
        const val ALLOW_DELETE_FAVORITE = "allow_delete_favorite"
        const val ALLOW_DELETE_PINNED = "allow_delete_pinned"
        const val DELETE_FAVORITE_ONLY_IN_FAVORITE = "delete_favorite_only_in_favorite_group"
        const val UPDATE_AUTO = "update_auto"
        const val UPDATE_FREQUENCY = "update_frequency"
        const val UPDATE_BETA = "update_beta"
        const val UPDATE_MANIFEST_URL = "update_manifest_url"
        const val SKIPPED_VERSION = "skipped_version"
        const val HUB_ENABLED = "hub_enabled"
        const val LAN_ENABLED = "lan_enabled_ui"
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
