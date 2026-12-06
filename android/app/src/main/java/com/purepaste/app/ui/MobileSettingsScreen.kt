package com.purepaste.app.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PersistableBundle
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateDpAsState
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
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
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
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
import java.io.File

internal enum class SettingsDetail(val title: String) {
    GESTURE("悬浮手势与保活"),
    CAPTURE("采集与隐私保护"),
    INTERACTION("内容与交互"),
    STORAGE("历史保留与存储"),
    SYNC("多端同步与设备"),
    ABOUT("更新与关于"),
}

/**
 * 紧凑精致的双层分组设置页（对齐 iOS / EcoPaste 原生视觉比例与完整运行时联动）：
 * 全量使用纤细 PureSwitch、CompactSlider、SegmentedPillBar，所有父子控件支持启用态联动与确认保护。
 */
@Composable
internal fun MobileSettingsScreen(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    initialDetail: SettingsDetail? = null,
    onOpenPermissions: () -> Unit,
    onOpenScanner: () -> Unit,
    onPairDiscoveredPeer: (DiscoveredPeer) -> Unit,
    onPairWithPayload: (String) -> Unit,
    pairingBusy: Boolean,
    onShowOverlayNow: () -> Unit,
    onKeepAliveChanged: (Boolean) -> Unit,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val dark = isSystemInDarkTheme()
    val prefGen by preferences.generation.collectAsState()
    val permStatus by AndroidModeManager.snapshot.collectAsState()

    var detail by remember(initialDetail) { mutableStateOf(initialDetail) }
    var storageTotalText by remember { mutableStateOf("计算中…") }
    var storageDetail by remember { mutableStateOf<Map<String, Long>>(emptyMap()) }
    var showResetDialog by remember { mutableStateOf(false) }

    fun reloadStorage() {
        scope.launch {
            val map = withContext(Dispatchers.IO) {
                mapOf(
                    "数据库" to (context.getDatabasePath("purepaste.db").length()),
                    "图片与文件" to dirSize(File(context.filesDir, "clipboard-content")),
                    "缩略图" to dirSize(File(context.cacheDir, "thumbnails")),
                    "应用图标" to dirSize(File(context.filesDir, "app-icons")),
                    "云端预览缓存" to dirSize(File(context.cacheDir, "cloud-preview")),
                )
            }
            storageDetail = map
            storageTotalText = formatBytesCompact(map.values.sum())
        }
    }

    LaunchedEffect(Unit) { reloadStorage() }

    BackHandler {
        if (detail != null) detail = null else onBack()
    }

    val pageBg = if (dark) Color(0xFF121212) else Color(0xFFF2F2F7)
    val cardBg = if (dark) Color(0xFF262626) else Color.White
    val borderColor = if (dark) Color.White.copy(alpha = 0.08f) else Color(0xFF0F172A).copy(alpha = 0.06f)

    Scaffold(
        containerColor = pageBg,
        topBar = {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .statusBarsPadding()
                    .height(46.dp)
                    .padding(horizontal = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = { if (detail != null) detail = null else onBack() }, modifier = Modifier.size(38.dp)) {
                    Icon(LucideIcons.ArrowLeft, contentDescription = "返回", modifier = Modifier.size(20.dp))
                }
                Text(
                    text = detail?.title ?: "偏好设置",
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold,
                )
            }
        },
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 14.dp, vertical = 6.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            when (detail) {
                null -> {
                    SettingsSectionCard("系统与权限", cardBg, borderColor) {
                        val modeBadge = when {
                            !permStatus.modeSelected -> "待配置" to Color(0xFFFF9500)
                            permStatus.mode == AndroidRunMode.FULL -> "完整模式" to Color(0xFF007AFF)
                            else -> "基础模式" to Color(0xFF34C759)
                        }
                        SettingsEntryRow(
                            icon = LucideIcons.ShieldCheck,
                            iconBg = Color(0xFF007AFF),
                            title = "运行模式与系统权限",
                            subtitle = "Root 完整模式 / 基础模式与权限状态",
                            badge = modeBadge.first,
                            badgeColor = modeBadge.second,
                            onClick = onOpenPermissions,
                        )
                        SectionDivider(borderColor, startIndent = 52.dp)
                        SettingsEntryRow(
                            icon = LucideIcons.HandPointer,
                            iconBg = Color(0xFF5856D6),
                            title = "悬浮手势与保活",
                            subtitle = "触发区尺寸、弹窗高度与后台保活",
                            onClick = { detail = SettingsDetail.GESTURE },
                        )
                    }

                    SettingsSectionCard("常规设置", cardBg, borderColor) {
                        SettingsEntryRow(
                            icon = LucideIcons.Shield,
                            iconBg = Color(0xFF34C759),
                            title = "采集与隐私保护",
                            subtitle = "采集类型、应用黑名单与敏感脱敏",
                            onClick = { detail = SettingsDetail.CAPTURE },
                        )
                        SectionDivider(borderColor, startIndent = 52.dp)
                        SettingsEntryRow(
                            icon = LucideIcons.SlidersHorizontal,
                            iconBg = Color(0xFFFF9500),
                            title = "内容与交互",
                            subtitle = "纯文本粘贴、自定义分组与删除保护",
                            onClick = { detail = SettingsDetail.INTERACTION },
                        )
                        SectionDivider(borderColor, startIndent = 52.dp)
                        SettingsEntryRow(
                            icon = LucideIcons.HardDrive,
                            iconBg = Color(0xFFAF52DE),
                            title = "历史保留与存储",
                            subtitle = "保留时长、水位线清理与本地缓存",
                            badge = storageTotalText,
                            badgeColor = Color(0xFF64748B),
                            onClick = { detail = SettingsDetail.STORAGE; reloadStorage() },
                        )
                    }

                    SettingsSectionCard("多端同步", cardBg, borderColor) {
                        val syncOn = remember(prefGen) { preferences.boolean("sync_enabled", true) }
                        SettingsEntryRow(
                            icon = LucideIcons.RefreshCw,
                            iconBg = Color(0xFF0A84FF),
                            title = "多端同步与设备管理",
                            subtitle = "设备名、局域网直连与 Go Hub",
                            badge = if (syncOn) "已开启" else "已关闭",
                            badgeColor = if (syncOn) Color(0xFF34C759) else Color(0xFF8E8E93),
                            onClick = { detail = SettingsDetail.SYNC },
                        )
                    }

                    SettingsSectionCard("其他", cardBg, borderColor) {
                        SettingsEntryRow(
                            icon = LucideIcons.Info,
                            iconBg = Color(0xFF64748B),
                            title = "更新与关于",
                            subtitle = "版本信息与安装包直装更新",
                            badge = "v${BuildConfig.VERSION_NAME}",
                            badgeColor = Color(0xFF007AFF),
                            onClick = { detail = SettingsDetail.ABOUT },
                        )
                        SectionDivider(borderColor, startIndent = 52.dp)
                        SettingsEntryRow(
                            icon = LucideIcons.RotateCcw,
                            iconBg = Color(0xFFFF3B30),
                            title = "重置偏好设置",
                            subtitle = "恢复默认配置，不删除剪贴板历史",
                            onClick = { showResetDialog = true },
                        )
                    }
                }

                SettingsDetail.GESTURE -> GestureSettingsDetail(preferences, prefGen, cardBg, borderColor, onShowOverlayNow, onKeepAliveChanged)
                SettingsDetail.CAPTURE -> CaptureSettingsDetail(runtime, preferences, prefGen, cardBg, borderColor)
                SettingsDetail.INTERACTION -> InteractionSettingsDetail(runtime, preferences, prefGen, cardBg, borderColor)
                SettingsDetail.STORAGE -> StorageSettingsDetail(runtime, preferences, prefGen, storageDetail, cardBg, borderColor, ::reloadStorage)
                SettingsDetail.SYNC -> SyncSettingsDetail(runtime, preferences, prefGen, cardBg, borderColor, onOpenScanner, onPairDiscoveredPeer, onPairWithPayload, pairingBusy)
                SettingsDetail.ABOUT -> AboutSettingsDetail(preferences, prefGen, cardBg, borderColor)
            }
            Spacer(Modifier.height(14.dp))
        }
    }

    if (showResetDialog) {
        AlertDialog(
            onDismissRequest = { showResetDialog = false },
            title = { Text("重置偏好设置", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("仅将界面与行为偏好恢复为默认值，不会删除剪贴板历史或同步密钥。", fontSize = 13.sp) },
            confirmButton = {
                TextButton(onClick = {
                    preferences.resetUiPreferences()
                    onKeepAliveChanged(true)
                    AndroidModeManager.ensureOverlayService(context)
                    scope.launch { runtime.reapplyPreferencesAfterReset() }
                    showResetDialog = false
                    Toast.makeText(context, "偏好设置已重置并即时生效", Toast.LENGTH_SHORT).show()
                }) { Text("重置", color = Color(0xFFFF3B30), fontSize = 13.sp) }
            },
            dismissButton = { TextButton(onClick = { showResetDialog = false }) { Text("取消", fontSize = 13.sp) } },
        )
    }
}

