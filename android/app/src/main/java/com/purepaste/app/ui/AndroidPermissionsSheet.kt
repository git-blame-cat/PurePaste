package com.purepaste.app.ui

import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.platform.AndroidRunMode
import com.purepaste.app.platform.RootAuthStatus
import kotlinx.coroutines.launch

/**
 * 运行模式与系统权限页：
 * - 完整模式（Root 后台监听 + 底角手势 + 自动粘贴）与基础模式（免 Root）直接通过顶部卡片切换；
 * - 仅在首次未选择模式时展示底部单主 CTA 按钮，已选模式后不常驻占位底栏；
 * - 「后台常驻保活」唯一收口于「偏好设置 → 运行模式与手势」，此处不重复出现。
 */
@Composable
fun AndroidPermissionsScreen(
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = PurePasteColors.current()
    val status by AndroidModeManager.snapshot.collectAsState()

    var busyAction by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(Unit) {
        AndroidModeManager.refreshStatus(context)
    }

    fun switchToMode(target: AndroidRunMode, closeOnSuccess: Boolean = false) {
        if (busyAction != null) return
        if (target == AndroidRunMode.FULL && !status.rootAuthorized) {
            Toast.makeText(context, "请先完成下方 Root 权限授权", Toast.LENGTH_SHORT).show()
            return
        }
        busyAction = target.value
        scope.launch {
            val (ok, msg) = AndroidModeManager.selectMode(context, target)
            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
            busyAction = null
            if (ok && closeOnSuccess) onClose()
        }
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
                IconButton(onClick = onClose, modifier = Modifier.size(44.dp)) {
                    Icon(LucideIcons.ArrowLeft, contentDescription = "返回", modifier = Modifier.size(20.dp))
                }
                Text("运行模式与系统权限", fontSize = 16.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                IconButton(onClick = { AndroidModeManager.refreshStatus(context) }, modifier = Modifier.size(44.dp)) {
                    Icon(LucideIcons.RefreshCw, contentDescription = "刷新权限状态", modifier = Modifier.size(19.dp))
                }
            }
        },
        bottomBar = {
            if (!status.modeSelected) {
                Surface(
                    color = colors.surfaceBg,
                    shadowElevation = 6.dp,
                ) {
                    val canEnableFull = status.rootAuthorized
                    val primaryMode = if (canEnableFull) AndroidRunMode.FULL else AndroidRunMode.BASIC
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .navigationBarsPadding()
                            .padding(horizontal = 14.dp, vertical = 10.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Button(
                            onClick = { switchToMode(primaryMode, closeOnSuccess = true) },
                            enabled = busyAction == null,
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                            contentPadding = PaddingValues(vertical = 0.dp),
                            modifier = Modifier.widthIn(max = 720.dp).fillMaxWidth().height(42.dp),
                        ) {
                            if (busyAction != null) {
                                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
                            } else {
                                Text(
                                    text = if (canEnableFull) "启用完整模式（Root）" else "以基础模式开始（免 Root）",
                                    fontSize = 13.5.sp,
                                    fontWeight = FontWeight.SemiBold,
                                )
                            }
                        }
                    }
                }
            }
        },
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState()),
            contentAlignment = Alignment.TopCenter,
        ) {
            Column(
                modifier = Modifier
                    .widthIn(max = 720.dp)
                    .fillMaxWidth()
                    .padding(horizontal = 14.dp, vertical = 6.dp),
                verticalArrangement = Arrangement.spacedBy(11.dp),
            ) {
            Text(
                text = "点击下方卡片随时切换运行模式，授权返回后自动重新检测权限状态。",
                fontSize = 11.5.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                lineHeight = 16.sp,
            )

            // 1. 双模式对比卡片（点击直接切换）
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                val fullSelected = status.modeSelected && status.mode == AndroidRunMode.FULL
                val basicSelected = status.modeSelected && status.mode == AndroidRunMode.BASIC
                ModeOptionCard(
                    title = "完整模式",
                    subtitle = "Root 后台静默监听 + 自动粘贴（配合悬浮窗可底角呼出）",
                    icon = LucideIcons.Zap,
                    selected = fullSelected,
                    hint = if (fullSelected) "当前" else if (status.rootAuthorized) "点击切换" else "需 Root",
                    colors = colors,
                    modifier = Modifier.weight(1f),
                    onClick = { if (!fullSelected) switchToMode(AndroidRunMode.FULL) },
                )
                ModeOptionCard(
                    title = "基础模式",
                    subtitle = "免 Root，返回前台采集 + 分享导入 + 多端同步",
                    icon = LucideIcons.Smartphone,
                    selected = basicSelected,
                    hint = if (basicSelected) "当前" else "点击切换",
                    colors = colors,
                    modifier = Modifier.weight(1f),
                    onClick = { if (!basicSelected) switchToMode(AndroidRunMode.BASIC) },
                )
            }

            // 2. 完整模式必需权限
            SectionLabel("完整模式必需权限")
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                PermissionItemCard(
                    title = "Root 权限",
                    description = "用于后台全系统剪贴板监听、自动模拟粘贴与无感底角手势",
                    badgeText = status.rootStatus.label,
                    badgeColor = when (status.rootStatus) {
                        RootAuthStatus.AUTHORIZED -> colors.success
                        RootAuthStatus.UNAVAILABLE -> colors.danger
                        RootAuthStatus.UNKNOWN -> colors.warning
                    },
                    actionLabel = if (status.rootAuthorized) "已就绪" else "授权 Root",
                    actionEnabled = !status.rootAuthorized && busyAction == null,
                    loading = busyAction == "root",
                    primaryAction = !status.rootAuthorized,
                    colors = colors,
                    onClick = {
                        busyAction = "root"
                        scope.launch {
                            val (_, msg) = AndroidModeManager.authorizeRoot(context)
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            busyAction = null
                        }
                    },
                )
            }

            // 3. 实时运行状态监控
            if (status.modeSelected) {
                SectionLabel("当前引擎运行状态")
                Surface(
                    shape = RoundedCornerShape(16.dp),
                    color = colors.surfaceBg,
                    modifier = Modifier.fillMaxWidth().border(0.75.dp, colors.hairline, RoundedCornerShape(16.dp)),
                ) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        if (status.mode == AndroidRunMode.FULL) {
                            RuntimeStatusRow("Root 后台剪贴板监听", status.clipboardMonitorRunning, colors)
                            HorizontalDivider(thickness = 0.5.dp, color = colors.hairline)
                            RuntimeStatusRow("悬浮底角手势监控", status.gestureMonitorRunning, colors)
                        } else {
                            RuntimeStatusRow("前台剪贴板监听", status.foregroundCaptureRunning, colors)
                        }
                    }
                }
            }

            // 4. 推荐与可选系统权限
            SectionLabel("推荐与可选系统权限")
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                PermissionItemCard(
                    title = "悬浮窗权限",
                    description = "用于在任意应用上方悬浮呼出剪贴板抽屉与手势触发（两种模式均可选，不影响后台监听与同步）",
                    badgeText = if (status.overlayGranted) "已授权" else "可选",
                    badgeColor = if (status.overlayGranted) colors.success else colors.muted,
                    actionLabel = if (status.overlayGranted) "已就绪" else "去设置",
                    actionEnabled = !status.overlayGranted && busyAction == null,
                    colors = colors,
                    onClick = { AndroidModeManager.requestOverlayPermission(context) },
                )
                PermissionItemCard(
                    title = "所有文件访问权限",
                    description = "便于直接读取、同步与导出本机大文件及目录",
                    badgeText = if (status.storageGranted) "已授权" else "推荐",
                    badgeColor = if (status.storageGranted) colors.success else colors.muted,
                    actionLabel = if (status.storageGranted) "已就绪" else "去设置",
                    actionEnabled = !status.storageGranted,
                    colors = colors,
                    onClick = { AndroidModeManager.requestStoragePermission(context) },
                )
                PermissionItemCard(
                    title = "忽略电池优化",
                    description = "避免系统休眠冻结同步连接与后台监听进程",
                    badgeText = if (status.batteryIgnored) "已放行" else "推荐",
                    badgeColor = if (status.batteryIgnored) colors.success else colors.muted,
                    actionLabel = if (status.batteryIgnored) "已就绪" else "去设置",
                    actionEnabled = !status.batteryIgnored,
                    colors = colors,
                    onClick = { AndroidModeManager.requestBatteryOptimization(context) },
                )
                PermissionItemCard(
                    title = "系统通知（建议关闭）",
                    description = "关闭通知权限不影响后台保活，可彻底隐藏常驻通知栏",
                    badgeText = if (status.notificationGranted) "已开启" else "静默无通知",
                    badgeColor = if (status.notificationGranted) colors.muted else colors.success,
                    actionLabel = "去管理",
                    actionEnabled = true,
                    colors = colors,
                    onClick = { AndroidModeManager.openNotificationSettings(context) },
                )
                PermissionItemCard(
                    title = "安装未知应用",
                    description = "允许跨端接收远端 APK 后一键直装，以及客户端内更新",
                    badgeText = if (status.installPackagesGranted) "已授权" else "推荐",
                    badgeColor = if (status.installPackagesGranted) colors.success else colors.muted,
                    actionLabel = if (status.installPackagesGranted) "已就绪" else "去设置",
                    actionEnabled = !status.installPackagesGranted,
                    colors = colors,
                    onClick = { AndroidModeManager.requestInstallPackagesPermission(context) },
                )
                PermissionItemCard(
                    title = "无障碍快捷粘贴（基础模式可选）",
                    description = "无 Root 时在悬浮窗点选记录可尝试自动填入当前输入框",
                    badgeText = if (status.accessibilityEnabled) "已启用" else "可选",
                    badgeColor = if (status.accessibilityEnabled) colors.success else colors.muted,
                    actionLabel = if (status.accessibilityEnabled) "已就绪" else "去开启",
                    actionEnabled = !status.accessibilityEnabled,
                    colors = colors,
                    onClick = { AndroidModeManager.requestAccessibilityPermission(context) },
                )
            }
            Spacer(Modifier.height(16.dp))
            }
        }
    }
}

