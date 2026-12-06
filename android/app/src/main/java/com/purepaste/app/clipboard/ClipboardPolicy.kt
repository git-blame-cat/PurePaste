package com.purepaste.app.clipboard

import android.content.Context
import com.purepaste.app.storage.DeletePolicy

data class ClipboardPolicy(
    val ignorePasswordManagersAndSystemSensitive: Boolean = true,
    val redactSensitiveDisplay: Boolean = true,
    val preventSensitiveSync: Boolean = true,
    val autoWriteClipboard: Boolean = false,
    val deletePolicy: DeletePolicy = DeletePolicy(),
)

class ClipboardPolicyStore(context: Context) {
    private val preferences = context.getSharedPreferences("purepaste_policy", Context.MODE_PRIVATE)
    fun load(): ClipboardPolicy = ClipboardPolicy(
        ignorePasswordManagersAndSystemSensitive = preferences.getBoolean("ignore_sensitive_sources", true),
        redactSensitiveDisplay = preferences.getBoolean("redact_sensitive_display", true),
        preventSensitiveSync = preferences.getBoolean("prevent_sensitive_sync", true),
        autoWriteClipboard = preferences.getBoolean("auto_write_clipboard", false),
        deletePolicy = DeletePolicy(
            allowFavorite = preferences.getBoolean("allow_delete_favorite", false),
            allowPinned = preferences.getBoolean("allow_delete_pinned", false),
            deleteFavoriteItemsOnlyInFavoriteGroup = preferences.getBoolean("delete_favorite_only_in_favorite_group", true),
        ),
    )
}
