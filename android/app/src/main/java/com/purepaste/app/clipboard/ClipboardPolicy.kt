package com.purepaste.app.clipboard

import android.content.Context
import com.purepaste.app.storage.DeletePolicy

data class ClipboardPolicy(
    val ignorePasswordManagersAndSystemSensitive: Boolean = false,
    val redactSensitiveDisplay: Boolean = false,
    val preventSensitiveSync: Boolean = false,
    val autoWriteClipboard: Boolean = true,
    val deletePolicy: DeletePolicy = DeletePolicy(),
)

class ClipboardPolicyStore(context: Context) {
    private val preferences = context.getSharedPreferences("purepaste_policy", Context.MODE_PRIVATE)
    fun load(): ClipboardPolicy = ClipboardPolicy(
        ignorePasswordManagersAndSystemSensitive = preferences.getBoolean("ignore_sensitive_sources", false),
        redactSensitiveDisplay = preferences.getBoolean("redact_sensitive_display", false),
        preventSensitiveSync = preferences.getBoolean("prevent_sensitive_sync", false),
        autoWriteClipboard = preferences.getBoolean("auto_write_clipboard", true),
        deletePolicy = DeletePolicy(
            allowFavorite = preferences.getBoolean("allow_delete_favorite", false),
            allowPinned = preferences.getBoolean("allow_delete_pinned", false),
            deleteFavoriteItemsOnlyInFavoriteGroup = preferences.getBoolean("delete_favorite_only_in_favorite_group", true),
        ),
    )
}
