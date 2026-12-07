package com.purepaste.app.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.os.PersistableBundle
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.BuildConfig
import com.purepaste.app.clipboard.ClipboardCaptureController
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.AndroidRunMode
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.service.PurePasteOverlayService
import com.purepaste.app.storage.PeerWithStatus
import com.purepaste.app.sync.DiscoveredPeer
import com.purepaste.app.sync.PurePasteRuntime
import com.purepaste.app.update.AndroidRelease
import com.purepaste.app.update.AndroidUpdateClient
import com.purepaste.app.update.InstallerLaunchResult
import com.purepaste.app.update.UpdateCheckResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext


internal data class NumericPreset(val label: String, val value: Int)

internal data class NumericDialogRequest(
    val title: String,
    val unit: String,
    val currentValue: Int,
    val minValue: Int,
    val maxValue: Int,
    val zeroLabel: String? = null,
    val onConfirm: (Int) -> Unit,
)


// --- 精致紧凑共用控件 ---

@Composable
internal fun SectionDivider(borderColor: Color, startIndent: Dp = 12.dp) {
    HorizontalDivider(thickness = 0.5.dp, color = borderColor, modifier = Modifier.padding(start = startIndent))
}

@Composable
internal fun SettingsSectionCard(
    title: String,
    colors: PurePastePalette,
    content: @Composable ColumnScope.() -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Text(
            text = title,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.Medium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(start = 5.dp),
        )
        Surface(
            shape = RoundedCornerShape(14.dp),
            color = colors.surfaceBg,
            modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
        ) {
            Column(content = content)
        }
    }
}

@Composable
internal fun StatusPill(text: String, color: Color) {
    Surface(shape = CircleShape, color = color.copy(alpha = 0.13f)) {
        Row(
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(color))
            Text(text, fontSize = 11.sp, fontWeight = FontWeight.Medium, color = color, maxLines = 1, softWrap = false)
        }
    }
}

@Composable
internal fun ExpandableSectionHeader(
    title: String,
    summary: String,
    expanded: Boolean,
    onToggle: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onToggle)
            .padding(horizontal = 12.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
        Text(summary, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Icon(
            imageVector = if (expanded) LucideIcons.ChevronUp else LucideIcons.ChevronDown,
            contentDescription = if (expanded) "收起" else "展开",
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.size(16.dp),
        )
    }
}

@Composable
internal fun PresetNumericPickerRow(
    title: String,
    subtitle: String? = null,
    valueText: String,
    selectedValue: Int,
    presets: List<NumericPreset>,
    colors: PurePastePalette,
    enabled: Boolean = true,
    onSelectPreset: (Int) -> Unit,
    onOpenCustomDialog: () -> Unit,
) {
    val isCustom = remember(selectedValue, presets) { presets.none { it.value == selectedValue } }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.45f)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                if (!subtitle.isNullOrBlank()) {
                    Text(subtitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, lineHeight = 14.5.sp)
                }
            }
            Surface(
                shape = CircleShape,
                color = colors.primary.copy(alpha = 0.12f),
                modifier = Modifier
                    .clip(CircleShape)
                    .clickable(enabled = enabled, onClick = onOpenCustomDialog),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Text(
                        text = valueText,
                        fontSize = 11.5.sp,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.primary,
                    )
                    Icon(LucideIcons.Pencil, contentDescription = "输入自定义数值", tint = colors.primary, modifier = Modifier.size(11.dp))
                }
            }
        }
        LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            items(presets, key = { it.value }) { preset ->
                val active = preset.value == selectedValue
                Surface(
                    shape = CircleShape,
                    color = if (active) colors.primary else colors.fieldBg,
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable(enabled = enabled) { onSelectPreset(preset.value) },
                ) {
                    Text(
                        text = preset.label,
                        fontSize = 11.5.sp,
                        fontWeight = if (active) FontWeight.SemiBold else FontWeight.Medium,
                        color = if (active) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
                    )
                }
            }
            item(key = "custom") {
                Surface(
                    shape = CircleShape,
                    color = if (isCustom) colors.primary else colors.fieldBg,
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable(enabled = enabled, onClick = onOpenCustomDialog),
                ) {
                    Text(
                        text = "自定义…",
                        fontSize = 11.5.sp,
                        fontWeight = if (isCustom) FontWeight.SemiBold else FontWeight.Medium,
                        color = if (isCustom) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
                    )
                }
            }
        }
    }
}

