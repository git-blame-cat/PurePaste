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


@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SyncSettingsDetail(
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

