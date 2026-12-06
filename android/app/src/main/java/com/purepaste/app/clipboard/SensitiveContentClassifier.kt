package com.purepaste.app.clipboard

import android.content.ClipDescription

/** 严格对齐 feature-parity.md §2.3 的高置信敏感密钥识别、文本子类型分类与安全 CSS 颜色校验。 */
object SensitiveContentClassifier {
    private val passwordManagers = setOf(
        "com.agilebits.onepassword", "com.agilebits.onepassword.android", "com.bitwarden.app",
        "com.dashlane", "com.lastpass.lpandroid", "com.google.android.apps.chromesyncpasswords",
        "keepass2android.keepass2android", "com.microsoft.authenticator", "org.keepassdx",
    )

    private val pemPrivateKey = Regex("-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----")
    private val vendorSecret = Regex(
        "(?i)(?:\\bgh[pousr]_[A-Za-z0-9_]{36,}\\b|\\bgithub_pat_[A-Za-z0-9_]{40,}\\b|\\bsk-(?:proj-)?[A-Za-z0-9_-]{32,}\\b|\\bxox[baprs]-[A-Za-z0-9-]{20,}\\b|\\b(?:api|access|refresh|secret)[_-]?token_[A-Za-z0-9_-]{24,}\\b)"
    )
    private val awsKey = Regex("\\b(?:AKIA|ASIA)[A-Z0-9]{16}\\b")
    private val jwtToken = Regex("\\beyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\b")
    private val labeledSecret = Regex(
        "(?i)\\b(?:api[_-]?key|secret[_-]?key|client[_-]?secret|access[_-]?token|refresh[_-]?token|auth[_-]?token|bearer)[\"']?\\s*[:=]\\s*[\"']?[A-Za-z0-9][A-Za-z0-9._~+/=-]{23,}"
    )

    private val urlPattern = Regex("^(?:https?://|www\\.)\\S+$", RegexOption.IGNORE_CASE)
    private val emailPattern = Regex("^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$")
    private val hexColorPattern = Regex("^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$")
    private val cssFuncColorPattern = Regex(
        "^(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color|color-mix|(?:repeating-)?(?:linear|radial|conic)-gradient)\\(.*\\)$",
        RegexOption.IGNORE_CASE,
    )
    private val unsafeCssToken = Regex("(?i)[;<>]|url\\s*\\(|expression\\s*\\(|javascript:|@import")
    private val pathPattern = Regex("^(?:/[^\\s/]+(?:/[^\\s/]+)*|[A-Za-z]:\\\\[^<>:\"|?*]+)$")

    fun isSystemSensitive(description: ClipDescription): Boolean =
        description.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false) == true

    fun isPasswordManager(sourcePackage: String?): Boolean = sourcePackage?.lowercase() in passwordManagers

    fun contentLooksSensitive(text: String): Boolean {
        if (text.length < 16) return false
        return pemPrivateKey.containsMatchIn(text) ||
            vendorSecret.containsMatchIn(text) ||
            awsKey.containsMatchIn(text) ||
            jwtToken.containsMatchIn(text) ||
            labeledSecret.containsMatchIn(text)
    }

    fun classifyTextSubKind(raw: String): String? {
        val text = raw.trim()
        if (text.isEmpty() || text.contains('\n')) return null
        if (isSafeCssColorOrGradient(text)) return "color"
        if (urlPattern.matches(text)) return "url"
        if (emailPattern.matches(text)) return "email"
        if (pathPattern.matches(text)) return "path"
        return null
    }

    fun isSafeCssColorOrGradient(raw: String): Boolean {
        val text = raw.trim()
        if (text.isEmpty() || text.length > 512) return false
        if (hexColorPattern.matches(text)) return true
        if (!cssFuncColorPattern.matches(text) || unsafeCssToken.containsMatchIn(text)) return false
        var depth = 0
        for (ch in text) {
            if (ch == '(') depth++
            else if (ch == ')') {
                depth--
                if (depth < 0) return false
            }
        }
        return depth == 0
    }
}