@Composable
internal fun NumericInputDialog(
    request: NumericDialogRequest,
    colors: PurePastePalette,
    onDismiss: () -> Unit,
) {
    var draft by remember(request) { mutableStateOf(request.currentValue.toString()) }
    val parsed = draft.trim().toIntOrNull()
    val valid = parsed != null && parsed in request.minValue..request.maxValue

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(request.title, fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { next -> if (next.length <= 6 && next.all(Char::isDigit)) draft = next },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    suffix = { Text(request.unit) },
                    isError = draft.isNotEmpty() && !valid,
                    supportingText = {
                        val hint = buildString {
                            append("允许范围：${request.minValue} ~ ${request.maxValue} ${request.unit}")
                            request.zeroLabel?.let { append("（$it）") }
                        }
                        Text(hint, fontSize = 11.sp)
                    },
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val v = parsed ?: return@TextButton
                    request.onConfirm(v.coerceIn(request.minValue, request.maxValue))
                    onDismiss()
                },
                enabled = valid,
            ) { Text("确定", color = if (valid) colors.primary else colors.muted) }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

@Composable
internal fun DangerActionRow(
    title: String,
    subtitle: String,
    buttonText: String,
    isDestructive: Boolean,
    colors: PurePastePalette,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium)
            Text(subtitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, lineHeight = 15.sp)
        }
        OutlinedButton(
            onClick = onClick,
            enabled = enabled,
            shape = CircleShape,
            colors = ButtonDefaults.outlinedButtonColors(
                contentColor = if (isDestructive) colors.danger else colors.primary,
            ),
            contentPadding = PaddingValues(horizontal = 11.dp, vertical = 0.dp),
            modifier = Modifier.height(32.dp),
        ) {
            Text(buttonText, fontSize = 11.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, softWrap = false)
        }
    }
}

@Composable
internal fun SettingsEntryRow(
    icon: ImageVector,
    iconBg: Color,
    title: String,
    subtitle: String,
    badge: String? = null,
    badgeColor: Color = PurePasteColors.current().primary,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Box(
            modifier = Modifier.size(32.dp).clip(RoundedCornerShape(9.dp)).background(iconBg),
            contentAlignment = Alignment.Center,
        ) {
            Icon(icon, null, tint = Color.White, modifier = Modifier.size(16.dp))
        }
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.5.dp)) {
            Text(title, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(subtitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        badge?.let {
            Surface(shape = CircleShape, color = badgeColor.copy(alpha = 0.12f)) {
                Text(it, fontSize = 10.5.sp, fontWeight = FontWeight.Medium, color = badgeColor, modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp))
            }
        }
        Icon(LucideIcons.ChevronRight, null, tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.55f), modifier = Modifier.size(16.dp))
    }
}

/** 整行可点击切换开关行（内置 Role.Switch 无障碍语义，内部 PureSwitch 关闭独立点击防双触发）。 */
@Composable
internal fun SettingsSwitchRow(
    title: String,
    subtitle: String?,
    checked: Boolean,
    enabled: Boolean = true,
    onCheckedChange: (Boolean) -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.45f)
            .toggleable(
                value = checked,
                enabled = enabled,
                role = Role.Switch,
                onValueChange = onCheckedChange,
            )
            .padding(horizontal = 12.dp, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.5.dp)) {
            Text(title, fontSize = 13.5.sp, fontWeight = FontWeight.Medium)
            if (!subtitle.isNullOrBlank()) {
                Text(subtitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2, lineHeight = 14.5.sp)
            }
        }
        Spacer(Modifier.width(10.dp))
        PureSwitch(checked = checked, enabled = enabled, interactive = false, onCheckedChange = {})
    }
}

@Composable
internal fun SettingsSliderRow(
    title: String,
    valueLabel: String,
    value: Float,
    range: ClosedFloatingPointRange<Float>,
    enabled: Boolean = true,
    onValueChange: (Float) -> Unit,
) {
    val colors = PurePasteColors.current()
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.45f)
            .padding(horizontal = 12.dp, vertical = 9.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
            Text(valueLabel, fontSize = 11.5.sp, fontFamily = FontFamily.Monospace, color = colors.primary, fontWeight = FontWeight.SemiBold)
        }
        CompactSlider(value = value.coerceIn(range.start, range.endInclusive), range = range, enabled = enabled, onValueChange = onValueChange)
    }
}