@Composable
private fun GestureSettingsDetail(
    preferences: PurePastePreferences,
    prefGen: Int,
    cardBg: Color,
    borderColor: Color,
    onShowOverlayNow: () -> Unit,
    onKeepAliveChanged: (Boolean) -> Unit,
) {
    val context = LocalContext.current
    val runMode = AndroidModeManager.currentMode(context)
    val gestureEnabled = remember(prefGen) { preferences.boolean(PurePastePreferences.OVERLAY_GESTURE, false) }
    val hideHandle = remember(prefGen, runMode) { preferences.hideOverlayHandle(runMode) }
    val keepAlive = remember(prefGen) { preferences.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true) }
    var heightPct by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.OVERLAY_HEIGHT, 64).coerceIn(35, 90)) }
    var leftW by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.LEFT_TRIGGER_WIDTH, 109).coerceIn(0, 180)) }
    var leftH by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.LEFT_TRIGGER_HEIGHT, 18).coerceIn(0, 96)) }
    var rightW by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.RIGHT_TRIGGER_WIDTH, 106).coerceIn(0, 180)) }
    var rightH by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.RIGHT_TRIGGER_HEIGHT, 18).coerceIn(0, 96)) }

    LaunchedEffect(gestureEnabled) {
        if (gestureEnabled) {
            PurePasteOverlayService.previewTriggerZones(context, 2_400L)
        }
    }
    DisposableEffect(Unit) {
        onDispose { PurePasteOverlayService.clearTriggerZonePreview() }
    }

    SettingsSectionCard("开关与保活", cardBg, borderColor) {
        SettingsSwitchRow("启用悬浮手势唤起", "底角上滑（完整模式）或侧边轻触呼出", gestureEnabled) {
            preferences.putBoolean(PurePastePreferences.OVERLAY_GESTURE, it)
            AndroidModeManager.reconcileBackgroundServices(context)
            if (it) PurePasteOverlayService.previewTriggerZones(context, 2_400L)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow(
            title = "隐藏悬浮指示条",
            subtitle = "平时隐藏视觉色块，调节滑块时仍实时高亮预览",
            checked = hideHandle,
            enabled = gestureEnabled,
        ) {
            preferences.putBoolean(PurePastePreferences.HIDE_OVERLAY_HANDLE, it)
            if (it) PurePasteOverlayService.clearTriggerZonePreview()
            AndroidModeManager.ensureOverlayService(context)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("后台常驻保活", "保持同步与手势在线（关闭系统通知可零常驻栏静默保活）", keepAlive) {
            preferences.putBoolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, it)
            onKeepAliveChanged(it)
            AndroidModeManager.reconcileBackgroundServices(context)
        }
    }

    SettingsSectionCard(
        title = if (runMode == AndroidRunMode.FULL) "面板高度与底角触发区（完整模式）" else "面板高度与侧边触发条（基础模式）",
        cardBg = cardBg,
        borderColor = borderColor,
    ) {
        SettingsSliderRow("弹窗高度占比", "$heightPct%", heightPct.toFloat(), 35f..90f) {
            heightPct = it.toInt()
            preferences.putInt(PurePastePreferences.OVERLAY_HEIGHT, heightPct)
            PurePasteOverlayService.notifyConfigChanged(context, restartMonitor = true)
        }
        if (runMode == AndroidRunMode.FULL) {
            SectionDivider(borderColor)
            SettingsSliderRow("左下触发区宽度", "${leftW}dp", leftW.toFloat(), 0f..180f, enabled = gestureEnabled) {
                leftW = it.toInt()
                preferences.putInt(PurePastePreferences.LEFT_TRIGGER_WIDTH, leftW)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(borderColor)
            SettingsSliderRow("左下触发区高度", "${leftH}dp", leftH.toFloat(), 0f..96f, enabled = gestureEnabled) {
                leftH = it.toInt()
                preferences.putInt(PurePastePreferences.LEFT_TRIGGER_HEIGHT, leftH)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(borderColor)
            SettingsSliderRow("右下触发区宽度", "${rightW}dp", rightW.toFloat(), 0f..180f, enabled = gestureEnabled) {
                rightW = it.toInt()
                preferences.putInt(PurePastePreferences.RIGHT_TRIGGER_WIDTH, rightW)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(borderColor)
            SettingsSliderRow("右下触发区高度", "${rightH}dp", rightH.toFloat(), 0f..96f, enabled = gestureEnabled) {
                rightH = it.toInt()
                preferences.putInt(PurePastePreferences.RIGHT_TRIGGER_HEIGHT, rightH)
                PurePasteOverlayService.previewTriggerZones(context)
            }
        } else {
            var sideW by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.TRIGGER_WIDTH, 18).coerceIn(10, 40)) }
            var sideH by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.TRIGGER_HEIGHT, 110).coerceIn(48, 260)) }
            val sideEdge = remember(prefGen) { preferences.string(PurePastePreferences.TRIGGER_EDGE, "right") }
            SectionDivider(borderColor)
            Row(
                modifier = Modifier.fillMaxWidth().alpha(if (gestureEnabled) 1f else 0.45f).padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("侧边触发位置", fontSize = 13.sp, modifier = Modifier.weight(1f))
                SegmentedPillBar(
                    options = listOf("left" to "左侧", "right" to "右侧"),
                    selectedKey = sideEdge,
                    enabled = gestureEnabled,
                    onSelect = {
                        preferences.putString(PurePastePreferences.TRIGGER_EDGE, it)
                        PurePasteOverlayService.previewTriggerZones(context)
                    },
                )
            }
            SectionDivider(borderColor)
            SettingsSliderRow("侧边悬浮条宽度", "${sideW}dp", sideW.toFloat(), 10f..40f, enabled = gestureEnabled) {
                sideW = it.toInt(); preferences.putInt(PurePastePreferences.TRIGGER_WIDTH, sideW)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(borderColor)
            SettingsSliderRow("侧边悬浮条高度", "${sideH}dp", sideH.toFloat(), 48f..260f, enabled = gestureEnabled) {
                sideH = it.toInt(); preferences.putInt(PurePastePreferences.TRIGGER_HEIGHT, sideH)
                PurePasteOverlayService.previewTriggerZones(context)
            }
        }
    }

    Button(
        onClick = onShowOverlayNow,
        shape = CircleShape,
        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
        contentPadding = PaddingValues(vertical = 0.dp),
        modifier = Modifier.fillMaxWidth().height(38.dp),
    ) { Text("立即预览悬浮剪贴板面板", fontSize = 13.sp, fontWeight = FontWeight.Medium) }
}

