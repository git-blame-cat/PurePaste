package com.purepaste.app.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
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

/** 统一 Android 浅色/深色语义色盘、MaterialTheme 与画板色板，消除跨页面零散硬编码差异。 */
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

    val GroupColorPalette: List<String> = listOf(
        "#007AFF", "#34C759", "#FF9500", "#FF3B30",
        "#AF52DE", "#5856D6", "#00C7BE", "#FF2D55",
    )

    fun colorScheme(dark: Boolean): ColorScheme = if (dark) {
        darkColorScheme(
            primary = Color(0xFF0A84FF),
            onPrimary = Color.White,
            primaryContainer = Color(0xFF0A84FF).copy(alpha = 0.22f),
            onPrimaryContainer = Color(0xFF7CC0FF),
            secondary = Color(0xFF0A84FF),
            secondaryContainer = Color(0xFF1F2B3D),
            onSecondaryContainer = Color(0xFF8CC5FF),
            background = Color(0xFF121212),
            surface = Color(0xFF262626),
            surfaceContainerLow = Color(0xFF1C1C1E),
            surfaceContainer = Color(0xFF262626),
            surfaceContainerHigh = Color(0xFF2C2C2E),
            surfaceVariant = Color(0xFF2C2C2E),
            onSurface = Color(0xFFF3F5F8),
            onSurfaceVariant = Color(0xFF9AA3B2),
            outline = Color(0xFF3A3A3C),
            outlineVariant = Color(0xFF2C2C2E),
        )
    } else {
        lightColorScheme(
            primary = Color(0xFF007AFF),
            onPrimary = Color.White,
            primaryContainer = Color(0xFFE6F2FF),
            onPrimaryContainer = Color(0xFF005EC4),
            secondary = Color(0xFF007AFF),
            secondaryContainer = Color(0xFFE6F2FF),
            onSecondaryContainer = Color(0xFF0062CC),
            background = Color(0xFFF2F2F7),
            surface = Color.White,
            surfaceContainerLow = Color(0xFFF2F2F7),
            surfaceContainer = Color.White,
            surfaceContainerHigh = Color(0xFFE5E5EA),
            surfaceVariant = Color(0xFFE5E5EA),
            onSurface = Color(0xFF111827),
            onSurfaceVariant = Color(0xFF6B7280),
            outline = Color(0xFFD1D5DB),
            outlineVariant = Color(0xFFE5E7EB),
        )
    }

    @Composable
    fun current(dark: Boolean = isSystemInDarkTheme()): PurePastePalette = if (dark) Dark else Light
}

/** 主页与悬浮面板共用的原生浅色/深色主题壳。 */
@Composable
fun PurePasteTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    MaterialTheme(colorScheme = PurePasteColors.colorScheme(darkTheme), content = content)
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
