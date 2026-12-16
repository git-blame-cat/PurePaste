package com.purepaste.app.ui

import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp

/** 移动端没有桌面悬停和上浮态，普通卡片与紧凑卡片共用轮廓。 */
internal object ClipboardCardAppearance {
    val shape = RoundedCornerShape(16.dp)
    fun surface(dark: Boolean) = if (dark) Color(0xFF262626) else Color.White
    fun elevation(dark: Boolean) = if (dark) 1.dp else 2.dp
    fun height(compact: Boolean) = if (compact) 118.dp else 208.dp
    fun headerHeight(compact: Boolean) = if (compact) 32.dp else 36.dp
    fun iconSize(compact: Boolean) = if (compact) 22.dp else 28.dp
    fun footerHeight(compact: Boolean) = if (compact) 26.dp else 28.dp

    fun fallbackGradient(kind: String, subKind: String?): Pair<Color, Color> = when {
        subKind == "url" -> Color(0xFF2B8FF7) to Color(0xFF1472F0)
        subKind == "color" -> Color(0xFFA855F7) to Color(0xFF7E22CE)
        subKind == "html" || subKind == "rtf" -> Color(0xFFF59E0B) to Color(0xFFD97706)
        kind == "image" -> Color(0xFF10B981) to Color(0xFF059669)
        kind == "files" -> Color(0xFFF97316) to Color(0xFFEA580C)
        else -> Color(0xFF3B82F6) to Color(0xFF2563EB)
    }
}
