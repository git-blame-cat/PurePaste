package com.purepaste.app.clipboard

import android.content.ClipDescription

object SensitiveContentClassifier {
    private val passwordManagers = setOf(
        "com.agilebits.onepassword", "com.agilebits.onepassword.android", "com.bitwarden.app",
        "com.dashlane", "com.lastpass.lpandroid", "com.google.android.apps.chromesyncpasswords",
        "keepass2android.keepass2android", "com.microsoft.authenticator",
    )
    private val secretAssignment = Regex("(?i)(?:^|[\\s,{])(?:[\"']?(?:password|passwd|pwd|secret|api[_-]?key|access[_-]?token|auth[_-]?token)[\"']?)\\s*[:=]\\s*[\"']?[^\\s,}\"']{4,}")

    fun isSystemSensitive(description: ClipDescription): Boolean =
        description.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false) == true

    fun isPasswordManager(sourcePackage: String?): Boolean = sourcePackage?.lowercase() in passwordManagers
    fun contentLooksSensitive(text: String): Boolean = secretAssignment.containsMatchIn(text)
}