/** 精致纤细的开关（42×24dp）。 */
@Composable
fun PureSwitch(
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    interactive: Boolean = true,
) {
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val trackColor by animateColorAsState(
        targetValue = if (checked) colors.primary else if (dark) Color(0xFF353B48) else Color(0xFFD6DCE6),
        label = "switchTrack",
    )
    val thumbOffset by animateDpAsState(
        targetValue = if (checked) 18.dp else 0.dp,
        label = "switchThumb",
    )
    Box(
        modifier = modifier
            .size(width = 42.dp, height = 24.dp)
            .clip(CircleShape)
            .background(trackColor)
            .then(
                if (interactive) {
                    Modifier.clickable(
                        enabled = enabled,
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                    ) { onCheckedChange(!checked) }
                } else {
                    Modifier
                },
            )
            .padding(2.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            modifier = Modifier
                .offset(x = thumbOffset)
                .size(20.dp)
                .shadow(1.5.dp, CircleShape)
                .clip(CircleShape)
                .background(Color.White),
        )
    }
}

/** 纤细精致的 4dp 轨道 + 16dp 圆形滑块。 */
@Composable
internal fun CompactSlider(
    value: Float,
    range: ClosedFloatingPointRange<Float>,
    onValueChange: (Float) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
) {
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val density = LocalDensity.current
    var widthPx by remember { mutableIntStateOf(1) }
    val span = (range.endInclusive - range.start).coerceAtLeast(0.0001f)
    val fraction = ((value - range.start) / span).coerceIn(0f, 1f)
    val trackBg = if (dark) Color(0xFF2D3340) else Color(0xFFE5EAF2)

    fun updateFromX(x: Float) {
        if (!enabled) return
        val ratio = (x / widthPx.coerceAtLeast(1)).coerceIn(0f, 1f)
        onValueChange(range.start + ratio * span)
    }

    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(26.dp)
            .onSizeChanged { widthPx = it.width.coerceAtLeast(1) }
            .then(
                if (enabled) {
                    Modifier
                        .pointerInput(range, enabled) {
                            detectTapGestures { offset -> updateFromX(offset.x) }
                        }
                        .pointerInput(range, enabled) {
                            detectHorizontalDragGestures { change, _ ->
                                change.consume()
                                updateFromX(change.position.x)
                            }
                        }
                } else Modifier,
            ),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(4.dp)
                .clip(CircleShape)
                .background(trackBg),
        ) {
            Box(
                modifier = Modifier
                    .fillMaxWidth(fraction)
                    .fillMaxHeight()
                    .clip(CircleShape)
                    .background(colors.primary),
            )
        }
        val thumbSizePx = with(density) { 16.dp.toPx() }
        val usablePx = (widthPx - thumbSizePx).coerceAtLeast(0f)
        val offsetDp = with(density) { (usablePx * fraction).toDp() }
        Box(
            modifier = Modifier
                .offset(x = offsetDp)
                .size(16.dp)
                .shadow(2.dp, CircleShape)
                .clip(CircleShape)
                .background(Color.White)
                .border(1.5.dp, colors.primary, CircleShape),
        )
    }
}

/** 一体式圆角分段胶囊栏（等宽、不折行）。 */
@Composable
internal fun SegmentedPillBar(
    options: List<Pair<String, String>>,
    selectedKey: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onSelect: (String) -> Unit,
) {
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val trackBg = if (dark) Color(0xFF2C2C2E) else Color(0xFFE5E5EA)
    val activeBg = if (dark) Color(0xFF3A3A3C) else Color.White

    Row(
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(trackBg)
            .padding(3.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        options.forEach { (key, label) ->
            val selected = key == selectedKey
            Box(
                modifier = Modifier
                    .weight(1f)
                    .height(30.dp)
                    .then(if (selected) Modifier.shadow(1.dp, RoundedCornerShape(8.dp)) else Modifier)
                    .clip(RoundedCornerShape(8.dp))
                    .background(if (selected) activeBg else Color.Transparent)
                    .clickable(enabled = enabled) { onSelect(key) },
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    fontSize = 11.5.sp,
                    fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                    color = if (selected) colors.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    softWrap = false,
                )
            }
        }
    }
}

