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
import java.io.File

internal enum class SettingsDetail(val title: String) {
    GESTURE("运行模式与手势"),
    CAPTURE("采集与隐私保护"),
    INTERACTION("内容与交互"),
    STORAGE("历史保留与存储"),
    SYNC("多端同步"),
    ABOUT("更新与关于"),
}

private data class NumericPreset(val label: String, val value: Int)

private data class NumericDialogRequest(
    val title: String,
    val unit: String,
    val currentValue: Int,
    val minValue: Int,
    val maxValue: Int,
    val zeroLabel: String? = null,
    val onConfirm: (Int) -> Unit,
)

/**
 * 6 入口对称分组双层偏好设置页：
 * - 每个子页独立滚动状态，横向滑动切换动画；
 * - 全量统一语义色与整行可点开关，去重「后台常驻保活」与「允许同步敏感内容」；
 * - 「多端同步」提供空间 Hero 卡、配对统一抽屉、明文可复制 Go Hub 表单、只读云端记录直达入口与独立危险操作区。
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
    val colors = PurePasteColors.current()
    val prefGen by preferences.generation.collectAsState()
    val permStatus by AndroidModeManager.snapshot.collectAsState()
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val activePeers by runtime.pairedPeers.collectAsState(initial = emptyList())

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

    Scaffold(
        containerColor = colors.pageBg,
        topBar = {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .statusBarsPadding()
                    .height(50.dp)
                    .padding(horizontal = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(onClick = { if (detail != null) detail = null else onBack() }, modifier = Modifier.size(44.dp)) {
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
        AnimatedContent(
            targetState = detail,
            transitionSpec = {
                if (targetState != null && initialState == null) {
                    (slideInHorizontally(tween(220)) { it / 3 } + fadeIn(tween(180))) togetherWith
                        (slideOutHorizontally(tween(220)) { -it / 4 } + fadeOut(tween(150)))
                } else if (targetState == null && initialState != null) {
                    (slideInHorizontally(tween(220)) { -it / 3 } + fadeIn(tween(180))) togetherWith
                        (slideOutHorizontally(tween(220)) { it / 4 } + fadeOut(tween(150)))
                } else {
                    fadeIn(tween(160)) togetherWith fadeOut(tween(140))
                }
            },
            label = "settingsPageTransition",
            modifier = Modifier.fillMaxSize().padding(padding),
        ) { targetDetail ->
            val pageScroll = rememberScrollState()
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .verticalScroll(pageScroll)
                    .padding(horizontal = 14.dp, vertical = 6.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                when (targetDetail) {
                    null -> {
                        val modeBadge = when {
                            !permStatus.modeSelected -> "待配置" to colors.warning
                            permStatus.mode == AndroidRunMode.FULL -> "完整模式" to colors.primary
                            else -> "基础模式" to colors.success
                        }
                        val syncOn = remember(prefGen) { preferences.boolean("sync_enabled", true) }
                        val onlineCount = remember(activePeers, onlinePeerIds) {
                            activePeers.count { it.deviceId.lowercase() in onlinePeerIds }
                        }
                        val syncBadge = when {
                            !syncOn -> "已关闭" to colors.muted
                            onlineCount > 0 -> "在线 $onlineCount" to colors.success
                            else -> "已开启" to colors.primary
                        }

                        SettingsSectionCard("系统与采集", colors) {
                            SettingsEntryRow(
                                icon = LucideIcons.HandPointer,
                                iconBg = colors.primary,
                                title = "运行模式与手势",
                                subtitle = "运行模式权限、悬浮手势与后台保活",
                                badge = modeBadge.first,
                                badgeColor = modeBadge.second,
                                onClick = { detail = SettingsDetail.GESTURE },
                            )
                            SectionDivider(colors.hairline, startIndent = 52.dp)
                            SettingsEntryRow(
                                icon = LucideIcons.Shield,
                                iconBg = colors.success,
                                title = "采集与隐私保护",
                                subtitle = "采集类型、应用排除与敏感脱敏",
                                onClick = { detail = SettingsDetail.CAPTURE },
                            )
                            SectionDivider(colors.hairline, startIndent = 52.dp)
                            SettingsEntryRow(
                                icon = LucideIcons.SlidersHorizontal,
                                iconBg = colors.warning,
                                title = "内容与交互",
                                subtitle = "纯文本粘贴、自定义分组与删除保护",
                                onClick = { detail = SettingsDetail.INTERACTION },
                            )
                        }

                        SettingsSectionCard("数据与同步", colors) {
                            SettingsEntryRow(
                                icon = LucideIcons.HardDrive,
                                iconBg = colors.purple,
                                title = "历史保留与存储",
                                subtitle = "保留时长、配额限制与本地缓存",
                                badge = storageTotalText,
                                badgeColor = colors.slate,
                                onClick = { detail = SettingsDetail.STORAGE; reloadStorage() },
                            )
                            SectionDivider(colors.hairline, startIndent = 52.dp)
                            SettingsEntryRow(
                                icon = LucideIcons.RefreshCw,
                                iconBg = colors.primary,
                                title = "多端同步",
                                subtitle = "局域网直连、配对设备与 Go Hub",
                                badge = syncBadge.first,
                                badgeColor = syncBadge.second,
                                onClick = { detail = SettingsDetail.SYNC },
                            )
                        }

                        SettingsSectionCard("应用", colors) {
                            SettingsEntryRow(
                                icon = LucideIcons.Info,
                                iconBg = colors.slate,
                                title = "更新与关于",
                                subtitle = "版本信息与安装包直装更新",
                                badge = "v${BuildConfig.VERSION_NAME}",
                                badgeColor = colors.primary,
                                onClick = { detail = SettingsDetail.ABOUT },
                            )
                            SectionDivider(colors.hairline, startIndent = 52.dp)
                            SettingsEntryRow(
                                icon = LucideIcons.RotateCcw,
                                iconBg = colors.danger,
                                title = "重置偏好设置",
                                subtitle = "恢复默认配置，不删除剪贴板历史",
                                onClick = { showResetDialog = true },
                            )
                        }
                    }

                    SettingsDetail.GESTURE -> GestureSettingsDetail(
                        preferences = preferences,
                        prefGen = prefGen,
                        colors = colors,
                        onOpenPermissions = onOpenPermissions,
                        onShowOverlayNow = onShowOverlayNow,
                        onKeepAliveChanged = onKeepAliveChanged,
                    )

                    SettingsDetail.CAPTURE -> CaptureSettingsDetail(runtime, preferences, prefGen, colors)
                    SettingsDetail.INTERACTION -> InteractionSettingsDetail(runtime, preferences, prefGen, colors)
                    SettingsDetail.STORAGE -> StorageSettingsDetail(runtime, preferences, prefGen, storageDetail, colors, ::reloadStorage)
                    SettingsDetail.SYNC -> SyncSettingsDetail(
                        runtime = runtime,
                        preferences = preferences,
                        prefGen = prefGen,
                        colors = colors,
                        onOpenScanner = onOpenScanner,
                        onPairDiscoveredPeer = onPairDiscoveredPeer,
                        onPairWithPayload = onPairWithPayload,
                        pairingBusy = pairingBusy,
                    )

                    SettingsDetail.ABOUT -> AboutSettingsDetail(preferences, prefGen, colors)
                }
                Spacer(Modifier.height(16.dp))
            }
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
                }) { Text("重置", color = colors.danger, fontSize = 13.sp) }
            },
            dismissButton = { TextButton(onClick = { showResetDialog = false }) { Text("取消", fontSize = 13.sp) } },
        )
    }
}

@Composable
private fun GestureSettingsDetail(
    preferences: PurePastePreferences,
    prefGen: Int,
    colors: PurePastePalette,
    onOpenPermissions: () -> Unit,
    onShowOverlayNow: () -> Unit,
    onKeepAliveChanged: (Boolean) -> Unit,
) {
    val context = LocalContext.current
    val permStatus by AndroidModeManager.snapshot.collectAsState()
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

    val modeBadge = when {
        !permStatus.modeSelected -> "待配置" to colors.warning
        permStatus.mode == AndroidRunMode.FULL -> "完整模式" to colors.primary
        else -> "基础模式" to colors.success
    }

    SettingsSectionCard("运行模式与权限", colors) {
        SettingsEntryRow(
            icon = LucideIcons.ShieldCheck,
            iconBg = colors.primary,
            title = "运行模式与系统权限",
            subtitle = "切换 Root 完整模式 / 基础模式与检查权限状态",
            badge = modeBadge.first,
            badgeColor = modeBadge.second,
            onClick = onOpenPermissions,
        )
    }

    SettingsSectionCard("悬浮手势与后台保活", colors) {
        SettingsSwitchRow("启用悬浮手势唤起", "底角上滑（完整模式）或侧边轻触呼出", gestureEnabled) {
            preferences.putBoolean(PurePastePreferences.OVERLAY_GESTURE, it)
            AndroidModeManager.reconcileBackgroundServices(context)
            if (it) PurePasteOverlayService.previewTriggerZones(context, 2_400L)
        }
        SectionDivider(colors.hairline)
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
        SectionDivider(colors.hairline)
        // 全应用唯一的「后台常驻保活」开关，统一经 reconcileBackgroundServices 生效
        SettingsSwitchRow("后台常驻保活", "保持局域网/Hub 同步与手势监听持续在线（关闭通知可零常驻栏）", keepAlive) {
            preferences.putBoolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, it)
            onKeepAliveChanged(it)
        }
    }

    SettingsSectionCard(
        title = if (runMode == AndroidRunMode.FULL) "面板高度与底角触发区（完整模式）" else "面板高度与侧边触发条（基础模式）",
        colors = colors,
    ) {
        SettingsSliderRow("弹窗高度占比", "$heightPct%", heightPct.toFloat(), 35f..90f) {
            heightPct = it.toInt()
            preferences.putInt(PurePastePreferences.OVERLAY_HEIGHT, heightPct)
            PurePasteOverlayService.notifyConfigChanged(context, restartMonitor = true)
        }
        if (runMode == AndroidRunMode.FULL) {
            SectionDivider(colors.hairline)
            SettingsSliderRow("左下触发区宽度", "${leftW}dp", leftW.toFloat(), 0f..180f, enabled = gestureEnabled) {
                leftW = it.toInt()
                preferences.putInt(PurePastePreferences.LEFT_TRIGGER_WIDTH, leftW)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(colors.hairline)
            SettingsSliderRow("左下触发区高度", "${leftH}dp", leftH.toFloat(), 0f..96f, enabled = gestureEnabled) {
                leftH = it.toInt()
                preferences.putInt(PurePastePreferences.LEFT_TRIGGER_HEIGHT, leftH)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(colors.hairline)
            SettingsSliderRow("右下触发区宽度", "${rightW}dp", rightW.toFloat(), 0f..180f, enabled = gestureEnabled) {
                rightW = it.toInt()
                preferences.putInt(PurePastePreferences.RIGHT_TRIGGER_WIDTH, rightW)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(colors.hairline)
            SettingsSliderRow("右下触发区高度", "${rightH}dp", rightH.toFloat(), 0f..96f, enabled = gestureEnabled) {
                rightH = it.toInt()
                preferences.putInt(PurePastePreferences.RIGHT_TRIGGER_HEIGHT, rightH)
                PurePasteOverlayService.previewTriggerZones(context)
            }
        } else {
            var sideW by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.TRIGGER_WIDTH, 18).coerceIn(10, 40)) }
            var sideH by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.TRIGGER_HEIGHT, 110).coerceIn(48, 260)) }
            val sideEdge = remember(prefGen) { preferences.string(PurePastePreferences.TRIGGER_EDGE, "right") }
            SectionDivider(colors.hairline)
            Row(
                modifier = Modifier.fillMaxWidth().alpha(if (gestureEnabled) 1f else 0.45f).padding(horizontal = 12.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("侧边触发位置", fontSize = 13.sp, modifier = Modifier.weight(1f))
                SegmentedPillBar(
                    options = listOf("left" to "左侧", "right" to "右侧"),
                    selectedKey = sideEdge,
                    enabled = gestureEnabled,
                    modifier = Modifier.width(156.dp),
                    onSelect = {
                        preferences.putString(PurePastePreferences.TRIGGER_EDGE, it)
                        PurePasteOverlayService.previewTriggerZones(context)
                    },
                )
            }
            SectionDivider(colors.hairline)
            SettingsSliderRow("侧边悬浮条宽度", "${sideW}dp", sideW.toFloat(), 10f..40f, enabled = gestureEnabled) {
                sideW = it.toInt(); preferences.putInt(PurePastePreferences.TRIGGER_WIDTH, sideW)
                PurePasteOverlayService.previewTriggerZones(context)
            }
            SectionDivider(colors.hairline)
            SettingsSliderRow("侧边悬浮条高度", "${sideH}dp", sideH.toFloat(), 48f..260f, enabled = gestureEnabled) {
                sideH = it.toInt(); preferences.putInt(PurePastePreferences.TRIGGER_HEIGHT, sideH)
                PurePasteOverlayService.previewTriggerZones(context)
            }
        }
    }

    Button(
        onClick = onShowOverlayNow,
        shape = CircleShape,
        colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
        contentPadding = PaddingValues(vertical = 0.dp),
        modifier = Modifier.fillMaxWidth().height(40.dp),
    ) { Text("立即预览悬浮剪贴板面板", fontSize = 13.sp, fontWeight = FontWeight.Medium) }
}

@Composable
private fun CaptureSettingsDetail(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    prefGen: Int,
    colors: PurePastePalette,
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

    SettingsSectionCard("采集类型", colors) {
        SettingsSwitchRow("纯文本", null, capText) { preferences.putBoolean(PurePastePreferences.CAPTURE_TEXT, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("HTML 富文本", null, capHtml) { preferences.putBoolean(PurePastePreferences.CAPTURE_HTML, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("RTF 富文本", null, capRtf) { preferences.putBoolean(PurePastePreferences.CAPTURE_RTF, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("图片", null, capImage) { preferences.putBoolean(PurePastePreferences.CAPTURE_IMAGE, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("文件", null, capFiles) { preferences.putBoolean(PurePastePreferences.CAPTURE_FILES, it) }
    }

    SettingsSectionCard("多格式并存采集优先级", colors) {
        val kindLabels = mapOf("files" to "文件", "image" to "图片", "html" to "HTML 富文本", "rtf" to "RTF 富文本", "text" to "纯文本")
        captureOrder.forEachIndexed { idx, kind ->
            Row(
                modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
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
                    modifier = Modifier.size(40.dp),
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
                    modifier = Modifier.size(40.dp),
                ) { Icon(LucideIcons.ChevronDown, "下移", modifier = Modifier.size(18.dp)) }
            }
            if (idx < captureOrder.lastIndex) SectionDivider(colors.hairline)
        }
    }

    SettingsSectionCard("体积上限（0 表示不限）", colors) {
        SettingsSliderRow("文本最大收录", if (maxTextMb == 0) "不限" else "$maxTextMb MB", maxTextMb.toFloat(), 0f..50f) {
            maxTextMb = it.toInt(); preferences.putInt(PurePastePreferences.MAX_TEXT_MB, maxTextMb)
        }
        SectionDivider(colors.hairline)
        SettingsSliderRow("图片最大收录", if (maxImageMb == 0) "不限" else "$maxImageMb MB", maxImageMb.toFloat(), 0f..300f) {
            maxImageMb = it.toInt(); preferences.putInt(PurePastePreferences.MAX_IMAGE_MB, maxImageMb)
        }
    }

    // 仅保留本机采集与脱敏保护开关；「允许同步敏感内容」统一收口在「多端同步」页面
    SettingsSectionCard("隐私与敏感内容保护", colors) {
        SettingsSwitchRow("收录系统敏感标记与密钥", "关闭时自动跳过密码管理器、私钥与 Token", collectSecrets) {
            preferences.putBoolean(PurePastePreferences.COLLECT_SECRETS, it)
        }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("敏感内容脱敏展示", "列表中默认遮罩，点击临时查看", redactSecrets) {
            preferences.putBoolean(PurePastePreferences.REDACT_SECRETS, it)
        }
    }

    SettingsSectionCard("排除来源应用（不采集这些应用复制的内容）", colors) {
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
                            .padding(start = 10.dp, end = 2.dp, top = 4.dp, bottom = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(LucideIcons.Smartphone, null, tint = colors.primary, modifier = Modifier.size(16.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(label, fontSize = 12.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (label != pkg) {
                                Text(pkg, fontSize = 10.5.sp, fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                        IconButton(
                            onClick = { saveExcluded(excludedPackages.filterNot { it == pkg }) },
                            modifier = Modifier.size(40.dp),
                        ) {
                            Icon(LucideIcons.X, contentDescription = "移除", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(16.dp))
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
                            color = colors.primary.copy(alpha = 0.10f),
                            modifier = Modifier.clip(CircleShape).clickable {
                                saveExcluded(excludedPackages + app.id)
                                Toast.makeText(context, "已排除 ${app.name}", Toast.LENGTH_SHORT).show()
                            },
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Icon(LucideIcons.Plus, null, tint = colors.primary, modifier = Modifier.size(13.dp))
                                Text(app.name, fontSize = 11.5.sp, color = colors.primary, fontWeight = FontWeight.Medium)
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
    colors: PurePastePalette,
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

    SettingsSectionCard("复制与粘贴行为", colors) {
        SettingsSwitchRow("复制时去除富文本格式", null, copyPlain) { preferences.putBoolean(PurePastePreferences.COPY_PLAIN, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("粘贴时去除富文本格式", null, pastePlain) { preferences.putBoolean(PurePastePreferences.PASTE_PLAIN, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("文件默认粘贴为路径", null, pastePath) { preferences.putBoolean(PurePastePreferences.PASTE_FILES_AS_PATH, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("复用时置顶更新使用时间", "再次复制/粘贴已有条目时将其刷新至最前", updateOnReuse) { preferences.putBoolean(PurePastePreferences.UPDATE_ON_REUSE, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("有备注时自动收藏", null, autoFavorite) { preferences.putBoolean(PurePastePreferences.AUTO_FAVORITE, it) }
        SectionDivider(colors.hairline)
        SettingsSliderRow("文件卡片显示上限", "$fileLimit 条", fileLimit.toFloat(), 1f..5f) {
            fileLimit = it.toInt(); preferences.putInt(PurePastePreferences.FILE_CARD_LIMIT, fileLimit)
        }
    }

    SettingsSectionCard("默认排序与分组", colors) {
        Box(modifier = Modifier.padding(10.dp)) {
            SegmentedPillBar(
                options = listOf("recent" to "最近使用", "created" to "创建时间", "frequent" to "使用次数"),
                selectedKey = sort,
                onSelect = { preferences.putString(PurePastePreferences.DEFAULT_SORT, it) },
            )
        }
        SectionDivider(colors.hairline)
        SettingsEntryRow(
            icon = LucideIcons.Bookmark,
            iconBg = colors.primary,
            title = "自定义分组管理",
            subtitle = "新建、排序、隐藏与颜色标记（多端同步）",
            badge = "${groups.size} 个",
            badgeColor = colors.primary,
            onClick = { showGroupManager = true },
        )
    }

    SettingsSectionCard("删除保护", colors) {
        SettingsSwitchRow("普通条目删除前二次确认", null, deleteConfirm) { preferences.putBoolean(PurePastePreferences.DELETE_CONFIRM, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("允许删除收藏条目", "默认关闭以防止误删重要收藏", delFav) { preferences.putBoolean(PurePastePreferences.ALLOW_DELETE_FAVORITE, it) }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("收藏条目仅在收藏分组内可删", null, delFavOnly, enabled = delFav) {
            preferences.putBoolean(PurePastePreferences.DELETE_FAVORITE_ONLY_IN_FAVORITE, it)
        }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("删除收藏条目时二次确认", null, delFavConfirm, enabled = delFav) {
            preferences.putBoolean(PurePastePreferences.DELETE_FAVORITE_CONFIRM, it)
        }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("允许删除置顶条目", "默认关闭以保护置顶常用内容", delPin) { preferences.putBoolean(PurePastePreferences.ALLOW_DELETE_PINNED, it) }
        SectionDivider(colors.hairline)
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
    colors: PurePastePalette,
    onReloadStorage: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val unit = remember(prefGen) { preferences.string(PurePastePreferences.RETENTION_UNIT, "day") }
    val (unitLabel, unitMax, retentionPresets) = remember(unit) {
        when (unit) {
            "hour" -> Triple("小时", 168, listOf(NumericPreset("6 小时", 6), NumericPreset("12 小时", 12), NumericPreset("24 小时", 24), NumericPreset("72 小时", 72), NumericPreset("168 小时", 168)))
            "week" -> Triple("周", 52, listOf(NumericPreset("1 周", 1), NumericPreset("2 周", 2), NumericPreset("4 周", 4), NumericPreset("12 周", 12), NumericPreset("52 周", 52)))
            "month" -> Triple("个月", 36, listOf(NumericPreset("1 个月", 1), NumericPreset("3 个月", 3), NumericPreset("6 个月", 6), NumericPreset("12 个月", 12), NumericPreset("36 个月", 36)))
            else -> Triple("天", 365, listOf(NumericPreset("7 天", 7), NumericPreset("14 天", 14), NumericPreset("30 天", 30), NumericPreset("90 天", 90), NumericPreset("365 天", 365)))
        }
    }
    var retentionVal by remember(prefGen, unit) {
        mutableIntStateOf(preferences.int(PurePastePreferences.RETENTION_VALUE, 30).coerceIn(1, unitMax))
    }
    var maxCount by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.MAX_COUNT, 0).coerceAtLeast(0)) }
    var maxStorageMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.MAX_STORAGE_MB, 0).coerceAtLeast(0)) }
    var triggerPct by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.STORAGE_TRIGGER_PERCENT, 90).coerceIn(50, 100)) }
    var targetPct by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.STORAGE_TARGET_PERCENT, 80).coerceIn(30, triggerPct)) }
    var showAdvancedCleanup by remember { mutableStateOf(false) }
    var numericDialog by remember { mutableStateOf<NumericDialogRequest?>(null) }

    SettingsSectionCard("本地占用明细", colors) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            val total = storageDetail.values.sum().coerceAtLeast(1L)
            Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text("总计占用", fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
                Text(formatBytesCompact(storageDetail.values.sum()), fontSize = 13.sp, fontFamily = FontFamily.Monospace, fontWeight = FontWeight.SemiBold)
            }
            val barColors = listOf(colors.primary, colors.success, colors.teal, colors.warning, colors.purple)
            Row(
                modifier = Modifier.fillMaxWidth().height(7.dp).clip(CircleShape).background(MaterialTheme.colorScheme.surfaceVariant),
                horizontalArrangement = Arrangement.spacedBy(1.dp),
            ) {
                storageDetail.entries.forEachIndexed { idx, (_, bytes) ->
                    if (bytes > 0) {
                        Box(modifier = Modifier.weight((bytes.toFloat() / total).coerceAtLeast(0.02f)).fillMaxHeight().background(barColors[idx % barColors.size]))
                    }
                }
            }
            storageDetail.entries.forEachIndexed { idx, (label, bytes) ->
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                    Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(barColors[idx % barColors.size]))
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

    SettingsSectionCard("历史保留与容量上限（24 小时未同步宽限）", colors) {
        Box(modifier = Modifier.padding(10.dp)) {
            SegmentedPillBar(
                options = listOf("hour" to "小时", "day" to "天", "week" to "周", "month" to "月", "forever" to "永久"),
                selectedKey = unit,
                onSelect = { nextUnit ->
                    val nextMax = when (nextUnit) {
                        "hour" -> 168
                        "week" -> 52
                        "month" -> 36
                        else -> 365
                    }
                    preferences.putString(PurePastePreferences.RETENTION_UNIT, nextUnit)
                    if (nextUnit != "forever") {
                        val clamped = retentionVal.coerceIn(1, nextMax)
                        retentionVal = clamped
                        preferences.putInt(PurePastePreferences.RETENTION_VALUE, clamped)
                    }
                },
            )
        }
        if (unit != "forever") {
            SectionDivider(colors.hairline)
            PresetNumericPickerRow(
                title = "保留时长",
                subtitle = "范围 1~$unitMax $unitLabel，点击数值可精确输入",
                valueText = "$retentionVal $unitLabel",
                selectedValue = retentionVal,
                presets = retentionPresets,
                colors = colors,
                onSelectPreset = { v ->
                    retentionVal = v
                    preferences.putInt(PurePastePreferences.RETENTION_VALUE, v)
                },
                onOpenCustomDialog = {
                    numericDialog = NumericDialogRequest(
                        title = "自定义保留时长",
                        unit = unitLabel,
                        currentValue = retentionVal,
                        minValue = 1,
                        maxValue = unitMax,
                        onConfirm = { v ->
                            retentionVal = v
                            preferences.putInt(PurePastePreferences.RETENTION_VALUE, v)
                        },
                    )
                },
            )
        }
        SectionDivider(colors.hairline)
        PresetNumericPickerRow(
            title = "最大保留条数",
            subtitle = "超出时按时间淘汰未收藏普通记录",
            valueText = if (maxCount == 0) "不限" else "$maxCount 条",
            selectedValue = maxCount,
            presets = listOf(
                NumericPreset("不限", 0),
                NumericPreset("500", 500),
                NumericPreset("1000", 1000),
                NumericPreset("3000", 3000),
                NumericPreset("10000", 10000),
            ),
            colors = colors,
            onSelectPreset = { v ->
                maxCount = v
                preferences.putInt(PurePastePreferences.MAX_COUNT, v)
            },
            onOpenCustomDialog = {
                numericDialog = NumericDialogRequest(
                    title = "自定义最大保留条数",
                    unit = "条",
                    currentValue = maxCount,
                    minValue = 0,
                    maxValue = 50_000,
                    zeroLabel = "填 0 表示不限制条数",
                    onConfirm = { v ->
                        maxCount = v
                        preferences.putInt(PurePastePreferences.MAX_COUNT, v)
                    },
                )
            },
        )
        SectionDivider(colors.hairline)
        PresetNumericPickerRow(
            title = "最大本地存储空间",
            subtitle = "含图片与托管文件；外置 SAF 文件不占应用空间",
            valueText = formatLimitMbLabel(maxStorageMb, zeroText = "不限"),
            selectedValue = maxStorageMb,
            presets = listOf(
                NumericPreset("不限", 0),
                NumericPreset("256 MB", 256),
                NumericPreset("512 MB", 512),
                NumericPreset("1 GB", 1024),
                NumericPreset("2 GB", 2048),
                NumericPreset("5 GB", 5120),
            ),
            colors = colors,
            onSelectPreset = { v ->
                maxStorageMb = v
                preferences.putInt(PurePastePreferences.MAX_STORAGE_MB, v)
            },
            onOpenCustomDialog = {
                numericDialog = NumericDialogRequest(
                    title = "自定义最大存储空间",
                    unit = "MB",
                    currentValue = maxStorageMb,
                    minValue = 0,
                    maxValue = 20_480,
                    zeroLabel = "填 0 表示不限制存储空间",
                    onConfirm = { v ->
                        maxStorageMb = v
                        preferences.putInt(PurePastePreferences.MAX_STORAGE_MB, v)
                    },
                )
            },
        )
        SectionDivider(colors.hairline)
        ExpandableSectionHeader(
            title = "高级清理策略",
            summary = if (maxStorageMb > 0) "水位 $triggerPct% → $targetPct%" else "未设存储上限",
            expanded = showAdvancedCleanup,
            onToggle = { showAdvancedCleanup = !showAdvancedCleanup },
        )
        AnimatedVisibility(
            visible = showAdvancedCleanup,
            enter = expandVertically() + fadeIn(),
            exit = shrinkVertically() + fadeOut(),
        ) {
            Column {
                SectionDivider(colors.hairline)
                SettingsSliderRow("触发清理阈值", "$triggerPct%", triggerPct.toFloat(), 50f..100f, enabled = maxStorageMb > 0) {
                    triggerPct = it.toInt().coerceIn(50, 100)
                    preferences.putInt(PurePastePreferences.STORAGE_TRIGGER_PERCENT, triggerPct)
                    if (targetPct > triggerPct) {
                        targetPct = triggerPct
                        preferences.putInt(PurePastePreferences.STORAGE_TARGET_PERCENT, targetPct)
                    }
                }
                SectionDivider(colors.hairline)
                SettingsSliderRow("清理目标水位", "$targetPct%", targetPct.toFloat(), 30f..triggerPct.toFloat(), enabled = maxStorageMb > 0) {
                    targetPct = it.toInt().coerceIn(30, triggerPct)
                    preferences.putInt(PurePastePreferences.STORAGE_TARGET_PERCENT, targetPct)
                }
            }
        }
    }

    numericDialog?.let { req ->
        NumericInputDialog(request = req, colors = colors, onDismiss = { numericDialog = null })
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SyncSettingsDetail(
    runtime: PurePasteRuntime,
    preferences: PurePastePreferences,
    prefGen: Int,
    colors: PurePastePalette,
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
    val redactSecrets = remember(prefGen) { preferences.boolean(PurePastePreferences.REDACT_SECRETS, true) }
    var autoUploadMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.AUTO_UPLOAD_MB, 10).coerceAtLeast(0)) }
    var autoDownloadMb by remember(prefGen) { mutableIntStateOf(preferences.int(PurePastePreferences.AUTO_DOWNLOAD_MB, 100).coerceAtLeast(0)) }

    val state by runtime.database.syncDao().observeState().collectAsState(initial = null)
    val allPeers by runtime.allPeers.collectAsState(initial = emptyList())
    val activePeers = remember(allPeers) { allPeers.filter { !it.isActivelyRevoked } }
    val revokedPeers = remember(allPeers) { allPeers.filter { it.isActivelyRevoked } }
    val discovered by runtime.discoveredPeers.collectAsState()
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val hubConnected by runtime.hubConnected.collectAsState()
    val pairedIds = remember(activePeers) { activePeers.map { it.deviceId }.toSet() }
    val onlineCount = remember(activePeers, onlinePeerIds) {
        activePeers.count { it.deviceId.lowercase() in onlinePeerIds }
    }

    // 进入同步设置时自动续期 mDNS 组播租约并唤醒 LAN
    LaunchedEffect(Unit) {
        runtime.onAppForegrounded()
    }

    var editingDeviceName by remember { mutableStateOf(false) }
    var spaceNameDraft by remember(state?.spaceName) { mutableStateOf(state?.spaceName?.ifBlank { "我的同步空间" } ?: "我的同步空间") }
    var deviceNameDraft by remember(prefGen) { mutableStateOf(preferences.string(PurePastePreferences.CUSTOM_DEVICE_NAME, "")) }
    var reconnectingAll by remember { mutableStateOf(false) }

    var pairingSheetTab by remember { mutableStateOf<String?>(null) } // "qr" or "paste"
    var qrPayload by remember { mutableStateOf<String?>(null) }
    var qrError by remember { mutableStateOf<String?>(null) }
    var pasteLinkDraft by remember { mutableStateOf("") }

    var hubUrl by remember { mutableStateOf(runtime.configuredHubUrl()) }
    var hubToken by remember { mutableStateOf("") }
    var hubSpkiPin by remember { mutableStateOf(runtime.configuredHubSpkiPin()) }
    // 打开同步设置或切换空间/轮换密钥后回填已保存的 hub_token，直接明文展示且保存后绝不清空
    LaunchedEffect(state?.spaceId, state?.keyEpoch) {
        hubUrl = runtime.configuredHubUrl()
        hubToken = runtime.configuredHubToken()
        hubSpkiPin = runtime.configuredHubSpkiPin()
    }
    val hubConfigured = remember(prefGen, hubUrl, state?.spaceId) { syncOn && runtime.configuredHubUrl().isNotBlank() }

    var hubTestResult by remember { mutableStateOf<Pair<Boolean, String>?>(null) }
    var hubTesting by remember { mutableStateOf(false) }
    var showCloudRecordsSheet by remember { mutableStateOf(false) }
    var numericDialog by remember { mutableStateOf<NumericDialogRequest?>(null) }

    var removePeerConfirm by remember { mutableStateOf<PeerWithStatus?>(null) }
    var showRotateConfirm by remember { mutableStateOf(false) }
    var showLeaveSpaceConfirm by remember { mutableStateOf(false) }
    var showResetCloudConfirm by remember { mutableStateOf(false) }
    var resettingCloud by remember { mutableStateOf(false) }

    fun copyPlainWithMarker(label: String, text: String, originTag: String) {
        val cm = context.getSystemService(ClipboardManager::class.java)
        val clip = ClipData.newPlainText(label, text).apply {
            description.extras = PersistableBundle().apply {
                putString(ClipboardCaptureController.ORIGIN_EXTRA, originTag)
            }
        }
        cm?.setPrimaryClip(clip)
        Toast.makeText(context, "已复制 $label", Toast.LENGTH_SHORT).show()
    }

    // 0. 顶部「当前同步空间」Hero Card
    val currentSpaceId = state?.spaceId.orEmpty()
    val currentEpoch = state?.keyEpoch ?: 1L
    val resolvedName = remember(prefGen) { runtime.resolvedDeviceName() }
    val lanPort = runtime.boundLanPort

    Surface(
        shape = RoundedCornerShape(16.dp),
        color = colors.surfaceBg,
        modifier = Modifier
            .fillMaxWidth()
            .border(0.8.dp, colors.primary.copy(alpha = 0.22f), RoundedCornerShape(16.dp)),
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(
                    modifier = Modifier.size(34.dp).clip(RoundedCornerShape(10.dp)).background(colors.primary.copy(alpha = 0.12f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(LucideIcons.MonitorSmartphone, null, tint = colors.primary, modifier = Modifier.size(18.dp))
                }
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(
                            text = state?.spaceName?.ifBlank { "我的同步空间" } ?: "当前同步空间",
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Bold,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false),
                        )
                        Surface(shape = CircleShape, color = colors.primary.copy(alpha = 0.12f)) {
                            Text(
                                text = "Epoch #$currentEpoch",
                                fontSize = 10.5.sp,
                                fontWeight = FontWeight.SemiBold,
                                fontFamily = FontFamily.Monospace,
                                color = colors.primary,
                                modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
                            )
                        }
                    }
                    Text(
                        text = if (lanOn && lanPort > 0) "本机：$resolvedName · LAN 端口 :$lanPort" else "本机：$resolvedName · 局域网未监听",
                        fontSize = 11.5.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                IconButton(
                    onClick = { editingDeviceName = !editingDeviceName },
                    modifier = Modifier.size(40.dp),
                ) {
                    Icon(
                        imageVector = if (editingDeviceName) LucideIcons.X else LucideIcons.Pencil,
                        contentDescription = "编辑本机名称",
                        tint = colors.primary,
                        modifier = Modifier.size(17.dp),
                    )
                }
            }

            // 空间名称与本机名称内联编辑区
            AnimatedVisibility(visible = editingDeviceName) {
                val defaultDeviceName = remember { preferences.defaultSystemDeviceName() }
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text("同步空间名称", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            CompactInputField(
                                value = spaceNameDraft,
                                onValueChange = { spaceNameDraft = it },
                                placeholder = "我的同步空间",
                                modifier = Modifier.weight(1f),
                            )
                            CompactPrimaryButton("保存") {
                                scope.launch {
                                    val saved = runtime.updateSpaceName(spaceNameDraft)
                                    spaceNameDraft = saved
                                    Toast.makeText(context, "空间名称已更新为「$saved」", Toast.LENGTH_SHORT).show()
                                }
                            }
                        }
                    }
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text("本机设备名称", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            CompactInputField(
                                value = deviceNameDraft,
                                onValueChange = { deviceNameDraft = it },
                                placeholder = "留空使用默认：$defaultDeviceName",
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
            }

            // 完整 spaceId + 一键复制
            Surface(
                shape = RoundedCornerShape(10.dp),
                color = colors.fieldBg,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(start = 10.dp, end = 2.dp, top = 4.dp, bottom = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("空间 ID（Space ID）", fontSize = 10.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Text(
                            text = currentSpaceId.ifBlank { "尚未初始化" },
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace,
                            color = MaterialTheme.colorScheme.onSurface,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    IconButton(
                        onClick = {
                            if (currentSpaceId.isNotBlank()) {
                                copyPlainWithMarker("空间 ID", currentSpaceId, "space_id")
                            }
                        },
                        enabled = currentSpaceId.isNotBlank(),
                        modifier = Modifier.size(40.dp),
                    ) {
                        Icon(LucideIcons.Copy, contentDescription = "复制空间 ID", tint = colors.primary, modifier = Modifier.size(16.dp))
                    }
                }
            }

            // 双实时状态胶囊 + 立即重连
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                val lanPillColor = when {
                    !syncOn || !lanOn -> colors.muted
                    onlineCount > 0 -> colors.success
                    else -> colors.primary
                }
                val lanPillText = when {
                    !syncOn || !lanOn -> "局域网已关闭"
                    else -> "局域网 $onlineCount 台在线"
                }
                StatusPill(text = lanPillText, color = lanPillColor)

                val hubPillColor = when {
                    !hubConfigured -> colors.muted
                    hubConnected -> colors.success
                    else -> colors.warning
                }
                val hubPillText = when {
                    !hubConfigured -> "Go Hub 未配置"
                    hubConnected -> "Go Hub 已连接"
                    else -> "Go Hub 重连中"
                }
                StatusPill(text = hubPillText, color = hubPillColor)

                Spacer(Modifier.weight(1f))

                FilledTonalButton(
                    onClick = {
                        if (reconnectingAll) return@FilledTonalButton
                        reconnectingAll = true
                        scope.launch {
                            runCatching { runtime.reconnectAll() }
                            reconnectingAll = false
                            Toast.makeText(context, "已触发局域网与 Go Hub 重连", Toast.LENGTH_SHORT).show()
                        }
                    },
                    enabled = syncOn && !reconnectingAll,
                    shape = CircleShape,
                    contentPadding = PaddingValues(horizontal = 11.dp, vertical = 0.dp),
                    modifier = Modifier.height(30.dp),
                ) {
                    Text(if (reconnectingAll) "重连中…" else "立即重连", fontSize = 11.5.sp, fontWeight = FontWeight.Medium)
                }
            }
        }
    }

    // 1. Block 1: 局域网与配对设备
    SettingsSectionCard("局域网与配对设备", colors) {
        SettingsSwitchRow("启用多端同步", "局域网满速直连与可选 Go Hub 中转", syncOn) {
            preferences.putBoolean("sync_enabled", it)
            runtime.setSyncEnabled(it)
        }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("启用局域网直连", "同 Wi-Fi / 热点下端到端加密直传（无需 Hub）", lanOn, enabled = syncOn) {
            preferences.putBoolean(PurePastePreferences.LAN_ENABLED, it)
            runtime.setLanEnabled(it)
        }
        SectionDivider(colors.hairline)
        SettingsSwitchRow("远端同步自动写入剪贴板", "收到其他设备的新记录时自动写入本机剪贴板", autoWrite, enabled = syncOn) {
            preferences.putBoolean(PurePastePreferences.AUTO_WRITE_CLIPBOARD, it)
        }
        SectionDivider(colors.hairline)
        // 全应用唯一的「允许同步敏感内容」开关
        SettingsSwitchRow("允许同步敏感内容", "默认关闭，密码与私钥仅保留在本机（不追溯历史）", syncSensitive, enabled = syncOn) {
            preferences.putBoolean(PurePastePreferences.SYNC_SENSITIVE, it)
        }

        SectionDivider(colors.hairline)

        // 紧凑「添加设备 / 配对」操作栏
        Column(modifier = Modifier.padding(12.dp).alpha(if (syncOn) 1f else 0.45f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("添加设备 / 配对", fontSize = 12.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Row(horizontalArrangement = Arrangement.spacedBy(7.dp), modifier = Modifier.fillMaxWidth()) {
                CompactPrimaryButton("出示二维码", enabled = syncOn, modifier = Modifier.weight(1.05f)) {
                    pairingSheetTab = "qr"
                    qrPayload = null
                    qrError = null
                    scope.launch {
                        runCatching { runtime.pairingQrPayload() }
                            .onSuccess { qrPayload = it }
                            .onFailure { qrError = "无法生成二维码：${it.message}" }
                    }
                }
                CompactOutlinedButton("扫码加入", enabled = syncOn, modifier = Modifier.weight(0.95f), onClick = onOpenScanner)
                CompactOutlinedButton("粘贴链接", enabled = syncOn, modifier = Modifier.weight(0.95f)) {
                    pasteLinkDraft = ""
                    pairingSheetTab = "paste"
                }
            }
        }

        SectionDivider(colors.hairline)

        // 已配对设备列表（真实在线数：在线 X / 已配对 Y）
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(7.dp)) {
            Text(
                text = "配对设备（在线 $onlineCount / 已配对 ${activePeers.size}）",
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            if (activePeers.isEmpty()) {
                Text("暂无已配对设备，可通过上方扫码或点击下方附近设备配对。", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            } else {
                activePeers.forEach { peer ->
                    val isOnline = peer.deviceId.lowercase() in onlinePeerIds
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.35f))
                            .padding(start = 10.dp, end = 4.dp, top = 7.dp, bottom = 7.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Box(
                            modifier = Modifier.size(8.dp).clip(CircleShape)
                                .background(if (isOnline) colors.success else colors.muted),
                        )
                        Column(modifier = Modifier.weight(1f)) {
                            Text(peer.deviceName, fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(
                                text = "${platformDisplayName(peer.platform)} · ${if (isOnline) peer.lanHost?.let { "$it:${peer.lanPort ?: ""}" } ?: "在线" else "离线"}",
                                fontSize = 11.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        TextButton(
                            onClick = { scope.launch { runtime.reconnectPeer(peer.deviceId) } },
                            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                        ) { Text("重连", fontSize = 12.sp) }
                        TextButton(
                            onClick = { removePeerConfirm = peer },
                            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                        ) { Text("移除", fontSize = 12.sp, color = colors.danger) }
                    }
                }
            }

            if (revokedPeers.isNotEmpty()) {
                Spacer(Modifier.height(2.dp))
                Text("已撤销设备（${revokedPeers.size}）", fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                revokedPeers.forEach { peer ->
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Box(modifier = Modifier.size(7.dp).clip(CircleShape).background(colors.danger.copy(alpha = 0.6f)))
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

        SectionDivider(colors.hairline)

        // 附近未配对设备发现
        val unpairedDiscovered = remember(discovered, pairedIds) { discovered.filter { it.deviceId !in pairedIds } }
        Column(modifier = Modifier.padding(12.dp).alpha(if (syncOn && lanOn) 1f else 0.45f), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = "附近可配对设备（${unpairedDiscovered.size} 台）",
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f),
                )
                Row(
                    modifier = Modifier
                        .clip(CircleShape)
                        .clickable(enabled = syncOn && lanOn) {
                            runtime.refreshLanDiscovery()
                            Toast.makeText(context, "正在刷新局域网设备发现…", Toast.LENGTH_SHORT).show()
                        }
                        .padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Icon(LucideIcons.RefreshCw, null, tint = colors.primary, modifier = Modifier.size(14.dp))
                    Text("刷新扫描", fontSize = 12.sp, color = colors.primary, fontWeight = FontWeight.Medium)
                }
            }
            if (unpairedDiscovered.isEmpty()) {
                Text(
                    text = "同一 Wi-Fi 下将自动发现其他 PurePaste 设备，点击即可核对 6 位比对码直连。",
                    fontSize = 11.5.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    lineHeight = 16.sp,
                )
            } else {
                unpairedDiscovered.forEach { d ->
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .background(MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f))
                            .clickable(enabled = syncOn && lanOn && !pairingBusy) { onPairDiscoveredPeer(d) }
                            .padding(horizontal = 10.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(9.dp),
                    ) {
                        Icon(platformDeviceIcon(d.platform), null, tint = colors.primary, modifier = Modifier.size(20.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(d.name.ifBlank { d.host }, fontSize = 13.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text("${platformDisplayName(d.platform)} · ${d.host}:${d.port}", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        CompactPrimaryButton("配对", enabled = syncOn && lanOn && !pairingBusy, height = 30.dp) {
                            onPairDiscoveredPeer(d)
                        }
                    }
                }
            }
        }
    }

    // 2. Block 2: 自建 Go Hub（跨公网与离线中转）
    SettingsSectionCard("自建 Go Hub（跨公网与离线中转）", colors) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            LabeledInputField(
                label = "Hub HTTPS 地址",
                value = hubUrl,
                onValueChange = { hubUrl = it; hubTestResult = null },
                placeholder = "例如 https://sync.example.com",
            )
            // CRITICAL: hub_token 明文展示、自动回填、保存绝不清空，且带一键复制按钮
            LabeledInputField(
                label = "访问凭证 hub_token",
                value = hubToken,
                onValueChange = { hubToken = it; hubTestResult = null },
                placeholder = "填写自建 Go Hub 的访问凭证",
                trailing = {
                    IconButton(
                        onClick = {
                            if (hubToken.isNotBlank()) {
                                copyPlainWithMarker("hub_token", hubToken, "hub_token")
                            }
                        },
                        enabled = hubToken.isNotBlank(),
                        modifier = Modifier.size(38.dp),
                    ) {
                        Icon(
                            imageVector = LucideIcons.Copy,
                            contentDescription = "复制 hub_token",
                            tint = if (hubToken.isNotBlank()) colors.primary else colors.muted,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                },
            )
            LabeledInputField(
                label = "证书指纹 SPKI（正规域名证书留空）",
                value = hubSpkiPin,
                onValueChange = { hubSpkiPin = it; hubTestResult = null },
                placeholder = "自签 Hub 填写 32 字节 Base64URL 指纹",
            )

            Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                CompactPrimaryButton("保存并连接", enabled = syncOn && hubUrl.isNotBlank() && hubToken.isNotBlank(), height = 34.dp) {
                    scope.launch {
                        val trimmedToken = hubToken.trim()
                        runCatching { runtime.configureHub(hubUrl, trimmedToken, hubSpkiPin) }
                            .onSuccess {
                                hubUrl = runtime.configuredHubUrl()
                                hubToken = trimmedToken
                                hubSpkiPin = runtime.configuredHubSpkiPin()
                                hubTestResult = true to "配置已保存并尝试连接"
                                Toast.makeText(context, "Go Hub 配置已保存并连接", Toast.LENGTH_SHORT).show()
                            }
                            .onFailure {
                                hubTestResult = false to "保存失败：${it.message}"
                            }
                    }
                }
                CompactOutlinedButton("测试连接", enabled = hubUrl.isNotBlank() && !hubTesting, height = 34.dp) {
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
                    CompactOutlinedButton("断开", height = 34.dp) {
                        scope.launch {
                            runtime.disableHub()
                            hubUrl = ""
                            hubToken = ""
                            hubSpkiPin = ""
                            hubTestResult = null
                            Toast.makeText(context, "已切回纯局域网模式", Toast.LENGTH_SHORT).show()
                        }
                    }
                }
            }

            FilledTonalButton(
                onClick = { showCloudRecordsSheet = true },
                shape = CircleShape,
                modifier = Modifier.fillMaxWidth().height(36.dp),
            ) {
                Icon(LucideIcons.Cloud, contentDescription = null, modifier = Modifier.size(16.dp))
                Spacer(Modifier.width(6.dp))
                Text("查看云端记录与设备", fontSize = 12.5.sp, fontWeight = FontWeight.Medium)
            }

            hubTestResult?.let { (ok, msg) ->
                Text(
                    text = msg,
                    fontSize = 11.5.sp,
                    color = if (ok) colors.success else colors.danger,
                )
            }
        }

        SectionDivider(colors.hairline)
        PresetNumericPickerRow(
            title = "大文件自动上传阈值",
            subtitle = "超出该体积的文件仅在手动点击云端图标时上传 Hub",
            valueText = formatLimitMbLabel(autoUploadMb, zeroText = "仅手动"),
            selectedValue = autoUploadMb,
            enabled = syncOn,
            presets = listOf(
                NumericPreset("仅手动", 0),
                NumericPreset("10 MB", 10),
                NumericPreset("25 MB", 25),
                NumericPreset("50 MB", 50),
                NumericPreset("100 MB", 100),
            ),
            colors = colors,
            onSelectPreset = { v ->
                autoUploadMb = v
                preferences.putInt(PurePastePreferences.AUTO_UPLOAD_MB, v)
            },
            onOpenCustomDialog = {
                numericDialog = NumericDialogRequest(
                    title = "大文件自动上传阈值",
                    unit = "MB",
                    currentValue = autoUploadMb,
                    minValue = 0,
                    maxValue = 1024,
                    zeroLabel = "填 0 表示大文件仅手动上传",
                    onConfirm = { v ->
                        autoUploadMb = v
                        preferences.putInt(PurePastePreferences.AUTO_UPLOAD_MB, v)
                    },
                )
            },
        )
        SectionDivider(colors.hairline)
        PresetNumericPickerRow(
            title = "远端文件自动下载阈值",
            subtitle = "超出该体积的远端文件点击后直写至 SAF 所选位置",
            valueText = formatLimitMbLabel(autoDownloadMb, zeroText = "仅手动"),
            selectedValue = autoDownloadMb,
            enabled = syncOn,
            presets = listOf(
                NumericPreset("仅手动", 0),
                NumericPreset("20 MB", 20),
                NumericPreset("50 MB", 50),
                NumericPreset("100 MB", 100),
                NumericPreset("256 MB", 256),
            ),
            colors = colors,
            onSelectPreset = { v ->
                autoDownloadMb = v
                preferences.putInt(PurePastePreferences.AUTO_DOWNLOAD_MB, v)
            },
            onOpenCustomDialog = {
                numericDialog = NumericDialogRequest(
                    title = "远端文件自动下载阈值",
                    unit = "MB",
                    currentValue = autoDownloadMb,
                    minValue = 0,
                    maxValue = 2048,
                    zeroLabel = "填 0 表示远端文件仅手动下载",
                    onConfirm = { v ->
                        autoDownloadMb = v
                        preferences.putInt(PurePastePreferences.AUTO_DOWNLOAD_MB, v)
                    },
                )
            },
        )
    }

    // 3. Block 3: 安全与危险操作（视觉独立危险区）
    if (currentSpaceId.isNotBlank()) {
        Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Text(
                text = "安全与危险操作",
                fontSize = 11.5.sp,
                fontWeight = FontWeight.SemiBold,
                color = colors.danger,
                modifier = Modifier.padding(start = 5.dp),
            )
            Surface(
                shape = RoundedCornerShape(14.dp),
                color = colors.surfaceBg,
                modifier = Modifier
                    .fillMaxWidth()
                    .border(0.8.dp, colors.danger.copy(alpha = 0.30f), RoundedCornerShape(14.dp)),
            ) {
                Column {
                    if (currentEpoch >= 1L) {
                        DangerActionRow(
                            title = "轮换空间同步密钥 (Epoch #$currentEpoch)",
                            subtitle = "升级密钥代次并向已配对设备分发新密钥，同时切代清理旧云端密文",
                            buttonText = "轮换密钥",
                            isDestructive = false,
                            colors = colors,
                            onClick = { showRotateConfirm = true },
                        )
                    }
                    if (runtime.configuredHubUrl().isNotBlank()) {
                        SectionDivider(colors.hairline)
                        DangerActionRow(
                            title = "清空云端空间数据…",
                            subtitle = "清除 Go Hub 上全部密文快照与大文件，不影响各设备本地历史且不回推旧记录",
                            buttonText = if (resettingCloud) "清空中…" else "清空云端…",
                            enabled = !resettingCloud,
                            isDestructive = true,
                            colors = colors,
                            onClick = { showResetCloudConfirm = true },
                        )
                    }
                    SectionDivider(colors.hairline)
                    DangerActionRow(
                        title = "离开当前同步空间…",
                        subtitle = "退出当前空间并自动新建独立本地同步空间，100% 保留本机剪贴板历史",
                        buttonText = "离开空间…",
                        isDestructive = true,
                        colors = colors,
                        onClick = { showLeaveSpaceConfirm = true },
                    )
                }
            }
        }
    }

    // 统一配对抽屉（出示二维码 / 粘贴链接）
    pairingSheetTab?.let { activeTab ->
        ModalBottomSheet(onDismissRequest = { pairingSheetTab = null }) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = 18.dp, vertical = 4.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                MobileSheetHeader(
                    icon = LucideIcons.MonitorSmartphone,
                    iconBg = colors.primary,
                    title = "添加设备与配对",
                    subtitle = "空间 #${currentSpaceId.take(8).ifBlank { "未创建" }} · 仅支持协议 v3",
                    onClose = { pairingSheetTab = null },
                )
                SegmentedPillBar(
                    options = listOf("qr" to "出示二维码", "paste" to "粘贴链接"),
                    selectedKey = activeTab,
                    onSelect = { next ->
                        pairingSheetTab = next
                        if (next == "qr" && qrPayload == null && qrError == null) {
                            scope.launch {
                                runCatching { runtime.pairingQrPayload() }
                                    .onSuccess { qrPayload = it }
                                    .onFailure { qrError = "无法生成二维码：${it.message}" }
                            }
                        }
                    },
                )
                if (activeTab == "qr") {
                    if (qrError != null) {
                        Text(qrError.orEmpty(), fontSize = 12.sp, color = colors.danger)
                        CompactOutlinedButton("重试生成") {
                            qrError = null
                            scope.launch {
                                runCatching { runtime.pairingQrPayload() }
                                    .onSuccess { qrPayload = it }
                                    .onFailure { qrError = "无法生成二维码：${it.message}" }
                            }
                        }
                    } else if (qrPayload == null) {
                        Box(modifier = Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
                            CircularProgressIndicator(modifier = Modifier.size(28.dp), strokeWidth = 2.4.dp)
                        }
                    } else {
                        val payload = qrPayload!!
                        Column(
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(10.dp),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Box(
                                modifier = Modifier
                                    .size(216.dp)
                                    .clip(RoundedCornerShape(16.dp))
                                    .background(Color.White)
                                    .border(0.6.dp, Color.Black.copy(alpha = 0.08f), RoundedCornerShape(16.dp))
                                    .padding(10.dp),
                            ) {
                                PairingQrImage(payload, modifier = Modifier.fillMaxSize())
                            }
                            Text(
                                text = "请使用另一台设备的 PurePaste 扫描此二维码，并在两端核对 6 位比对码一致。",
                                fontSize = 12.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                            FilledTonalButton(
                                onClick = { copyPlainWithMarker("配对链接", payload, "pairing_link") },
                                shape = CircleShape,
                                modifier = Modifier.fillMaxWidth().height(38.dp),
                            ) {
                                Icon(LucideIcons.Copy, null, modifier = Modifier.size(15.dp))
                                Spacer(Modifier.width(6.dp))
                                Text("复制配对链接", fontSize = 13.sp)
                            }
                        }
                    }
                } else {
                    LabeledInputField(
                        label = "配对链接或配对码",
                        value = pasteLinkDraft,
                        onValueChange = { pasteLinkDraft = it },
                        placeholder = "粘贴 purepaste://pair?data=... 或配对 JSON",
                        singleLine = false,
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        OutlinedButton(
                            onClick = {
                                val cm = context.getSystemService(ClipboardManager::class.java)
                                val clipText = cm?.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString()?.trim().orEmpty()
                                if (clipText.isNotEmpty()) {
                                    pasteLinkDraft = clipText
                                } else {
                                    Toast.makeText(context, "剪贴板中暂无文本内容", Toast.LENGTH_SHORT).show()
                                }
                            },
                            shape = CircleShape,
                            modifier = Modifier.weight(1f).height(38.dp),
                        ) { Text("读取剪贴板", fontSize = 12.5.sp) }
                        Button(
                            onClick = {
                                val raw = pasteLinkDraft.trim()
                                if (raw.isNotEmpty()) {
                                    pairingSheetTab = null
                                    onPairWithPayload(raw)
                                }
                            },
                            enabled = pasteLinkDraft.isNotBlank() && !pairingBusy,
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                            modifier = Modifier.weight(1.2f).height(38.dp),
                        ) { Text("发起配对", fontSize = 12.5.sp) }
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    if (showCloudRecordsSheet) {
        CloudRecordsBottomSheet(
            runtime = runtime,
            redactSecrets = redactSecrets,
            hubConfigured = hubConfigured,
            hubConnected = hubConnected,
            onDismiss = { showCloudRecordsSheet = false },
        )
    }

    numericDialog?.let { req ->
        NumericInputDialog(request = req, colors = colors, onDismiss = { numericDialog = null })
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
                }) { Text("移除", color = colors.danger) }
            },
            dismissButton = { TextButton(onClick = { removePeerConfirm = null }) { Text("取消") } },
        )
    }

    if (showRotateConfirm) {
        AlertDialog(
            onDismissRequest = { showRotateConfirm = false },
            title = { Text("轮换空间同步密钥？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("将把空间密钥升级至 Epoch #${currentEpoch + 1}：若已配置 Go Hub 会先执行云端切代（清空旧代次密文），随后向已配对在线设备分发新密钥，离线设备重连后自动补齐。", fontSize = 13.sp) },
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
                }) { Text("确认清空云端", color = colors.danger) }
            },
            dismissButton = { TextButton(onClick = { showResetCloudConfirm = false }) { Text("取消") } },
        )
    }

    if (showLeaveSpaceConfirm) {
        AlertDialog(
            onDismissRequest = { showLeaveSpaceConfirm = false },
            title = { Text("离开当前同步空间？", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = { Text("将清除已配对设备列表与 Hub 配置，完整保留本机已保存的剪贴板历史，并自动新建一个独立的本地同步空间。", fontSize = 13.sp) },
            confirmButton = {
                TextButton(onClick = {
                    showLeaveSpaceConfirm = false
                    scope.launch {
                        runCatching { runtime.leaveCurrentSpace() }
                            .onSuccess {
                                hubUrl = ""
                                hubToken = ""
                                hubSpkiPin = ""
                                hubTestResult = null
                                qrPayload = null
                                Toast.makeText(context, "已离开原空间并新建独立同步空间", Toast.LENGTH_SHORT).show()
                            }
                            .onFailure { Toast.makeText(context, "操作失败：${it.message}", Toast.LENGTH_SHORT).show() }
                    }
                }) { Text("确认离开", color = colors.danger) }
            },
            dismissButton = { TextButton(onClick = { showLeaveSpaceConfirm = false }) { Text("取消") } },
        )
    }
}

@Composable
private fun AboutSettingsDetail(
    preferences: PurePastePreferences,
    prefGen: Int,
    colors: PurePastePalette,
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
    var showAdvancedSource by remember { mutableStateOf(false) }
    var statusText by remember { mutableStateOf("点击下方按钮检查是否有新版本") }
    var foundRelease by remember { mutableStateOf<AndroidRelease?>(null) }
    var progress by remember { mutableStateOf<Float?>(null) }

    fun triggerCheckUpdate() {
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

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = colors.surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
    ) {
        Row(modifier = Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            PurePasteBrandMark(size = 46.dp, cornerRadius = 12.dp)
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text("PurePaste", fontSize = 16.sp, fontWeight = FontWeight.Bold)
                Text("v${BuildConfig.VERSION_NAME} · arm64-v8a 纯原生", fontSize = 11.5.sp, color = colors.primary, fontWeight = FontWeight.Medium)
                Text("本地优先、局域网满速直连与端到端加密剪贴板", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }

    SettingsSectionCard("软件更新", colors) {
        SettingsSwitchRow("自动检查更新", null, autoCheck) { preferences.putBoolean(PurePastePreferences.UPDATE_AUTO, it) }
        SectionDivider(colors.hairline)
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
        SectionDivider(colors.hairline)
        SettingsSwitchRow("接收测试版本", null, includeBeta) { preferences.putBoolean(PurePastePreferences.UPDATE_BETA, it) }
        if (skippedVersion.isNotBlank()) {
            SectionDivider(colors.hairline)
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
        SectionDivider(colors.hairline)
        ExpandableSectionHeader(
            title = "高级更新源",
            summary = if (savedManifestUrl == PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL) "默认官方源" else "自定义源",
            expanded = showAdvancedSource,
            onToggle = { showAdvancedSource = !showAdvancedSource },
        )
        AnimatedVisibility(
            visible = showAdvancedSource,
            enter = expandVertically() + fadeIn(),
            exit = shrinkVertically() + fadeOut(),
        ) {
            Column(modifier = Modifier.padding(start = 12.dp, end = 12.dp, bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                LabeledInputField(
                    label = "更新清单地址（v3 JSON）",
                    value = manifestDraft,
                    onValueChange = { manifestDraft = it },
                    placeholder = PurePastePreferences.DEFAULT_UPDATE_MANIFEST_URL,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    val dirty = manifestDraft.trim() != savedManifestUrl
                    if (dirty) {
                        CompactPrimaryButton("保存地址") {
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
            }
        }
        SectionDivider(colors.hairline)
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(9.dp)) {
            val release = foundRelease
            if (release != null) {
                Button(
                    onClick = {
                        scope.launch {
                            progress = 0f
                            statusText = "正在下载并校验 SHA-256…"
                            runCatching { updater.download(release) { progress = it } }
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
                    },
                    enabled = progress == null,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                    modifier = Modifier.fillMaxWidth().height(40.dp),
                ) {
                    Text(if (progress != null) "正在下载更新…" else "下载并安装 v${release.versionName}", fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    CompactOutlinedButton("重新检查", enabled = progress == null) { triggerCheckUpdate() }
                    if (skippedVersion != release.versionName) {
                        CompactOutlinedButton("跳过此版", enabled = progress == null) {
                            preferences.putString(PurePastePreferences.SKIPPED_VERSION, release.versionName)
                            statusText = "已跳过 v${release.versionName}"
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
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    CompactPrimaryButton("检查更新", height = 36.dp) { triggerCheckUpdate() }
                    Spacer(Modifier.weight(1f))
                    TextButton(
                        onClick = {
                            runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(PurePastePreferences.GITHUB_REPOSITORY_URL))) }
                        },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                    ) { Text("GitHub 仓库", fontSize = 12.sp) }
                }
            }
            progress?.let { LinearProgressIndicator(progress = { it }, modifier = Modifier.fillMaxWidth()) }
            Text(statusText, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            release?.notes?.takeIf(String::isNotBlank)?.let {
                Text(it, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurface)
            }
        }
    }
}

// --- 精致紧凑共用控件 ---

@Composable
private fun SectionDivider(borderColor: Color, startIndent: Dp = 12.dp) {
    HorizontalDivider(thickness = 0.5.dp, color = borderColor, modifier = Modifier.padding(start = startIndent))
}

@Composable
private fun SettingsSectionCard(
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
private fun StatusPill(text: String, color: Color) {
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
private fun ExpandableSectionHeader(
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
private fun PresetNumericPickerRow(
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
private fun NumericInputDialog(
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
private fun DangerActionRow(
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
private fun SettingsEntryRow(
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
private fun SettingsSliderRow(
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
private fun CompactSlider(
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
private fun SegmentedPillBar(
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
private fun LabeledInputField(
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
private fun CompactInputField(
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
private fun CompactPrimaryButton(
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
private fun CompactOutlinedButton(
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

private fun formatLimitMbLabel(mb: Int, zeroText: String): String = when {
    mb <= 0 -> zeroText
    mb >= 1024 && mb % 1024 == 0 -> "${mb / 1024} GB"
    else -> "$mb MB"
}

private fun dirSize(dir: File): Long {
    if (!dir.exists()) return 0L
    return dir.walkTopDown().filter(File::isFile).sumOf(File::length)
}