@Composable
private fun SectionLabel(text: String) {
    Text(
        text = text,
        fontSize = 11.5.sp,
        fontWeight = FontWeight.Medium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(start = 4.dp),
    )
}

@Composable
private fun ModeOptionCard(
    title: String,
    subtitle: String,
    icon: ImageVector,
    selected: Boolean,
    hint: String,
    colors: PurePastePalette,
    modifier: Modifier = Modifier,
    onClick: () -> Unit = {},
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = if (selected) colors.primary.copy(alpha = 0.09f) else colors.surfaceBg,
        modifier = modifier
            .clip(RoundedCornerShape(14.dp))
            .border(
                width = if (selected) 1.3.dp else 0.6.dp,
                color = if (selected) colors.primary else colors.hairline,
                shape = RoundedCornerShape(14.dp),
            )
            .clickable(onClick = onClick),
    ) {
        Column(modifier = Modifier.padding(11.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                Icon(icon, null, tint = colors.primary, modifier = Modifier.size(16.dp))
                Text(title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                Surface(
                    shape = CircleShape,
                    color = if (selected) colors.primary else colors.primary.copy(alpha = 0.12f),
                ) {
                    Text(
                        text = hint,
                        color = if (selected) Color.White else colors.primary,
                        fontSize = 9.5.sp,
                        fontWeight = FontWeight.Medium,
                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 1.5.dp),
                    )
                }
            }
            Text(subtitle, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, lineHeight = 15.sp)
        }
    }
}