@Composable
private fun CaptureSettingsDetail(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    prefGen: Int,
    cardBg: Color,
    borderColor: Color,
) {
    val context = LocalContext.current
    val capText = remember(prefGen) { preferences.boolean(PurePastePreferences.CAPTURE_TEXT, true) }
    val capHtml = remember(prefGen) { preferences.boolean(PurePastePreferences.CAPTURE_HTML, true) }
    val capRtf = remember(prefGen) { preferences.boolean(PurePastePreferences.CAPTURE_RTF, true) }
    val capImage = remember(prefGen) { preferences.boolean(PurePastePreferences.CAPTURE_IMAGE, true) }
    val capFiles = remember(prefGen) { preferences.boolean(PurePastePreferences.CAPTURE_FILES, true) }
    val captureOrderRaw = remember(prefGen) { preferences.string(PurePastePreferences.CAPTURE_ORDER, "files,image,html,rtf,text") }
    val captureOrder = remember(captureOrderRaw) {
        val base = listOf("files", "image", "html", "rtf", "text")
        val parsed = captureOrderRaw.split(",").map { it.trim() }.filter { it in base }.distinct()
        parsed + base.filterNot { it in parsed }
    }
    val collectSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.COLLECT_SECRETS, false) }
    val redactSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.REDACT_SECRETS, true) }
    val syncSensitive = remember(prefGen) { preferences.boolean(PurePastePreferences.SYNC_SENSITIVE, false) }
    var maxTextMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.MAX_TEXT_MB, 4)) }
    var maxImageMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.MAX_IMAGE_MB, 100)) }

    val sourceApps by runtime.sourceApps.collectAsState(initial = emptyList())
    val excludedPackages = remember(prefGen) {
        preferences.string(PurePastePreferences.IGNORED_APPS, "")
            .split(',')
            .map(String::trim)
            .filter(String::isNotEmpty)
            .distinct()
    }
    var addPkgDraft by remember { mutableStateOf("") }

    fun saveExcluded(next: List<String>) {
        preferences.putString(PurePastePreferences.IGNORED_APPS, next.distinct().joinToString(","))
    }

    fun resolveAppLabel(pkg: String): String {
        sourceApps.firstOrNull { it.id == pkg }?.name?.takeIf(String::isNotBlank)?.let { return it }
        return runCatching {
            val info = context.packageManager.getApplicationInfo(pkg, 0)
            context.packageManager.getApplicationLabel(info).toString().takeIf(String::isNotBlank)
        }.getOrNull() ?: pkg
    }

    SettingsSectionCard("采集类型", cardBg, borderColor) {
        SettingsSwitchRow("纯文本", null, capText) { preferences.putBoolean(PurePastePreferences.CAPTURE_TEXT, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("HTML 富文本", null, capHtml) { preferences.putBoolean(PurePastePreferences.CAPTURE_HTML, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("RTF 富文本", null, capRtf) { preferences.putBoolean(PurePastePreferences.CAPTURE_RTF, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("图片", null, capImage) { preferences.putBoolean(PurePastePreferences.CAPTURE_IMAGE, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("文件", null, capFiles) { preferences.putBoolean(PurePastePreferences.CAPTURE_FILES, it) }
    }

    SettingsSectionCard("多格式并存采集优先级", cardBg, borderColor) {
        val kindLabels = mapOf("files" to "文件", "image" to "图片", "html" to "HTML 富文本", "rtf" to "RTF 富文本", "text" to "纯文本")
        captureOrder.forEachIndexed { idx, kind ->
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("${idx + 1}. ${kindLabels[kind] ?: kind}", fontSize = 13.sp, modifier = Modifier.weight(1f))
                IconButton(
                    onClick = {
                        if (idx > 0) {
                            val next = captureOrder.toMutableList()
                            next.add(idx - 1, next.removeAt(idx))
                            preferences.putString(PurePastePreferences.CAPTURE_ORDER, next.joinToString(","))
                        }
                    },
                    enabled = idx > 0,
                    modifier = Modifier.size(30.dp),
                ) { Icon(LucideIcons.ChevronUp, "上移", modifier = Modifier.size(18.dp)) }
                IconButton(
                    onClick = {
                        if (idx < captureOrder.lastIndex) {
                            val next = captureOrder.toMutableList()
                            next.add(idx + 1, next.removeAt(idx))
                            preferences.putString(PurePastePreferences.CAPTURE_ORDER, next.joinToString(","))
                        }
                    },
                    enabled = idx < captureOrder.lastIndex,
                    modifier = Modifier.size(30.dp),
                ) { Icon(LucideIcons.ChevronDown, "下移", modifier = Modifier.size(18.dp)) }
            }
            if (idx < captureOrder.lastIndex) SectionDivider(borderColor)
        }
    }

    SettingsSectionCard("体积上限（0 表示不限）", cardBg, borderColor) {
        SettingsSliderRow("文本最大收录", if (maxTextMb == 0) "不限" else "$maxTextMb MB", maxTextMb.toFloat(), 0f..50f) {
            maxTextMb = it.toInt(); preferences.putInt(PurePastePreferences.MAX_TEXT_MB, maxTextMb)
        }
        SectionDivider(borderColor)
        SettingsSliderRow("图片最大收录", if (maxImageMb == 0) "不限" else "$maxImageMb MB", maxImageMb.toFloat(), 0f..300f) {
            maxImageMb = it.toInt(); preferences.putInt(PurePastePreferences.MAX_IMAGE_MB, maxImageMb)
        }
    }

    SettingsSectionCard("隐私与敏感内容保护", cardBg, borderColor) {
        SettingsSwitchRow("收录系统敏感标记与密钥", "关闭时自动跳过密码管理器、私钥与 Token", collectSecrets) {
            preferences.putBoolean(PurePastePreferences.COLLECT_SECRETS, it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("敏感内容脱敏展示", "列表中默认遮罩，点击临时查看", redactSecrets) {
            preferences.putBoolean(PurePastePreferences.REDACT_SECRETS, it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("允许跨端同步敏感内容", "默认关闭，保护密钥仅留本机", syncSensitive) {
            preferences.putBoolean(PurePastePreferences.SYNC_SENSITIVE, it)
        }
    }

    SettingsSectionCard("排除来源应用（不采集这些应用复制的内容）", cardBg, borderColor) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (excludedPackages.isEmpty()) {
                Text("尚未添加排除应用", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            } else {
                excludedPackages.forEach { pkg ->
                    val label = remember(pkg, sourceApps) { resolveAppLabel(pkg) }
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f))
                            .padding(horizontal = 10.dp, vertical = 7.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(LucideIcons.Smartphone, null, tint = Color(0xFF007AFF), modifier = Modifier.size(16.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(label, fontSize = 12.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (label != pkg) {
                                Text(pkg, fontSize = 10.5.sp, fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                        IconButton(
                            onClick = { saveExcluded(excludedPackages.filterNot { it == pkg }) },
                            modifier = Modifier.size(26.dp),
                        ) {
                            Icon(LucideIcons.X, contentDescription = "移除", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(15.dp))
                        }
                    }
                }
            }

            val candidates = remember(sourceApps, excludedPackages) {
                sourceApps.filter { it.platform == "android" && it.id !in excludedPackages }
            }
            if (candidates.isNotEmpty()) {
                Text("从最近收录的应用快速添加", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(candidates, key = { it.id }) { app ->
                        Surface(
                            shape = CircleShape,
                            color = Color(0xFF007AFF).copy(alpha = 0.10f),
                            modifier = Modifier.clip(CircleShape).clickable {
                                saveExcluded(excludedPackages + app.id)
                                Toast.makeText(context, "已排除 ${app.name}", Toast.LENGTH_SHORT).show()
                            },
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Icon(LucideIcons.Plus, null, tint = Color(0xFF007AFF), modifier = Modifier.size(13.dp))
                                Text(app.name, fontSize = 11.5.sp, color = Color(0xFF007AFF), fontWeight = FontWeight.Medium)
                            }
                        }
                    }
                }
            }

            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                CompactInputField(
                    value = addPkgDraft,
                    onValueChange = { addPkgDraft = it },
                    placeholder = "手动输入包名（如 com.eg.android.AlipayGphone）",
                    modifier = Modifier.weight(1f),
                )
                CompactPrimaryButton("添加", enabled = addPkgDraft.isNotBlank()) {
                    val clean = addPkgDraft.trim()
                    if (clean.isNotEmpty()) {
                        saveExcluded(excludedPackages + clean)
                        addPkgDraft = ""
                    }
                }
            }
        }
    }
}

@Composable
private fun InteractionSettingsDetail(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    prefGen: Int,
    cardBg: Color,
    borderColor: Color,
) {
    val groups by runtime.groups.collectAsState(initial = emptyList())
    var showGroupManager by remember { mutableStateOf(false) }

    val copyPlain = remember(prefGen) { preferences.boolean(PurePastePreferences.COPY_PLAIN, false) }
    val pastePlain = remember(prefGen) { preferences.boolean(PurePastePreferences.PASTE_PLAIN, false) }
    val pastePath = remember(prefGen) { preferences.boolean(PurePastePreferences.PASTE_FILES_AS_PATH, false) }
    val updateOnReuse = remember(prefGen) { preferences.boolean(PurePastePreferences.UPDATE_ON_REUSE, false) }
    val autoFavorite = remember(prefGen) { preferences.boolean(PurePastePreferences.AUTO_FAVORITE, false) }
    val deleteConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_CONFIRM, true) }
    val delFav = remember(prefGen) { preferences.boolean(PurePastePreferences.ALLOW_DELETE_FAVORITE, false) }
    val delFavOnly = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_FAVORITE_ONLY_IN_FAVORITE, true) }
    val delFavConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_FAVORITE_CONFIRM, true) }
    val delPin = remember(prefGen) { preferences.boolean(PurePastePreferences.ALLOW_DELETE_PINNED, false) }
    val delPinConfirm = remember(prefGen) { preferences.boolean(PurePastePreferences.DELETE_PINNED_CONFIRM, true) }
    var fileLimit by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.FILE_CARD_LIMIT, 3).coerceIn(1, 5)) }
    val sort = remember(prefGen) { preferences.string(PurePastePreferences.DEFAULT_SORT, "recent") }

    SettingsSectionCard("复制与粘贴行为", cardBg, borderColor) {
        SettingsSwitchRow("复制时去除富文本格式", null, copyPlain) { preferences.putBoolean(PurePastePreferences.COPY_PLAIN, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("粘贴时去除富文本格式", null, pastePlain) { preferences.putBoolean(PurePastePreferences.PASTE_PLAIN, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("文件默认粘贴为路径", null, pastePath) { preferences.putBoolean(PurePastePreferences.PASTE_FILES_AS_PATH, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("复用时置顶更新使用时间", "再次复制/粘贴已有条目时将其刷新至最前", updateOnReuse) { preferences.putBoolean(PurePastePreferences.UPDATE_ON_REUSE, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("有备注时自动收藏", null, autoFavorite) { preferences.putBoolean(PurePastePreferences.AUTO_FAVORITE, it) }
        SectionDivider(borderColor)
        SettingsSliderRow("文件卡片显示上限", "$fileLimit 条", fileLimit.toFloat(), 1f..5f) {
            fileLimit = it.toInt(); preferences.putInt(PurePastePreferences.FILE_CARD_LIMIT, fileLimit)
        }
    }

    SettingsSectionCard("默认排序与分组", cardBg, borderColor) {
        Box(modifier = Modifier.padding(10.dp)) {
            SegmentedPillBar(
                options = listOf("recent" to "最近使用", "created" to "创建时间", "frequent" to "使用次数"),
                selectedKey = sort,
                onSelect = { preferences.putString(PurePastePreferences.DEFAULT_SORT, it) },
            )
        }
        SectionDivider(borderColor)
        SettingsEntryRow(
            icon = LucideIcons.Bookmark,
            iconBg = Color(0xFF007AFF),
            title = "自定义分组管理",
            subtitle = "新建、排序、隐藏与颜色标记（多端同步）",
            badge = "${groups.size} 个",
            badgeColor = Color(0xFF007AFF),
            onClick = { showGroupManager = true },
        )
    }

    SettingsSectionCard("删除保护", cardBg, borderColor) {
        SettingsSwitchRow("普通条目删除前二次确认", null, deleteConfirm) { preferences.putBoolean(PurePastePreferences.DELETE_CONFIRM, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("允许删除收藏条目", "默认关闭以防止误删重要收藏", delFav) { preferences.putBoolean(PurePastePreferences.ALLOW_DELETE_FAVORITE, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("收藏条目仅在收藏分组内可删", null, delFavOnly, enabled = delFav) {
            preferences.putBoolean(PurePastePreferences.DELETE_FAVORITE_ONLY_IN_FAVORITE, it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("删除收藏条目时二次确认", null, delFavConfirm, enabled = delFav) {
            preferences.putBoolean(PurePastePreferences.DELETE_FAVORITE_CONFIRM, it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("允许删除置顶条目", "默认关闭以保护置顶常用内容", delPin) { preferences.putBoolean(PurePastePreferences.ALLOW_DELETE_PINNED, it) }
        SectionDivider(borderColor)
        SettingsSwitchRow("删除置顶条目时二次确认", null, delPinConfirm, enabled = delPin) {
            preferences.putBoolean(PurePastePreferences.DELETE_PINNED_CONFIRM, it)
        }
    }

    if (showGroupManager) {
        GroupManagerSheet(groups = groups, runtime = runtime, onDismiss = { showGroupManager = false })
    }
}

@Composable
private fun StorageSettingsDetail(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    prefGen: Int,
    storageDetail: Map<String, Long>,
    cardBg: Color,
    borderColor: Color,
    onReloadStorage: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val unit = remember(prefGen) { preferences.string(PurePastePreferences.RETENTION_UNIT, "day") }
    val unitLabel = when (unit) { "hour" -> "小时"; "week" -> "周"; "month" -> "月"; else -> "天" }
    var retentionVal by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.RETENTION_VALUE, 30).coerceIn(1, 365)) }
    var maxCount by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.MAX_COUNT, 0)) }
    var maxStorageMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.MAX_STORAGE_MB, 0)) }
    var triggerPct by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.STORAGE_TRIGGER_PERCENT, 90).coerceIn(50, 100)) }
    var targetPct by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.STORAGE_TARGET_PERCENT, 80).coerceIn(30, triggerPct)) }

    SettingsSectionCard("本地占用明细", cardBg, borderColor) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val total = storageDetail.values.sum().coerceAtLeast(1L)
            Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("总计占用", fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
                Text(formatBytesCompact(storageDetail.values.sum()), fontSize = 13.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold)
            }
            val colors = listOf(Color(0xFF007AFF), Color(0xFF34C759), Color(0xFF30B0C7), Color(0xFFFF9500), Color(0xFFAF52DE))
            Row(
                modifier = Modifier.fillMaxWidth().height(7.dp).clip(CircleShape).background(MaterialTheme.colorScheme.surfaceVariant),
                horizontalArrangement = Arrangement.spacedBy(1.dp),
            ) {
                storageDetail.entries.forEachIndexed { idx, (_, bytes) ->
                    if (bytes > 0) {
                        Box(modifier = Modifier.weight((bytes.toFloat() / total).coerceAtLeast(0.02f)).fillMaxHeight().background(colors[idx % colors.size]))
                    }
                }
            }
            storageDetail.entries.forEachIndexed { idx, (label, bytes) ->
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                    Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(colors[idx % colors.size]))
                    Text(label, fontSize = 12.sp, modifier = Modifier.weight(1f))
                    Text(formatBytesCompact(bytes), fontSize = 11.5.sp, fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.padding(top = 2.dp)) {
                CompactOutlinedButton("立即执行清理") {
                    scope.launch {
                        val removed = runtime.cleanupAccordingToPreferences(200)
                        onReloadStorage()
                        Toast.makeText(context, "已清理 $removed 条历史记录", Toast.LENGTH_SHORT).show()
                    }
                }
                CompactOutlinedButton("清理缓存") {
                    scope.launch {
                        val count = runtime.clearRegenerableCaches()
                        onReloadStorage()
                        Toast.makeText(context, "已清理 $count 个缩略图与图标缓存文件", Toast.LENGTH_SHORT).show()
                    }
                }
            }
        }
    }

    SettingsSectionCard("保留策略与配额水位（24 小时未同步宽限）", cardBg, borderColor) {
        Box(modifier = Modifier.padding(10.dp)) {
            SegmentedPillBar(
                options = listOf("hour" to "小时", "day" to "天", "week" to "周", "month" to "月", "forever" to "永久"),
                selectedKey = unit,
                onSelect = { preferences.putString(PurePastePreferences.RETENTION_UNIT, it) },
            )
        }
        if (unit != "forever") {
            SectionDivider(borderColor)
            SettingsSliderRow("保留时长", "$retentionVal $unitLabel", retentionVal.toFloat(), 1f..365f) {
                retentionVal = it.toInt(); preferences.putInt(PurePastePreferences.RETENTION_VALUE, retentionVal)
            }
        }
        SectionDivider(borderColor)
        SettingsSliderRow("最大条数（0 不限）", if (maxCount == 0) "不限" else "$maxCount 条", maxCount.toFloat(), 0f..20000f) {
            maxCount = (it.toInt() / 100) * 100; preferences.putInt(PurePastePreferences.MAX_COUNT, maxCount)
        }
        SectionDivider(borderColor)
        SettingsSliderRow("最大存储（0 不限）", if (maxStorageMb == 0) "不限" else "$maxStorageMb MB", maxStorageMb.toFloat(), 0f..10240f) {
            maxStorageMb = (it.toInt() / 128) * 128; preferences.putInt(PurePastePreferences.MAX_STORAGE_MB, maxStorageMb)
        }
        SectionDivider(borderColor)
        SettingsSliderRow("触发清理阈值", "$triggerPct%", triggerPct.toFloat(), 50f..100f, enabled = maxStorageMb > 0) {
            triggerPct = it.toInt().coerceIn(50, 100)
            preferences.putInt(PurePastePreferences.STORAGE_TRIGGER_PERCENT, triggerPct)
            if (targetPct > triggerPct) {
                targetPct = triggerPct
                preferences.putInt(PurePastePreferences.STORAGE_TARGET_PERCENT, targetPct)
            }
        }
        SectionDivider(borderColor)
        SettingsSliderRow("清理目标水位", "$targetPct%", targetPct.toFloat(), 30f..triggerPct.toFloat(), enabled = maxStorageMb > 0) {
            targetPct = it.toInt().coerceIn(30, triggerPct)
            preferences.putInt(PurePastePreferences.STORAGE_TARGET_PERCENT, targetPct)
        }
    }
}