/** 带顶部清晰字段标签的紧凑输入框（支持尾部操作按钮，明文输入）。 */
@Composable
internal fun LabeledInputField(
    label: String,
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    singleLine: Boolean = true,
    trailing: (@Composable () -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    Column(modifier = modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(
            text = label,
            fontSize = 11.5.sp,
            fontWeight = FontWeight.Medium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        CompactInputField(
            value = value,
            onValueChange = onValueChange,
            placeholder = placeholder,
            singleLine = singleLine,
            trailing = trailing,
        )
    }
}

/** 紧凑圆角输入框（40dp 高，支持尾部图标按钮）。 */
@Composable
internal fun CompactInputField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    singleLine: Boolean = true,
    trailing: (@Composable () -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val dark = isSystemInDarkTheme()
    val colors = PurePasteColors.current(dark)
    val border = if (dark) Color.White.copy(alpha = 0.10f) else Color(0xFFCBD5E1).copy(alpha = 0.75f)

    Row(
        modifier = modifier
            .fillMaxWidth()
            .then(if (singleLine) Modifier.height(40.dp) else Modifier.heightIn(min = 68.dp))
            .clip(RoundedCornerShape(10.dp))
            .background(colors.fieldBg)
            .border(0.75.dp, border, RoundedCornerShape(10.dp))
            .padding(
                start = 11.dp,
                end = if (trailing != null) 2.dp else 11.dp,
                top = if (singleLine) 0.dp else 9.dp,
                bottom = if (singleLine) 0.dp else 9.dp,
            ),
        verticalAlignment = if (singleLine) Alignment.CenterVertically else Alignment.Top,
    ) {
        Box(
            modifier = Modifier.weight(1f),
            contentAlignment = if (singleLine) Alignment.CenterStart else Alignment.TopStart,
        ) {
            if (value.isEmpty()) {
                Text(
                    text = placeholder,
                    fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f),
                    maxLines = if (singleLine) 1 else 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                singleLine = singleLine,
                textStyle = TextStyle(fontSize = 12.5.sp, color = MaterialTheme.colorScheme.onSurface, lineHeight = 17.sp),
                cursorBrush = SolidColor(colors.primary),
                modifier = Modifier.fillMaxWidth(),
            )
        }
        trailing?.invoke()
    }
}

@Composable
internal fun CompactPrimaryButton(
    text: String,
    enabled: Boolean = true,
    height: Dp = 32.dp,
    modifier: Modifier = Modifier,
    onClick: () -> Unit,
) {
    val colors = PurePasteColors.current()
    Button(
        onClick = onClick,
        enabled = enabled,
        shape = CircleShape,
        colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 0.dp),
        modifier = modifier.height(height),
    ) {
        Text(text, fontSize = 12.sp, fontWeight = FontWeight.Medium, maxLines = 1, softWrap = false)
    }
}

@Composable
internal fun CompactOutlinedButton(
    text: String,
    enabled: Boolean = true,
    height: Dp = 32.dp,
    modifier: Modifier = Modifier,
    onClick: () -> Unit,
) {
    OutlinedButton(
        onClick = onClick,
        enabled = enabled,
        shape = CircleShape,
        contentPadding = PaddingValues(horizontal = 11.dp, vertical = 0.dp),
        modifier = modifier.height(height),
    ) {
        Text(text, fontSize = 12.sp, fontWeight = FontWeight.Medium, maxLines = 1, softWrap = false)
    }
}

internal fun formatLimitMbLabel(mb: Int, zeroText: String): String = when {
    mb <= 0 -> zeroText
    mb >= 1024 && mb % 1024 == 0 -> "${mb / 1024} GB"
    else -> "$mb MB"
}

internal fun formatStoragePercent(percent: Double, bytes: Long): String = when {
    bytes <= 0L || percent <= 0.0 -> "0%"
    percent < 0.1 -> "<0.1%"
    percent < 10.0 -> String.format(java.util.Locale.US, "%.1f%%", percent)
    else -> "${Math.round(percent)}%"
}