@Composable
private fun PermissionItemCard(
    title: String,
    description: String,
    badgeText: String,
    badgeColor: Color,
    actionLabel: String,
    actionEnabled: Boolean,
    loading: Boolean = false,
    primaryAction: Boolean = false,
    colors: PurePastePalette,
    onClick: () -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = colors.surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Text(title, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                    Surface(shape = CircleShape, color = badgeColor.copy(alpha = 0.14f)) {
                        Text(badgeText, fontSize = 10.sp, fontWeight = FontWeight.Medium, color = badgeColor, modifier = Modifier.padding(horizontal = 6.dp, vertical = 1.5.dp))
                    }
                }
                Text(description, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, lineHeight = 15.sp)
            }
            if (primaryAction) {
                Button(
                    onClick = onClick,
                    enabled = actionEnabled,
                    shape = CircleShape,
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 0.dp),
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                    modifier = Modifier.height(32.dp),
                ) {
                    if (loading) CircularProgressIndicator(modifier = Modifier.size(13.dp), strokeWidth = 1.8.dp, color = Color.White)
                    else Text(actionLabel, fontSize = 11.5.sp, softWrap = false, maxLines = 1)
                }
            } else {
                OutlinedButton(
                    onClick = onClick,
                    enabled = actionEnabled,
                    shape = CircleShape,
                    contentPadding = PaddingValues(horizontal = 11.dp, vertical = 0.dp),
                    modifier = Modifier.height(32.dp),
                ) {
                    Text(actionLabel, fontSize = 11.5.sp, softWrap = false, maxLines = 1)
                }
            }
        }
    }
}

@Composable
private fun RuntimeStatusRow(label: String, running: Boolean, colors: PurePastePalette) {
    val color = if (running) colors.success else colors.muted
    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, fontSize = 12.5.sp, modifier = Modifier.weight(1f))
        Surface(shape = CircleShape, color = color.copy(alpha = 0.14f)) {
            Row(
                modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Box(modifier = Modifier.size(5.5.dp).clip(CircleShape).background(color))
                Text(if (running) "运行中" else "已停止", fontSize = 10.5.sp, fontWeight = FontWeight.Medium, color = color)
            }
        }
    }
}