@Composable
private fun SyncSettingsDetail(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    prefGen: Int,
    cardBg: Color,
    borderColor: Color,
    onOpenScanner: () -> Unit,
    onPairDiscoveredPeer: (DiscoveredPeer) -> Unit,
    onPairWithPayload: (String) -> Unit,
    pairingBusy: Boolean,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val syncOn = remember(prefGen) { preferences.boolean("sync_enabled", true) }
    val lanOn = remember(prefGen) { preferences.boolean(PurePastePreferences.LAN_ENABLED, true) }
    val autoWrite = remember(prefGen) { preferences.boolean(PurePastePreferences.AUTO_WRITE_CLIPBOARD, false) }
    val syncSensitive = remember(prefGen) { preferences.boolean(PurePastePreferences.SYNC_SENSITIVE, false) }
    val state by runtime.database.syncDao().observeState().collectAsState(initial = null)
    val allPeers by runtime.allPeers.collectAsState(initial = emptyList())
    val activePeers = remember(allPeers) { allPeers.filter { !it.isActivelyRevoked } }
    val revokedPeers = remember(allPeers) { allPeers.filter { it.isActivelyRevoked } }
    val discovered by runtime.discoveredPeers.collectAsState()
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val pairedIds = remember(activePeers) { activePeers.map { it.deviceId }.toSet() }

    var deviceNameDraft by remember(prefGen) { mutableStateOf(preferences.string(PurePastePreferences.CUSTOM_DEVICE_NAME, "")) }
    var qrPayload by remember { mutableStateOf<String?>(null) }
    var showPasteLinkDialog by remember { mutableStateOf(false) }
    var pasteLinkDraft by remember { mutableStateOf("") }
    var hubUrl by remember { mutableStateOf(runtime.configuredHubUrl()) }
    var hubToken by remember { mutableStateOf("") }
    var hubSpkiPin by remember { mutableStateOf(runtime.configuredHubSpkiPin()) }
    var hubTestResult by remember { mutableStateOf<Pair<Boolean, String>?>(null) }
    var hubTesting by remember { mutableStateOf(false) }
    var feedback by remember { mutableStateOf<String?>(null) }
    var removePeerConfirm by remember { mutableStateOf<PeerWithStatus?>(null) }
    var showRotateConfirm by remember { mutableStateOf(false) }
    var showLeaveSpaceConfirm by remember { mutableStateOf(false) }
    var showResetCloudConfirm by remember { mutableStateOf(false) }
    var resettingCloud by remember { mutableStateOf(false) }

    SettingsSectionCard("本机标识", cardBg, borderColor) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val defaultDeviceName = remember { preferences.defaultSystemDeviceName() }
            Text(
                "自定义设备名称（留空默认使用 $defaultDeviceName）",
                fontSize = 11.5.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                CompactInputField(
                    value = deviceNameDraft,
                    onValueChange = { deviceNameDraft = it },
                    placeholder = defaultDeviceName,
                    modifier = Modifier.weight(1f),
                )
                CompactPrimaryButton("保存") {
                    scope.launch {
                        runtime.updateDeviceName(deviceNameDraft)
                        Toast.makeText(context, "本机名称已更新为「${runtime.resolvedDeviceName()}」", Toast.LENGTH_SHORT).show()
                    }
                }
            }
        }
    }

    SettingsSectionCard("同步总控（纯局域网无需 Hub）", cardBg, borderColor) {
        SettingsSwitchRow("启用多端同步", "局域网满速直连与可选 Go Hub 中转", syncOn) {
            preferences.putBoolean("sync_enabled", it)
            runtime.setSyncEnabled(it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("局域网直连与自动发现", "同 Wi-Fi / 热点下端到端加密直传", lanOn, enabled = syncOn) {
            preferences.putBoolean(PurePastePreferences.LAN_ENABLED, it)
            runtime.setLanEnabled(it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("收到远端内容自动写回剪贴板", null, autoWrite, enabled = syncOn) {
            preferences.putBoolean(PurePastePreferences.AUTO_WRITE_CLIPBOARD, it)
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("允许跨端同步敏感内容", "默认关闭，密码与私钥仅保留在本机", syncSensitive, enabled = syncOn) {
            preferences.putBoolean(PurePastePreferences.SYNC_SENSITIVE, it)
        }
        SectionDivider(borderColor)
        var autoUploadMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.AUTO_UPLOAD_MB, 10)) }
        var autoDownloadMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.AUTO_DOWNLOAD_MB, 100)) }
        SettingsSliderRow("大文件自动上传阈值", if (autoUploadMb == 0) "仅手动" else "${autoUploadMb} MB", autoUploadMb.toFloat(), 0f..500f, enabled = syncOn) {
            autoUploadMb = it.toInt(); preferences.putInt(PurePastePreferences.AUTO_UPLOAD_MB, autoUploadMb)
        }
        SectionDivider(borderColor)
        SettingsSliderRow("远端文件自动下载阈值", if (autoDownloadMb == 0) "仅手动" else "${autoDownloadMb} MB", autoDownloadMb.toFloat(), 0f..1024f, enabled = syncOn) {
            autoDownloadMb = it.toInt(); preferences.putInt(PurePastePreferences.AUTO_DOWNLOAD_MB, autoDownloadMb)
        }
    }

    SettingsSectionCard("附近局域网设备（${discovered.size} 台）", cardBg, borderColor) {
        Column(modifier = Modifier.padding(12.dp).alpha(if (syncOn) 1f else 0.45f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = if (discovered.isEmpty()) "同一 Wi-Fi 下自动发现其他设备" else "点击「配对」核对 6 位安全码直连",
                    fontSize = 11.5.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f),
                )
                Row(
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable(enabled = syncOn) {
                            runtime.refreshLanDiscovery()
                            Toast.makeText(context, "正在刷新局域网设备发现…", Toast.LENGTH_SHORT).show()
                        }
                        .padding(horizontal = 8.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                ) {
                    Icon(LucideIcons.RefreshCw, null, tint = Color(0xFF007AFF), modifier = Modifier.size(14.dp))
                    Text("扫描", fontSize = 12.sp, color = Color(0xFF007AFF), fontWeight = FontWeight.Medium)
                }
            }
            discovered.forEach { d ->
                val alreadyPaired = d.deviceId in pairedIds
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f))
                        .padding(horizontal = 10.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(9.dp),
                ) {
                    Icon(platformDeviceIcon(d.platform), null, tint = Color(0xFF007AFF), modifier = Modifier.size(20.dp))
                    Column(modifier = Modifier.weight(1f)) {
                        Text(d.name.ifBlank { d.host }, fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text("${platformDisplayName(d.platform)} · ${d.host}:${d.port}", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    if (alreadyPaired) {
                        Surface(shape = CircleShape, color = Color(0xFF52C41A).copy(alpha = 0.14f)) {
                            Text("已配对", fontSize = 10.5.sp, fontWeight = FontWeight.Medium, color = Color(0xFF52C41A), modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp))
                        }
                    } else {
                        CompactPrimaryButton("配对", enabled = syncOn && !pairingBusy, height = 28.dp) {
                            onPairDiscoveredPeer(d)
                        }
                    }
                }
            }
        }
    }

    if (activePeers.isNotEmpty() || revokedPeers.isNotEmpty()) {
        SettingsSectionCard("配对设备管理（在线/已配对 ${activePeers.size}）", cardBg, borderColor) {
            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                activePeers.forEach { peer ->
                    val isOnline = peer.deviceId.lowercase() in onlinePeerIds
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Box(
                            modifier = Modifier.size(7.dp).clip(CircleShape)
                                .background(if (isOnline) Color(0xFF52C41A) else Color(0xFF8E8E93)),
                        )
                        Column(modifier = Modifier.weight(1f)) {
                            Text(peer.deviceName, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                            Text(
                                "${platformDisplayName(peer.platform)} · ${if (isOnline) peer.lanHost?.let { "$it:${peer.lanPort ?: ""}" } ?: "在线" else "离线"}",
                                fontSize = 11.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        TextButton(
                            onClick = { scope.launch { runtime.reconnectPeer(peer.deviceId) } },
                            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                        ) { Text("重连", fontSize = 12.sp) }
                        TextButton(
                            onClick = { removePeerConfirm = peer },
                            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                        ) { Text("移除", fontSize = 12.sp, color = Color(0xFFFF3B30)) }
                    }
                }
                if (revokedPeers.isNotEmpty()) {
                    if (activePeers.isNotEmpty()) SectionDivider(borderColor, startIndent = 0.dp)
                    Text("已撤销设备（${revokedPeers.size}）", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    revokedPeers.forEach { peer ->
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(Color(0xFFFF4D4F).copy(alpha = 0.6f)))
                            Column(modifier = Modifier.weight(1f)) {
                                Text(peer.deviceName, fontSize = 12.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                Text("${platformDisplayName(peer.platform)} · 已撤销", fontSize = 10.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            TextButton(
                                onClick = {
                                    scope.launch {
                                        runtime.restorePeer(peer.deviceId)
                                        Toast.makeText(context, "已重新批准 ${peer.deviceName}", Toast.LENGTH_SHORT).show()
                                    }
                                },
                                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                            ) { Text("重新批准", fontSize = 12.sp) }
                        }
                    }
                }
            }
        }
    }

    SettingsSectionCard("二维码 / 链接配对（#${state?.spaceId?.take(8)?.ifBlank { "未创建" } ?: "未创建"}）", cardBg, borderColor) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy(7.dp), modifier = Modifier.fillMaxWidth()) {
                CompactPrimaryButton("本机二维码", enabled = syncOn, modifier = Modifier.weight(1.1f)) {
                    scope.launch {
                        runCatching { runtime.pairingQrPayload() }
                            .onSuccess { qrPayload = it; feedback = null }
                            .onFailure { feedback = "无法生成二维码：${it.message}" }
                    }
                }
                CompactOutlinedButton("扫码", enabled = syncOn, modifier = Modifier.weight(0.85f), onClick = onOpenScanner)
                CompactOutlinedButton("粘贴链接", enabled = syncOn, modifier = Modifier.weight(1f)) {
                    pasteLinkDraft = ""; showPasteLinkDialog = true
                }
            }
            qrPayload?.let { payload ->
                Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
                    Box(
                        modifier = Modifier
                            .size(192.dp)
                            .clip(RoundedCornerShape(14.dp))
                            .background(Color.White)
                            .border(0.6.dp, Color.Black.copy(alpha = 0.08f), RoundedCornerShape(14.dp))
                            .padding(8.dp),
                    ) {
                        PairingQrImage(payload, modifier = Modifier.fillMaxSize())
                    }
                    TextButton(
                        onClick = {
                            val cm = context.getSystemService(ClipboardManager::class.java)
                            val clip = ClipData.newPlainText("PurePaste 配对链接", payload).apply {
                                description.extras = PersistableBundle().apply {
                                    putString(ClipboardCaptureController.ORIGIN_EXTRA, "pairing_link")
                                }
                            }
                            cm?.setPrimaryClip(clip)
                            Toast.makeText(context, "已复制配对链接", Toast.LENGTH_SHORT).show()
                        },
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp),
                    ) {
                        Icon(LucideIcons.Copy, null, modifier = Modifier.size(14.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("复制配对链接", fontSize = 12.sp)
                    }
                }
            }
            feedback?.let { Text(it, fontSize = 11.5.sp, color = Color(0xFFFF3B30)) }
        }
    }

    SettingsSectionCard("自建 Go Hub（可选）", cardBg, borderColor) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            CompactInputField(
                value = hubUrl,
                onValueChange = { hubUrl = it; hubTestResult = null },
                placeholder = "Hub HTTPS 地址（如 https://sync.example.com）",
            )
            CompactInputField(
                value = hubToken,
                onValueChange = { hubToken = it; hubTestResult = null },
                placeholder = "访问凭证 hub_token",
                isPassword = true,
            )
            CompactInputField(
                value = hubSpkiPin,
                onValueChange = { hubSpkiPin = it; hubTestResult = null },
                placeholder = "证书指纹（可选：自签 Hub 填写，域名证书留空）",
            )
            Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                CompactPrimaryButton("保存并连接", enabled = syncOn && hubUrl.isNotBlank() && hubToken.isNotBlank()) {
                    scope.launch {
                        runCatching { runtime.configureHub(hubUrl, hubToken, hubSpkiPin) }
                            .onSuccess {
                                hubToken = ""
                                hubTestResult = true to "配置已保存并尝试连接"
                                Toast.makeText(context, "Go Hub 配置已保存并连接", Toast.LENGTH_SHORT).show()
                            }
                            .onFailure {
                                hubTestResult = false to "保存失败：${it.message}"
                            }
                    }
                }
                CompactOutlinedButton("测试连接", enabled = hubUrl.isNotBlank() && !hubTesting) {
                    hubTesting = true
                    hubTestResult = null
                    scope.launch {
                        val res = runtime.testHubConnection(hubUrl, hubToken, hubSpkiPin)
                        hubTestResult = res.fold(
                            onSuccess = { true to it },
                            onFailure = { false to (it.message ?: "连接失败") },
                        )
                        hubTesting = false
                    }
                }
                if (runtime.configuredHubUrl().isNotBlank()) {
                    CompactOutlinedButton("断开") {
                        scope.launch {
                            runtime.disableHub()
                            hubUrl = ""
                            hubSpkiPin = ""
                            hubTestResult = null
                            Toast.makeText(context, "已切回纯局域网模式", Toast.LENGTH_SHORT).show()
                        }
                    }
                }
            }
            hubTestResult?.let { (ok, msg) ->
                Text(
                    text = msg,
                    fontSize = 11.5.sp,
                    color = if (ok) Color(0xFF52C41A) else Color(0xFFFF4D4F),
                )
            }
            if (runtime.configuredHubUrl().isNotBlank() && !state?.spaceId.isNullOrBlank()) {
                SectionDivider(borderColor, startIndent = 0.dp)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("清空云端空间数据", fontSize = 12.5.sp, fontWeight = FontWeight.Medium)
                        Text("清除 Hub 上全部密文快照与大文件，不影响各设备本地历史且不会自动回推旧历史", fontSize = 10.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, lineHeight = 14.sp)
                    }
                    OutlinedButton(
                        onClick = { showResetCloudConfirm = true },
                        enabled = !resettingCloud,
                        shape = CircleShape,
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFFFF3B30)),
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp),
                        modifier = Modifier.height(30.dp),
                    ) {
                        Text(if (resettingCloud) "清空中…" else "清空云端…", fontSize = 11.5.sp, fontWeight = FontWeight.Medium)
                    }
                }
            }
        }
    }

    if (!state?.spaceId.isNullOrBlank()) {
        SettingsSectionCard("空间安全与退出", cardBg, borderColor) {
            Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if ((state?.keyEpoch ?: 0L) >= 1L) {
                    CompactOutlinedButton("轮换空间同步密钥 (Epoch #${state?.keyEpoch ?: 1})") {
                        showRotateConfirm = true
                    }
                }
                OutlinedButton(
                    onClick = { showLeaveSpaceConfirm = true },
                    shape = CircleShape,
                    colors = ButtonDefaults.outlinedButtonColors(contentColor = Color(0xFFFF3B30)),
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 0.dp),
                    modifier = Modifier.height(32.dp),
                ) {
                    Text("离开当前同步空间…", fontSize = 12.sp, fontWeight = FontWeight.Medium)
                }
            }
        }
    }

    removePeerConfirm?.let { target ->
        AlertDialog(
            onDismissRequest = { removePeerConfirm = null },
            title = { Text("移除配对设备？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("移除「${target.deviceName}」后将停止与该设备的局域网加密同步，之后可在已撤销列表中重新批准。", fontSize = 13.sp) },
            confirmButton = {
                TextButton(onClick = {
                    val id = target.deviceId
                    removePeerConfirm = null
                    scope.launch {
                        runtime.removePeer(id)
                        Toast.makeText(context, "已撤销设备信任", Toast.LENGTH_SHORT).show()
                    }
                }) { Text("移除", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { removePeerConfirm = null }) { Text("取消") } },
        )
    }

    if (showRotateConfirm) {
        AlertDialog(
            onDismissRequest = { showRotateConfirm = false },
            title = { Text("轮换空间同步密钥？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("将把空间密钥升级至 Epoch #${(state?.keyEpoch ?: 1) + 1} 并向已配对在线设备分发新密钥，离线设备重连后自动补齐。", fontSize = 13.sp) },
            confirmButton = {
                TextButton(onClick = {
                    showRotateConfirm = false
                    scope.launch {
                        runCatching { runtime.rotateKeys() }
                            .onSuccess { res ->
                                Toast.makeText(context, "密钥已升级至 Epoch #${res.keyEpoch}", Toast.LENGTH_SHORT).show()
                            }
                            .onFailure { Toast.makeText(context, "轮换失败：${it.message}", Toast.LENGTH_SHORT).show() }
                    }
                }) { Text("确认轮换") }
            },
            dismissButton = { TextButton(onClick = { showRotateConfirm = false }) { Text("取消") } },
        )
    }

    if (showResetCloudConfirm) {
        AlertDialog(
            onDismissRequest = { showResetCloudConfirm = false },
            title = { Text("确认清空云端空间数据？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("此操作会立即删除 Go Hub 中当前空间的全部加密快照、大文件 Blob 与历史序列，但不会删除任何设备上的本地剪贴板历史；清空后仅后续新增或编辑的记录会同步至云端。", fontSize = 13.sp) },
            confirmButton = {
                TextButton(onClick = {
                    showResetCloudConfirm = false
                    resettingCloud = true
                    scope.launch {
                        val res = runtime.resetCloudSpace()
                        resettingCloud = false
                        res.onSuccess {
                            hubTestResult = true to "已清空云端空间数据（不会回推旧历史）"
                            Toast.makeText(context, "云端空间数据已清空", Toast.LENGTH_SHORT).show()
                        }.onFailure { err ->
                            hubTestResult = false to "清空失败：${err.message}"
                            Toast.makeText(context, "清空失败：${err.message}", Toast.LENGTH_LONG).show()
                        }
                    }
                }) { Text("确认清空云端", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { showResetCloudConfirm = false }) { Text("取消") } },
        )
    }

    if (showLeaveSpaceConfirm) {
        AlertDialog(
            onDismissRequest = { showLeaveSpaceConfirm = false },
            title = { Text("离开当前同步空间？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("将清除本机同步密钥、已配对设备列表与 Hub 配置，但不会删除你本机已保存的剪贴板历史。", fontSize = 13.sp) },
            confirmButton = {
                TextButton(onClick = {
                    showLeaveSpaceConfirm = false
                    scope.launch {
                        runCatching { runtime.leaveCurrentSpace() }
                            .onSuccess {
                                hubUrl = ""
                                hubSpkiPin = ""
                                qrPayload = null
                                Toast.makeText(context, "已离开同步空间", Toast.LENGTH_SHORT).show()
                            }
                            .onFailure { Toast.makeText(context, "操作失败：${it.message}", Toast.LENGTH_SHORT).show() }
                    }
                }) { Text("确认离开", color = Color(0xFFFF3B30)) }
            },
            dismissButton = { TextButton(onClick = { showLeaveSpaceConfirm = false }) { Text("取消") } },
        )
    }

    if (showPasteLinkDialog) {
        AlertDialog(
            onDismissRequest = { showPasteLinkDialog = false },
            title = { Text("粘贴配对链接", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = {
                CompactInputField(
                    value = pasteLinkDraft,
                    onValueChange = { pasteLinkDraft = it },
                    placeholder = "粘贴 purepaste://pair?data=... 或配对码",
                    singleLine = false,
                )
            },
            confirmButton = {
                CompactPrimaryButton("发起配对", enabled = pasteLinkDraft.isNotBlank()) {
                    val raw = pasteLinkDraft.trim()
                    showPasteLinkDialog = false
                    if (raw.isNotEmpty()) onPairWithPayload(raw)
                }
            },
            dismissButton = {
                TextButton(onClick = { showPasteLinkDialog = false }) { Text("取消", fontSize = 13.sp) }
            },
        )
    }
}

@Composable
private fun AboutSettingsDetail(
    preferences: PurePastePreferences,
    prefGen: Int,
    cardBg: Color,
    borderColor: Color,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val updater = remember { AndroidUpdateClient(context) }
    val autoCheck = remember(prefGen) { preferences.boolean(PurePastePreferences.UPDATE_AUTO, true) }
    val updateFrequency = remember(prefGen) { preferences.string(PurePastePreferences.UPDATE_FREQUENCY, "daily") }
    val includeBeta = remember(prefGen) { preferences.boolean(PurePastePreferences.UPDATE_BETA, false) }
    val skippedVersion = remember(prefGen) { preferences.string(PurePastePreferences.SKIPPED_VERSION, "") }
    val savedManifestUrl = remember(prefGen) { preferences.resolvedUpdateManifestUrl() }
    var manifestDraft by remember(savedManifestUrl) { mutableStateOf(savedManifestUrl) }
    var statusText by remember { mutableStateOf("点击下方按钮检查是否有新版本") }
    var foundRelease by remember { mutableStateOf<AndroidRelease?>(null) }
    var progress by remember { mutableStateOf<Float?>(null) }

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = cardBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, borderColor, RoundedCornerShape(14.dp)),
    ) {
        Row(modifier = Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            PurePasteBrandMark(size = 46.dp, cornerRadius = 12.dp)
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text("PurePaste", fontSize = 16.sp, fontWeight = FontWeight.Bold)
                Text("v${BuildConfig.VERSION_NAME} · arm64-v8a 纯原生", fontSize = 11.5.sp, color = Color(0xFF007AFF), fontWeight = FontWeight.Medium)
                Text("本地优先、局域网满速直连与端到端加密剪贴板", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }

    SettingsSectionCard("软件更新", cardBg, borderColor) {
        SettingsSwitchRow("自动检查更新", null, autoCheck) { preferences.putBoolean(PurePastePreferences.UPDATE_AUTO, it) }
        SectionDivider(borderColor)
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp).alpha(if (autoCheck) 1f else 0.45f),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text("自动检查频率", fontSize = 13.5.sp, fontWeight = FontWeight.Medium)
            SegmentedPillBar(
                options = listOf("daily" to "每天", "weekly" to "每周", "monthly" to "每月"),
                selectedKey = updateFrequency,
                enabled = autoCheck,
                onSelect = { preferences.putString(PurePastePreferences.UPDATE_FREQUENCY, it) },
            )
        }
        SectionDivider(borderColor)
        SettingsSwitchRow("接收测试版本", null, includeBeta) { preferences.putBoolean(PurePastePreferences.UPDATE_BETA, it) }
        if (skippedVersion.isNotBlank()) {
            SectionDivider(borderColor)
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("已跳过版本：$skippedVersion", fontSize = 12.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                TextButton(
                    onClick = {
                        preferences.putString(PurePastePreferences.SKIPPED_VERSION, "")
                        Toast.makeText(context, "已取消跳过 $skippedVersion", Toast.LENGTH_SHORT).show()
                    },
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                ) { Text("取消跳过", fontSize = 12.sp) }
            }
        }
        SectionDivider(borderColor)
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("v3 更新清单地址", fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            CompactInputField(
                value = manifestDraft,
                onValueChange = { manifestDraft = it },
                placeholder = PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL,
            )
            Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                val dirty = manifestDraft.trim() != savedManifestUrl
                if (dirty) {
                    CompactOutlinedButton("保存地址") {
                        val trimmed = manifestDraft.trim()
                        if (!trimmed.startsWith("https://")) {
                            Toast.makeText(context, "更新清单必须使用 https:// 地址", Toast.LENGTH_SHORT).show()
                        } else {
                            preferences.putString(PurePastePreferences.UPDATE_MANIFEST_URL, trimmed)
                            Toast.makeText(context, "更新清单地址已保存", Toast.LENGTH_SHORT).show()
                        }
                    }
                }
                if (savedManifestUrl != PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL || manifestDraft.trim() != PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL) {
                    CompactOutlinedButton("恢复默认") {
                        manifestDraft = PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL
                        preferences.putString(PurePastePreferences.UPDATE_MANIFEST_URL, PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL)
                        Toast.makeText(context, "已恢复默认更新源", Toast.LENGTH_SHORT).show()
                    }
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                CompactPrimaryButton("检查更新") {
                    scope.launch {
                        val effectiveUrl = manifestDraft.trim().ifBlank { PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL }
                        statusText = "正在检查更新…"
                        runCatching {
                            updater.checkResult(
                                manifestUrl = effectiveUrl,
                                acceptPrerelease = includeBeta,
                                skippedVersion = skippedVersion,
                                preferences = preferences,
                            )
                        }.onSuccess { result ->
                            when (result) {
                                is UpdateCheckResult.Available -> {
                                    foundRelease = result.release
                                    statusText = "发现新版本 v${result.release.versionName}"
                                }
                                is UpdateCheckResult.Skipped -> {
                                    foundRelease = result.release
                                    statusText = "发现 v${result.release.versionName}（此前已跳过，仍可手动安装）"
                                }
                                is UpdateCheckResult.UpToDate -> {
                                    foundRelease = null
                                    statusText = "已是最新版本 (v${BuildConfig.VERSION_NAME})"
                                }
                            }
                        }.onFailure { statusText = "检查失败：${it.message}" }
                    }
                }
                foundRelease?.let { rel ->
                    CompactOutlinedButton("下载安装") {
                        scope.launch {
                            progress = 0f
                            statusText = "正在下载并校验 SHA-256…"
                            runCatching { updater.download(rel) { progress = it } }
                                .onSuccess { apk ->
                                    progress = null
                                    statusText = when (updater.launchInstaller(apk)) {
                                        InstallerLaunchResult.STARTED -> "已唤起系统安装器"
                                        InstallerLaunchResult.PERMISSION_REQUIRED -> "请先授予安装未知应用权限"
                                        InstallerLaunchResult.UNAVAILABLE -> "无法唤起系统安装器"
                                    }
                                }
                                .onFailure { progress = null; statusText = "下载失败：${it.message}" }
                        }
                    }
                    if (skippedVersion != rel.versionName) {
                        TextButton(
                            onClick = {
                                preferences.putString(PurePastePreferences.SKIPPED_VERSION, rel.versionName)
                                statusText = "已跳过 v${rel.versionName}"
                            },
                            contentPadding = PaddingValues(horizontal = 6.dp, vertical = 0.dp),
                        ) { Text("跳过", fontSize = 12.sp) }
                    }
                }
                Spacer(Modifier.weight(1f))
                TextButton(
                    onClick = {
                        runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(PurePastePreferences.GITHUB_REPOSITORY_URL))) }
                    },
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                ) { Text("GitHub", fontSize = 12.sp) }
            }
            progress?.let { LinearProgressIndicator(progress = { it }, modifier = Modifier.fillMaxWidth()) }
            Text(statusText, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            foundRelease?.notes?.takeIf(String::isNotBlank)?.let {
                Text(it, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurface)
            }
        }
    }
}

// --- 精致紧凑共用控件 ---

@Composable
private fun SectionDivider(borderColor: Color, startIndent: androidx.compose.ui.unit.Dp = 12.dp) {
    HorizontalDivider(thickness = 0.5.dp, color = borderColor, modifier = Modifier.padding(start = startIndent))
}

@Composable
private fun SettingsSectionCard(
    title: String,
    cardBg: Color,
    borderColor: Color,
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
            color = cardBg,
            modifier = Modifier.fillMaxWidth().border(0.6.dp, borderColor, RoundedCornerShape(14.dp)),
        ) {
            Column(content = content)
        }
    }
}

@Composable
private fun SettingsEntryRow(
    icon: ImageVector,
    iconBg: Color,
    title: String,
    subtitle: String,
    badge: String? = null,
    badgeColor: Color = Color(0xFF007AFF),
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Box(
            modifier = Modifier.size(30.dp).clip(RoundedCornerShape(8.dp)).background(iconBg),
            contentAlignment = Alignment.Center,
        ) {
            Icon(icon, null, tint = Color.White, modifier = Modifier.size(16.dp))
        }
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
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

@Composable
private fun SettingsSwitchRow(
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
            .padding(horizontal = 12.dp, vertical = 9.5.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
            Text(title, fontSize = 13.5.sp, fontWeight = FontWeight.Medium)
            if (!subtitle.isNullOrBlank()) {
                Text(subtitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 2, lineHeight = 14.5.sp)
            }
        }
        Spacer(Modifier.width(10.dp))
        PureSwitch(checked = checked, enabled = enabled, onCheckedChange = onCheckedChange)
    }
}

@Composable
private fun SettingsSliderRow(
    title: String,
    valueLabel: String,
    value: Float,
    range: ClosedFloatingPointRange<Float>,
    enabled: Boolean = true,
    onValueChange: (Float) -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.45f)
            .padding(horizontal = 12.dp, vertical = 9.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
            Text(valueLabel, fontSize = 11.5.sp, fontFamily = FontFamily.Monospace, color = Color(0xFF007AFF), fontWeight = FontWeight.SemiBold)
        }
        CompactSlider(value = value.coerceIn(range.start, range.endInclusive), range = range, enabled = enabled, onValueChange = onValueChange)
    }
}

/** 精致纤细的 iOS/OxygenOS 风格开关（42×24dp）。 */
@Composable
fun PureSwitch(
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
) {
    val dark = isSystemInDarkTheme()
    val trackColor by animateColorAsState(
        targetValue = if (checked) Color(0xFF007AFF) else if (dark) Color(0xFF353B48) else Color(0xFFD6DCE6),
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
            .clickable(
                enabled = enabled,
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
            ) { onCheckedChange(!checked) }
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
private fun CompactSlider(
    value: Float,
    range: ClosedFloatingPointRange<Float>,
    onValueChange: (Float) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
) {
    val dark = isSystemInDarkTheme()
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
            .height(24.dp)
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
                    .background(Color(0xFF007AFF)),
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
                .border(1.5.dp, Color(0xFF007AFF), CircleShape),
        )
    }
}

/** 一体式圆角分段胶囊栏（等宽、不折行）。 */
@Composable
private fun SegmentedPillBar(
    options: List<Pair<String, String>>,
    selectedKey: String,
    enabled: Boolean = true,
    onSelect: (String) -> Unit,
) {
    val dark = isSystemInDarkTheme()
    val trackBg = if (dark) Color(0xFF2C2C2E) else Color(0xFFE5E5EA)
    val activeBg = if (dark) Color(0xFF3A3A3C) else Color.White

    Row(
        modifier = Modifier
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
                    .height(28.dp)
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
                    color = if (selected) Color(0xFF007AFF) else MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    softWrap = false,
                )
            }
        }
    }
}

