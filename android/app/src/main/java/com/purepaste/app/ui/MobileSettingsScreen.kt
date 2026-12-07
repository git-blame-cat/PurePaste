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
