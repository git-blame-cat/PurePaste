package com.purepaste.app.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color

@Immutable
internal data class PurePastePalette(
    val primary: Color,
    val success: Color,
    val warning: Color,
    val danger: Color,
    val muted: Color,
    val pageBg: Color,
    val surfaceBg: Color,
    val elevatedSurfaceBg: Color,
    val fieldBg: Color,
    val hairline: Color,
    val indigo: Color,
    val purple: Color,
    val teal: Color,
    val slate: Color,
)

/** 统一 Android 浅色/深色语义色盘，消除跨页面零散硬编码色值差异。 */
internal object PurePasteColors {
    private val Light = PurePastePalette(
        primary = Color(0xFF007AFF),
        success = Color(0xFF34C759),
        warning = Color(0xFFFF9500),
        danger = Color(0xFFFF3B30),
        muted = Color(0xFF8E8E93),
        pageBg = Color(0xFFF2F2F7),
        surfaceBg = Color.White,
        elevatedSurfaceBg = Color.White,
        fieldBg = Color(0xFFF2F2F7),
        hairline = Color(0xFF0F172A).copy(alpha = 0.07f),
        indigo = Color(0xFF5856D6),
        purple = Color(0xFFAF52DE),
        teal = Color(0xFF30B0C7),
        slate = Color(0xFF64748B),
    )

    private val Dark = PurePastePalette(
        primary = Color(0xFF0A84FF),
        success = Color(0xFF30D158),
        warning = Color(0xFFFF9F0A),
        danger = Color(0xFFFF453A),
        muted = Color(0xFF8E8E93),
        pageBg = Color(0xFF121212),
        surfaceBg = Color(0xFF262626),
        elevatedSurfaceBg = Color(0xFF1E1F24),
        fieldBg = Color(0xFF2C2C2E),
        hairline = Color.White.copy(alpha = 0.08f),
        indigo = Color(0xFF5E5CE6),
        purple = Color(0xFFBF5AF2),
        teal = Color(0xFF40C8E0),
        slate = Color(0xFF94A3B8),
    )

    @Composable
    fun current(dark: Boolean = isSystemInDarkTheme()): PurePastePalette = if (dark) Dark else Light
}

/** 统一格式化 6 位比对码为 `XXX XXX`。 */
internal fun formatSasCode(raw: String?): String {
    val clean = raw?.trim().orEmpty()
    return when {
        clean.isEmpty() -> "------"
        clean.length == 6 -> "${clean.take(3)} ${clean.drop(3)}"
        else -> clean
    }
}
