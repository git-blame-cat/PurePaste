package com.purepaste.app.ui

import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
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
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.RootAuthStatus
import kotlinx.coroutines.launch

/**
 * 1:1 对齐 EcoPaste 原版 AndroidPermissionsModal：
 * 完整模式（Root 后台剪贴板 + 全局手势 + 自动粘贴）与基础模式（免 Root）双模式切换 + 实时权限认证闭环。
 */
@Composable
fun AndroidPermissionsScreen(
    preferences: PurePastePreferences,
    onKeepAliveChanged: (Boolean) -> Unit,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val dark = isSystemInDarkTheme()
    val status by AndroidModeManager.snapshot.collectAsState()
    val prefGen by preferences.generation.collectAsState()
    val keepAlive = remember(prefGen) { preferences.boolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, true) }

    var busyAction by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(Unit) {
        AndroidModeManager.refreshStatus(context)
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
                IconButton(onClick = onClose, modifier = Modifier.size(38.dp)) {
                    Icon(LucideIcons.ArrowLeft, contentDescription = "返回", modifier = Modifier.size(20.dp))
                }
                Text("运行模式与系统权限", fontSize = 16.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                IconButton(onClick = { AndroidModeManager.refreshStatus(context) }, modifier = Modifier.size(38.dp)) {
                    Icon(LucideIcons.RefreshCw, contentDescription = "刷新权限认证状态", modifier = Modifier.size(19.dp))
                }
            }
        },
        bottomBar = {
            Surface(
                color = cardBg,
                shadowElevation = 6.dp,
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .navigationBarsPadding()
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(7.dp),
                ) {
                    val canEnableFull = status.rootAuthorized && status.overlayGranted
                    Button(
                        onClick = {
                            busyAction = "full"
                            scope.launch {
                                val (ok, msg) = AndroidModeManager.selectMode(context, AndroidRunMode.FULL)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                busyAction = null
                                if (ok) onClose()
                            }
                        },
                        enabled = busyAction == null && canEnableFull && !status.fullModeReady,
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
                        contentPadding = PaddingValues(vertical = 0.dp),
                        modifier = Modifier.fillMaxWidth().height(38.dp),
                    ) {
                        if (busyAction == "full") {
                            CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp, color = Color.White)
                        } else {
                            Text(
                                text = if (status.fullModeReady) "完整模式运行中" else "启用完整模式（Root）",
                                fontSize = 13.sp,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    }

                    val basicActive = status.modeSelected && status.mode == AndroidRunMode.BASIC
                    OutlinedButton(
                        onClick = {
                            busyAction = "basic"
                            scope.launch {
                                val (ok, msg) = AndroidModeManager.selectMode(context, AndroidRunMode.BASIC)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                busyAction = null
                                if (ok) onClose()
                            }
                        },
                        enabled = busyAction == null && !basicActive,
                        shape = CircleShape,
                        contentPadding = PaddingValues(vertical = 0.dp),
                        modifier = Modifier.fillMaxWidth().height(36.dp),
                    ) {
                        Text(if (basicActive) "当前正在使用基础模式" else "使用基础模式（免 Root）", fontSize = 12.5.sp)
                    }
                }
            }
        },
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 14.dp, vertical = 6.dp),
            verticalArrangement = Arrangement.spacedBy(11.dp),
        ) {
            Text(
                text = "授权返回后自动重新检测并认证权限状态。",
                fontSize = 11.5.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                lineHeight = 16.sp,
            )

            // 1. 双模式对比卡片（支持直接点击切换模式）
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                ModeOptionCard(
                    title = "完整模式",
                    subtitle = "Root 后台静默监听 + 底角手势呼出浮窗 + 自动粘贴",
                    icon = LucideIcons.Zap,
                    selected = status.modeSelected && status.mode == AndroidRunMode.FULL,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    modifier = Modifier.weight(1f),
                    onClick = {
                        if (busyAction != null) return@ModeOptionCard
                        if (!status.rootAuthorized || !status.overlayGranted) {
                            Toast.makeText(context, "请先完成下方 Root 与悬浮窗权限授权", Toast.LENGTH_SHORT).show()
                        } else if (!status.fullModeReady) {
                            busyAction = "full"
                            scope.launch {
                                val (ok, msg) = AndroidModeManager.selectMode(context, AndroidRunMode.FULL)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                busyAction = null
                                if (ok) onClose()
                            }
                        }
                    },
                )
                ModeOptionCard(
                    title = "基础模式",
                    subtitle = "免 Root，返回前台采集 + 分享导入 + 跨端同步",
                    icon = LucideIcons.Smartphone,
                    selected = status.modeSelected && status.mode == AndroidRunMode.BASIC,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    modifier = Modifier.weight(1f),
                    onClick = {
                        if (busyAction != null) return@ModeOptionCard
                        if (!(status.modeSelected && status.mode == AndroidRunMode.BASIC)) {
                            busyAction = "basic"
                            scope.launch {
                                val (ok, msg) = AndroidModeManager.selectMode(context, AndroidRunMode.BASIC)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                busyAction = null
                                if (ok) onClose()
                            }
                        }
                    },
                )
            }

            // 2. 完整模式必需权限
            SectionLabel("完整模式必需权限")
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                PermissionItemCard(
                    title = "Root 权限",
                    description = "用于后台全系统剪贴板监听、无感底角上滑手势与自动模拟粘贴",
                    badgeText = status.rootStatus.label,
                    badgeColor = when (status.rootStatus) {
                        RootAuthStatus.AUTHORIZED -> Color(0xFF34C759)
                        RootAuthStatus.UNAVAILABLE -> Color(0xFFFF3B30)
                        RootAuthStatus.UNKNOWN -> Color(0xFFFF9500)
                    },
                    actionLabel = if (status.rootAuthorized) "已就绪" else "授权 Root",
                    actionEnabled = !status.rootAuthorized && busyAction == null,
                    loading = busyAction == "root",
                    primaryAction = !status.rootAuthorized,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = {
                        busyAction = "root"
                        scope.launch {
                            val (_, msg) = AndroidModeManager.authorizeRoot(context)
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            busyAction = null
                        }
                    },
                )
                PermissionItemCard(
                    title = "悬浮窗权限",
                    description = "用于在任意应用上方弹出剪贴板抽屉面板与底角手势防穿透感应区",
                    badgeText = if (status.overlayGranted) "已授权" else "待授权",
                    badgeColor = if (status.overlayGranted) Color(0xFF34C759) else Color(0xFFFF9500),
                    actionLabel = if (status.overlayGranted) "已就绪" else "前往授权",
                    actionEnabled = !status.overlayGranted && busyAction == null,
                    primaryAction = !status.overlayGranted,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = { AndroidModeManager.requestOverlayPermission(context) },
                )
            }

            // 3. 实时运行状态监控
            if (status.modeSelected) {
                SectionLabel("当前引擎运行状态")
                Surface(
                    shape = RoundedCornerShape(16.dp),
                    color = cardBg,
                    modifier = Modifier.fillMaxWidth().border(0.75.dp, borderColor, RoundedCornerShape(16.dp)),
                ) {
                    Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        if (status.mode == AndroidRunMode.FULL) {
                            RuntimeStatusRow("Root 后台剪贴板监听", status.clipboardMonitorRunning)
                            HorizontalDivider(thickness = 0.5.dp, color = borderColor)
                            RuntimeStatusRow("Root 全局底角手势监控", status.gestureMonitorRunning)
                        } else {
                            RuntimeStatusRow("前台剪贴板监听", status.foregroundCaptureRunning)
                        }
                    }
                }
            }

            // 4. 推荐权限与后台保活
            SectionLabel("推荐权限与后台保活")
            Surface(
                shape = RoundedCornerShape(14.dp),
                color = cardBg,
                modifier = Modifier.fillMaxWidth().border(0.6.dp, borderColor, RoundedCornerShape(14.dp)),
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 13.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text("后台常驻保活", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                        Text("保持局域网/Hub 同步与手势监听持续在线", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Spacer(Modifier.width(10.dp))
                    PureSwitch(
                        checked = keepAlive,
                        onCheckedChange = { enabled ->
                            preferences.putBoolean(PurePastePreferences.BACKGROUND_KEEP_ALIVE, enabled)
                            onKeepAliveChanged(enabled)
                            AndroidModeManager.ensureOverlayService(context)
                        },
                    )
                }
            }

            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                PermissionItemCard(
                    title = "所有文件访问权限",
                    description = "便于直接读取、同步与导出本机大文件及目录",
                    badgeText = if (status.storageGranted) "已授权" else "推荐",
                    badgeColor = if (status.storageGranted) Color(0xFF34C759) else Color(0xFF8E8E93),
                    actionLabel = if (status.storageGranted) "已就绪" else "去设置",
                    actionEnabled = !status.storageGranted,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = { AndroidModeManager.requestStoragePermission(context) },
                )
                PermissionItemCard(
                    title = "忽略电池优化",
                    description = "避免系统休眠冻结同步连接与后台监听进程",
                    badgeText = if (status.batteryIgnored) "已放行" else "推荐",
                    badgeColor = if (status.batteryIgnored) Color(0xFF34C759) else Color(0xFF8E8E93),
                    actionLabel = if (status.batteryIgnored) "已就绪" else "去设置",
                    actionEnabled = !status.batteryIgnored,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = { AndroidModeManager.requestBatteryOptimization(context) },
                )
                PermissionItemCard(
                    title = "系统通知（建议关闭）",
                    description = "关闭通知权限不影响后台保活，可彻底隐藏常驻通知栏",
                    badgeText = if (status.notificationGranted) "已开启" else "静默无通知",
                    badgeColor = if (status.notificationGranted) Color(0xFF8E8E93) else Color(0xFF34C759),
                    actionLabel = "去管理",
                    actionEnabled = true,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = { AndroidModeManager.openNotificationSettings(context) },
                )
                PermissionItemCard(
                    title = "安装未知应用",
                    description = "允许跨端接收远端 APK 后一键直装，以及客户端内更新",
                    badgeText = if (status.installPackagesGranted) "已授权" else "推荐",
                    badgeColor = if (status.installPackagesGranted) Color(0xFF34C759) else Color(0xFF8E8E93),
                    actionLabel = if (status.installPackagesGranted) "已就绪" else "去设置",
                    actionEnabled = !status.installPackagesGranted,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = { AndroidModeManager.requestInstallPackagesPermission(context) },
                )
                PermissionItemCard(
                    title = "无障碍快捷粘贴（基础模式可选）",
                    description = "无 Root 时在悬浮窗点选记录可尝试自动填入当前输入框",
                    badgeText = if (status.accessibilityEnabled) "已启用" else "可选",
                    badgeColor = if (status.accessibilityEnabled) Color(0xFF34C759) else Color(0xFF8E8E93),
                    actionLabel = if (status.accessibilityEnabled) "已就绪" else "去开启",
                    actionEnabled = !status.accessibilityEnabled,
                    cardBg = cardBg,
                    borderColor = borderColor,
                    onClick = { AndroidModeManager.requestAccessibilityPermission(context) },
                )
            }
            Spacer(Modifier.height(12.dp))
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
    cardBg: Color,
    borderColor: Color,
    modifier: Modifier = Modifier,
    onClick: () -> Unit = {},
) {
    val activeColor = Color(0xFF007AFF)
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = if (selected) activeColor.copy(alpha = 0.08f) else cardBg,
        modifier = modifier
            .clip(RoundedCornerShape(14.dp))
            .border(
                width = if (selected) 1.2.dp else 0.6.dp,
                color = if (selected) activeColor else borderColor,
                shape = RoundedCornerShape(14.dp),
            )
            .clickable(onClick = onClick),
    ) {
        Column(modifier = Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                Icon(icon, null, tint = activeColor, modifier = Modifier.size(16.dp))
                Text(title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
                if (selected) {
                    Surface(shape = CircleShape, color = activeColor) {
                        Text("当前", color = Color.White, fontSize = 9.5.sp, modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.dp))
                    }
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
    cardBg: Color,
    borderColor: Color,
    onClick: () -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = cardBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, borderColor, RoundedCornerShape(14.dp)),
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
                    contentPadding = PaddingValues(horizontal = 11.dp, vertical = 0.dp),
                    colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
                    modifier = Modifier.height(28.dp),
                ) {
                    if (loading) CircularProgressIndicator(modifier = Modifier.size(13.dp), strokeWidth = 1.8.dp, color = Color.White)
                    else Text(actionLabel, fontSize = 11.5.sp, softWrap = false, maxLines = 1)
                }
            } else {
                OutlinedButton(
                    onClick = onClick,
                    enabled = actionEnabled,
                    shape = CircleShape,
                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp),
                    modifier = Modifier.height(28.dp),
                ) {
                    Text(actionLabel, fontSize = 11.5.sp, softWrap = false, maxLines = 1)
                }
            }
        }
    }
}

@Composable
private fun RuntimeStatusRow(label: String, running: Boolean) {
    val color = if (running) Color(0xFF34C759) else Color(0xFF8E8E93)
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