/** 紧凑圆角输入框（38dp 高）。 */
@Composable
private fun CompactInputField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    singleLine: Boolean = true,
    isPassword: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val dark = isSystemInDarkTheme()
    val fieldBg = if (dark) Color(0xFF2C2C2E) else Color(0xFFF2F2F7)
    val border = if (dark) Color.White.copy(alpha = 0.10f) else Color(0xFFCBD5E1).copy(alpha = 0.75f)

    Box(
        modifier = modifier
            .fillMaxWidth()
            .then(if (singleLine) Modifier.height(38.dp) else Modifier.heightIn(min = 64.dp))
            .clip(RoundedCornerShape(10.dp))
            .background(fieldBg)
            .border(0.75.dp, border, RoundedCornerShape(10.dp))
            .padding(horizontal = 11.dp, vertical = if (singleLine) 0.dp else 9.dp),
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
            visualTransformation = if (isPassword) PasswordVisualTransformation() else VisualTransformation.None,
            textStyle = TextStyle(fontSize = 12.5.sp, color = MaterialTheme.colorScheme.onSurface, lineHeight = 17.sp),
            cursorBrush = SolidColor(Color(0xFF007AFF)),
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun CompactPrimaryButton(
    text: String,
    enabled: Boolean = true,
    height: androidx.compose.ui.unit.Dp = 32.dp,
    modifier: Modifier = Modifier,
    onClick: () -> Unit,
) {
    Button(
        onClick = onClick,
        enabled = enabled,
        shape = CircleShape,
        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 0.dp),
        modifier = modifier.height(height),
    ) {
        Text(text, fontSize = 12.sp, fontWeight = FontWeight.Medium, maxLines = 1, softWrap = false)
    }
}

@Composable
private fun CompactOutlinedButton(
    text: String,
    enabled: Boolean = true,
    height: androidx.compose.ui.unit.Dp = 32.dp,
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

private fun dirSize(dir: File): Long {
    if (!dir.exists()) return 0L
    return dir.walkTopDown().filter(File::isFile).sumOf(File::length)
}
