package com.purepaste.app.ui

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardGroupEntity
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.DeletePolicy
import com.purepaste.app.sync.CardSyncAction
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.sync.DiscoveredPeer
import com.purepaste.app.sync.HubConnectionState
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import java.io.File

internal data class BuiltinClipboardTab(val category: String?, val label: String, val icon: ImageVector)

internal val BUILTIN_CLIPBOARD_TABS = listOf(
    BuiltinClipboardTab(null, "全部", LucideIcons.History),
    BuiltinClipboardTab("favorite", "收藏", LucideIcons.StarFilled),
    BuiltinClipboardTab("text", "文本", LucideIcons.FileText),
    BuiltinClipboardTab("image", "图片", LucideIcons.Image),
    BuiltinClipboardTab("files", "文件", LucideIcons.Folder),
)

/** 主页与悬浮面板共用的条目动作控制器（复制 / 打开 / 分享 / 删除 / 通道同步与下载）。 */
internal class ClipboardItemActionHandler(
    private val context: Context,
    private val scope: CoroutineScope,
    private val runtime: PurePasteRuntime,
    private val preferences: PurePastePreferences,
    private val onBeforeExternalActivity: () -> Unit = {},
    private val onShowPreview: (ClipboardItemEntity) -> Unit,
    private val onOpenFileDetails: ((ClipboardItemEntity) -> Unit)? = null,
    private val onDownloadRemoteToSaf: ((syncKey: String, suggestedName: String, isZip: Boolean) -> Unit)? = null,
    private val onConfirmDelete: (ClipboardListItem) -> Unit,
) {
    fun requestDelete(
        item: ClipboardListItem,
        deletePolicy: DeletePolicy,
        isFavoriteTab: Boolean,
        deleteConfirm: Boolean,
        deleteFavConfirm: Boolean,
        deletePinConfirm: Boolean,
        protectedToast: String = "受删除保护限制，无法删除此条目",
    ) {
        if (!deletePolicy.canDelete(item, isFavoriteTab)) {
            Toast.makeText(context, protectedToast, Toast.LENGTH_SHORT).show()
            return
        }
        val needsConfirm = deleteConfirm || (item.isFavorite && deleteFavConfirm) || (item.isPinned && deletePinConfirm)
        if (needsConfirm) {
            onConfirmDelete(item)
        } else {
            confirmDeleteNow(item, isFavoriteTab)
        }
    }

    fun confirmDeleteNow(item: ClipboardListItem, isFavoriteTab: Boolean) {
        scope.launch {
            val ok = runtime.deleteItem(item, isFavoriteTab)
            if (!ok) Toast.makeText(context, "受删除保护限制，无法删除此条目", Toast.LENGTH_SHORT).show()
        }
    }

    fun copyItem(item: ClipboardListItem, mode: ClipboardPasteMode? = null, successToast: String = "已复制到剪贴板", failToast: String = "内容未就绪") {
        scope.launch {
            val effectiveMode = mode ?: if (item.kind == "text" && preferences.boolean(PurePastePreferences.COPY_PLAIN, false)) {
                ClipboardPasteMode.PLAIN_TEXT
            } else {
                ClipboardPasteMode.NORMAL
            }
            val ok = runtime.copyItem(item.id, effectiveMode)
            Toast.makeText(context, if (ok) successToast else failToast, Toast.LENGTH_SHORT).show()
        }
    }

    suspend fun triggerRemoteFileDownload(item: ClipboardListItem, toastQueued: String = "已加入下载队列") {
        if (item.kind == "files" && runtime.isOverAutoDownloadLimit(item.sizeBytes)) {
            val safLauncher = onDownloadRemoteToSaf
            if (safLauncher != null) {
                val meta = runtime.remotePrimaryBlobMeta(item.syncKey)
                val names = parseFileSummaryNames(item.summary.orEmpty())
                val isZip = meta?.isZip == true || names.size > 1
                val suggested = meta?.fileName?.takeIf(String::isNotBlank)
                    ?: names.firstOrNull()
                    ?: "PurePaste-${item.id.take(8)}"
                safLauncher(item.syncKey, suggested, isZip)
            } else {
                Toast.makeText(context, "文件较大，请在主界面选择保存位置后下载", Toast.LENGTH_SHORT).show()
            }
            return
        }
        runtime.requestRemoteFile(item.syncKey)
        Toast.makeText(context, toastQueued, Toast.LENGTH_SHORT).show()
    }

    fun handleSyncChannel(item: ClipboardListItem, channel: String, action: CardSyncAction) {
        scope.launch {
            if (action == CardSyncAction.DOWNLOAD) {
                triggerRemoteFileDownload(item, toastQueued = "已开始拉取远端文件")
            } else {
                val (_, msg) = runtime.syncSingleItemNow(item.syncKey, channel)
                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
            }
        }
    }

    fun openExternal(item: ClipboardListItem, openImagesInSystemViewer: Boolean = true) {
        scope.launch {
            val entity = runtime.item(item.id) ?: return@launch
            when {
                entity.subKind == "url" -> {
                    val raw = entity.content.trim()
                    val url = if (raw.startsWith("http://", true) || raw.startsWith("https://", true)) raw else "https://$raw"
                    onBeforeExternalActivity()
                    startExternalIntent(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                }
                entity.subKind == "email" -> {
                    onBeforeExternalActivity()
                    startExternalIntent(Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:${entity.content.trim()}")))
                }
                entity.kind == "image" && openImagesInSystemViewer -> {
                    if (item.isRemoteBlobUnready) {
                        runtime.requestRemoteFile(entity.syncKey)
                        Toast.makeText(context, "远端图片尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                    } else {
                        val file = File(context.filesDir, entity.content)
                        if (file.isFile) {
                            onBeforeExternalActivity()
                            val (_, msg) = SafFileHelper.openLocalFile(context, file, "PurePaste-${entity.id.take(8)}.png")
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        } else {
                            onShowPreview(entity)
                        }
                    }
                }
                entity.kind == "files" -> {
                    if (item.isRemoteBlobUnready) {
                        triggerRemoteFileDownload(item, toastQueued = "远端文件尚未下载，已开始拉取")
                        return@launch
                    }
                    val info = runtime.localContentInfo(entity.syncKey)
                    val file = info?.file
                    val extUri = info?.externalUri
                    val names = parseFileSummaryNames(entity.content)
                    val isMulti = info?.isZip == true || file?.isDirectory == true || info?.isExternalTree == true || names.size > 1
                    when {
                        extUri != null && info.isExternalTree && onOpenFileDetails != null -> onOpenFileDetails.invoke(entity)
                        extUri != null -> {
                            val name = names.firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                            onBeforeExternalActivity()
                            val (_, msg) = SafFileHelper.openExternalUri(context, extUri, name, isTree = info.isExternalTree)
                            Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        }
                        file == null || (!file.isFile && !file.isDirectory) -> {
                            triggerRemoteFileDownload(item, toastQueued = "远端文件尚未下载，已开始拉取")
                        }
                        isMulti && onOpenFileDetails != null -> onOpenFileDetails.invoke(entity)
                        else -> {
                            val single = if (file.isDirectory) file.walkTopDown().firstOrNull(File::isFile) else file
                            if (single != null) {
                                val name = names.firstOrNull() ?: single.name
                                onBeforeExternalActivity()
                                val (_, msg) = SafFileHelper.openLocalFile(context, single, name)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            } else {
                                triggerRemoteFileDownload(item, toastQueued = "远端文件尚未下载，已开始拉取")
                            }
                        }
                    }
                }
                else -> onShowPreview(entity)
            }
        }
    }

    fun shareExternal(item: ClipboardListItem) {
        scope.launch {
            val entity = runtime.item(item.id) ?: return@launch
            when (entity.kind) {
                "text" -> {
                    onBeforeExternalActivity()
                    val (ok, msg) = SafFileHelper.shareText(context, entity.content)
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
                "image" -> {
                    if (item.isRemoteBlobUnready) {
                        runtime.requestRemoteFile(entity.syncKey)
                        Toast.makeText(context, "远端图片尚未下载，已开始拉取", Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = File(context.filesDir, entity.content)
                    val ext = file.extension.ifBlank { "png" }
                    onBeforeExternalActivity()
                    val (ok, msg) = SafFileHelper.shareLocalFile(context, file, "PurePaste-${entity.id.take(8)}.$ext")
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
                "files" -> {
                    if (item.isRemoteBlobUnready) {
                        triggerRemoteFileDownload(item, toastQueued = "远端文件尚未下载，已开始拉取")
                        return@launch
                    }
                    val info = runtime.localContentInfo(entity.syncKey)
                    val extUri = info?.externalUri
                    if (extUri != null) {
                        val fallbackName = parseFileSummaryNames(entity.content).firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                        onBeforeExternalActivity()
                        val (ok, msg) = SafFileHelper.shareExternalUri(context, extUri, fallbackName, isTree = info.isExternalTree)
                        if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                        return@launch
                    }
                    val file = info?.file
                    if (file == null || !file.exists()) {
                        triggerRemoteFileDownload(item, toastQueued = "远端文件尚未下载，已开始拉取")
                        return@launch
                    }
                    val fallbackName = parseFileSummaryNames(entity.content).firstOrNull() ?: file.name
                    onBeforeExternalActivity()
                    val (ok, msg) = SafFileHelper.shareZipOrDirectory(context, file, fallbackName)
                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    private fun startExternalIntent(intent: Intent) {
        if (context !is Activity) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { context.startActivity(intent) }
    }
}

/** 统一 14dp 圆角带细描边的卡片容器（设置页与弹窗共用）。 */
@Composable
internal fun RoundedBorderCard(
    surfaceBg: Color,
    borderColor: Color,
    modifier: Modifier = Modifier,
    cornerRadius: Dp = 14.dp,
    borderWidth: Dp = 0.6.dp,
    content: @Composable ColumnScope.() -> Unit,
) {
    val shape = RoundedCornerShape(cornerRadius)
    Surface(
        shape = shape,
        color = surfaceBg,
        modifier = modifier.fillMaxWidth().border(borderWidth, borderColor, shape),
    ) {
        Column(content = content)
    }
}

/** 顶栏局域网状态图标（主页与悬浮面板严格共用同一套配色与未配对提示点语义）。 */
@Composable
internal fun LanStatusIconButton(
    lanEnabled: Boolean,
    lanOnline: Boolean,
    hasUnpaired: Boolean,
    colors: PurePastePalette,
    size: Dp = 38.dp,
    onClick: () -> Unit,
) {
    IconButton(onClick = onClick, modifier = Modifier.size(size)) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = if (!lanEnabled) LucideIcons.WifiOff else LucideIcons.Wifi,
                contentDescription = "局域网同步",
                tint = when {
                    !lanEnabled -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.42f)
                    lanOnline -> colors.success
                    hasUnpaired -> colors.primary
                    else -> MaterialTheme.colorScheme.onSurfaceVariant
                },
                modifier = Modifier.size(16.dp),
            )
            if (lanEnabled && hasUnpaired) {
                StatusDotBadge(colors.primary, modifier = Modifier.align(Alignment.TopEnd))
            }
        }
    }
}

/** 顶栏云端同步状态图标（主页与悬浮面板严格共用同一套连接/重连/断连配色语义）。 */
@Composable
internal fun CloudStatusIconButton(
    hubConfigured: Boolean,
    hubConnectionState: HubConnectionState,
    colors: PurePastePalette,
    size: Dp = 38.dp,
    onClick: () -> Unit,
) {
    IconButton(onClick = onClick, modifier = Modifier.size(size)) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = if (hubConfigured) LucideIcons.Cloud else LucideIcons.CloudOff,
                contentDescription = "云端同步状态",
                tint = when {
                    !hubConfigured -> MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.42f)
                    hubConnectionState == HubConnectionState.CONNECTED -> colors.success
                    hubConnectionState == HubConnectionState.CONNECTING -> colors.primary
                    else -> colors.warning
                },
                modifier = Modifier.size(16.dp),
            )
            if (hubConfigured && hubConnectionState == HubConnectionState.DISCONNECTED) {
                StatusDotBadge(colors.warning, modifier = Modifier.align(Alignment.TopEnd))
            }
        }
    }
}

@Composable
internal fun StatusDotBadge(color: Color, modifier: Modifier = Modifier) {
    Box(
        modifier = modifier
            .offset(x = 3.dp, y = (-1).dp)
            .size(5.dp)
            .clip(CircleShape)
            .background(color),
    )
}

/** 主页与悬浮面板共用的横向分类与自定义分组胶囊条。 */
@Composable
internal fun CategoryTabsBar(
    listState: LazyListState,
    currentPage: Int,
    activeGroupId: String?,
    visibleGroups: List<ClipboardGroupEntity>,
    surfaceBg: Color,
    verticalPadding: Dp = 6.dp,
    modifier: Modifier = Modifier,
    onSelectBuiltinTab: (Int) -> Unit,
    onSelectGroup: (String?) -> Unit,
) {
    LazyRow(
        state = listState,
        modifier = modifier,
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = verticalPadding),
        horizontalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        items(BUILTIN_CLIPBOARD_TABS.indices.toList()) { idx ->
            val tab = BUILTIN_CLIPBOARD_TABS[idx]
            val selected = activeGroupId == null && currentPage == idx
            CategoryPillChip(
                label = tab.label,
                icon = tab.icon,
                dotColor = null,
                selected = selected,
                surfaceBg = surfaceBg,
                onClick = { onSelectBuiltinTab(idx) },
            )
        }
        items(visibleGroups, key = { it.id }) { group ->
            val selected = activeGroupId == group.id
            CategoryPillChip(
                label = group.name,
                icon = null,
                dotColor = parseHexColor(group.icon) ?: Color(0xFF007AFF),
                selected = selected,
                surfaceBg = surfaceBg,
                onClick = { onSelectGroup(if (selected) null else group.id) },
            )
        }
    }
}

/** 统一的高辨识度二次确认弹窗（删除、清空、移除设备、轮换密钥、离开空间共用）。 */
@Composable
internal fun ConfirmActionDialog(
    title: String,
    message: String,
    confirmText: String,
    confirmColor: Color? = null,
    usePillConfirmButton: Boolean = false,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = PurePasteColors.current()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title, fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
        text = { Text(message, fontSize = 13.sp, maxLines = 6, overflow = TextOverflow.Ellipsis) },
        confirmButton = {
            if (usePillConfirmButton) {
                Button(
                    onClick = onConfirm,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = confirmColor ?: colors.primary),
                ) { Text(confirmText) }
            } else {
                TextButton(onClick = onConfirm) {
                    Text(confirmText, color = confirmColor ?: colors.primary)
                }
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

/** 统一入站审批 / 出站发起的 6 位 SAS 比对码确认弹窗。 */
@Composable
internal fun SasConfirmDialog(
    icon: ImageVector,
    iconTint: Color,
    title: String,
    description: String,
    sasCode: String?,
    confirmText: String,
    dismissText: String,
    dismissColor: Color? = null,
    confirmEnabled: Boolean = true,
    dismissEnabled: Boolean = true,
    busyText: String? = null,
    onDismissRequest: () -> Unit = {},
    onConfirm: () -> Unit,
    onDismissAction: () -> Unit,
) {
    val colors = PurePasteColors.current()
    AlertDialog(
        onDismissRequest = onDismissRequest,
        icon = {
            Box(
                modifier = Modifier.size(44.dp).clip(CircleShape).background(iconTint.copy(alpha = 0.12f)),
                contentAlignment = Alignment.Center,
            ) {
                Icon(icon, null, tint = iconTint, modifier = Modifier.size(24.dp))
            }
        },
        title = { Text(title, fontWeight = FontWeight.Bold, fontSize = 17.sp) },
        text = {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    text = description,
                    fontSize = 13.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                )
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = colors.primary.copy(alpha = 0.10f),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        text = formatSasCode(sasCode),
                        fontFamily = FontFamily.Monospace,
                        fontSize = 28.sp,
                        fontWeight = FontWeight.Bold,
                        letterSpacing = 3.sp,
                        color = colors.primary,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.padding(vertical = 14.dp),
                    )
                }
                if (!busyText.isNullOrBlank()) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                        Text(busyText, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                }
            }
        },
        confirmButton = {
            Button(
                onClick = onConfirm,
                enabled = confirmEnabled,
                shape = CircleShape,
                colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
            ) { Text(confirmText) }
        },
        dismissButton = {
            TextButton(onClick = onDismissAction, enabled = dismissEnabled) {
                if (dismissColor != null) Text(dismissText, color = dismissColor) else Text(dismissText)
            }
        },
    )
}

/** 统一已配对设备行（主页 LAN 抽屉、悬浮窗 LAN 抽屉、多端同步设置共用）。 */
@Composable
internal fun PairedPeerRow(
    deviceName: String,
    platform: String,
    lanHost: String?,
    lanPort: Int?,
    isOnline: Boolean,
    colors: PurePastePalette,
    showAddressChip: Boolean = false,
    onCopyAddress: ((String) -> Unit)? = null,
    onReconnect: () -> Unit,
    onRemove: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val peerAddr = if (isOnline && !lanHost.isNullOrBlank()) "$lanHost:${lanPort ?: 0}" else null
    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Box(Modifier.size(8.dp).clip(CircleShape).background(if (isOnline) colors.success else colors.muted))
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(deviceName, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (showAddressChip && peerAddr != null) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(platformDisplayName(platform), fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Surface(
                        shape = RoundedCornerShape(6.dp),
                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.06f),
                        modifier = Modifier.clip(RoundedCornerShape(6.dp)).clickable(enabled = onCopyAddress != null) {
                            onCopyAddress?.invoke(peerAddr)
                        },
                    ) {
                        Text(
                            text = peerAddr,
                            fontSize = 10.5.sp,
                            fontFamily = FontFamily.Monospace,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
            } else {
                Text(
                    text = "${platformDisplayName(platform)} · ${peerAddr ?: if (isOnline) "在线" else "离线"}",
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = if (peerAddr != null && onCopyAddress != null) {
                        Modifier.clickable { onCopyAddress(peerAddr) }
                    } else Modifier,
                )
            }
        }
        TextButton(onClick = onReconnect, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)) {
            Text("重连", fontSize = 12.sp)
        }
        if (onRemove != null) {
            TextButton(onClick = onRemove, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)) {
                Text("移除", fontSize = 12.sp, color = colors.danger)
            }
        }
    }
}

/** 统一附近发现设备行（主页 LAN 抽屉与多端同步设置共用）。 */
@Composable
internal fun DiscoveredPeerRow(
    peer: DiscoveredPeer,
    alreadyPaired: Boolean,
    enabled: Boolean,
    colors: PurePastePalette,
    onPair: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Icon(platformDeviceIcon(peer.platform), null, tint = colors.primary, modifier = Modifier.size(21.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(peer.name.ifBlank { peer.host }, fontSize = 13.5.sp, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text("${platformDisplayName(peer.platform)} · ${peer.host}:${peer.port}", fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (alreadyPaired) {
            Surface(shape = CircleShape, color = colors.success.copy(alpha = 0.14f)) {
                Text("已配对", fontSize = 11.sp, fontWeight = FontWeight.SemiBold, color = colors.success, modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp))
            }
        } else {
            CompactPrimaryButton("配对", enabled = enabled, height = 31.dp, onClick = onPair)
        }
    }
}

// --- 6 套跨端（主页 ModalBottomSheet/AlertDialog 与悬浮窗 OverlayScrimSheet）共用弹窗内芯 ---

/** 1. 长按动作菜单内芯。 */
@Composable
internal fun ClipboardItemActionsContent(
    target: ClipboardListItem,
    isOverlay: Boolean,
    onPreview: () -> Unit,
    onPrimaryAction: () -> Unit,
    onShare: () -> Unit,
    onPlainTextAction: () -> Unit,
    onOpenFileDetails: (() -> Unit)? = null,
    onPathAction: () -> Unit,
    onOpenExternal: () -> Unit,
    onSaveOrDownload: (() -> Unit)? = null,
    onTogglePinned: () -> Unit,
    onEditNote: () -> Unit,
    onAssignGroup: () -> Unit,
    onDelete: () -> Unit,
) {
    SheetActionItem(LucideIcons.Eye, "查看完整内容", onClick = onPreview)
    SheetActionItem(
        icon = if (isOverlay) LucideIcons.ClipboardPaste else LucideIcons.Copy,
        label = if (isOverlay) "粘贴（默认）" else "复制（默认）",
        onClick = onPrimaryAction,
    )
    SheetActionItem(LucideIcons.Share2, "分享给其他应用", onClick = onShare)
    if (target.kind == "text") {
        SheetActionItem(LucideIcons.FileText, if (isOverlay) "纯文本粘贴" else "复制为纯文本", onClick = onPlainTextAction)
    }
    if (target.kind == "files") {
        if (onOpenFileDetails != null) {
            SheetActionItem(LucideIcons.FolderOpen, "查看文件列表与操作", onClick = onOpenFileDetails)
        }
        SheetActionItem(LucideIcons.Link, if (isOverlay) "粘贴文件路径" else "复制文件路径", onClick = onPathAction)
        SheetActionItem(LucideIcons.ExternalLink, "打开文件 / 安装 APK", onClick = onOpenExternal)
    }
    if (target.subKind == "url" || target.subKind == "email") {
        SheetActionItem(
            LucideIcons.ExternalLink,
            if (target.subKind == "url") "在浏览器打开链接" else "发送邮件",
            onClick = onOpenExternal,
        )
    }
    if (onSaveOrDownload != null && (target.kind == "image" || target.kind == "files")) {
        SheetActionItem(LucideIcons.Download, "另存到本机（SAF）", onClick = onSaveOrDownload)
    }
    SheetActionItem(LucideIcons.Pin, if (target.isPinned) "取消置顶" else "置顶", onClick = onTogglePinned)
    SheetActionItem(LucideIcons.NotebookPen, "添加 / 编辑备注", onClick = onEditNote)
    SheetActionItem(LucideIcons.Bookmark, "移入自定义分组", onClick = onAssignGroup)
    SheetActionItem(LucideIcons.Trash2, "删除条目", Color(0xFFFF3B30), onClick = onDelete)
}

/** 2. 移入自定义分组内芯。 */
@Composable
internal fun GroupPickerContent(
    groups: List<ClipboardGroupEntity>,
    onSelectGroup: (String?) -> Unit,
) {
    SheetActionItem(LucideIcons.X, "移出分组") { onSelectGroup(null) }
    groups.forEach { g ->
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(12.dp))
                .clickable { onSelectGroup(g.id) }
                .padding(horizontal = 10.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Box(Modifier.size(10.dp).clip(CircleShape).background(parseHexColor(g.icon) ?: Color(0xFF007AFF)))
            Text(g.name, fontSize = 14.5.sp)
        }
    }
}

/** 3. 完整内容预览主体内芯（图片/文件/文本/HTML 源码/敏感脱敏）。 */
@Composable
internal fun ClipboardItemPreviewBody(
    entity: ClipboardItemEntity,
    filesDir: File,
    redactSecrets: Boolean,
    previewRevealed: Boolean,
    showRawHtml: Boolean,
    imageMaxHeight: Dp = 360.dp,
    onOpenImage: ((File) -> Unit)? = null,
    onShareImage: ((File) -> Unit)? = null,
    onSaveImage: ((File) -> Unit)? = null,
    onOpenFileList: (() -> Unit)? = null,
    onShareText: (() -> Unit)? = null,
) {
    when {
        entity.isSensitive && redactSecrets && !previewRevealed -> {
            Text("••••••••••••••••（敏感内容已按隐私设置脱敏）", fontSize = 13.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        entity.kind == "image" -> {
            val file = File(filesDir, entity.content)
            val bmp = rememberCachedBitmap(file.absolutePath)
            if (bmp != null) {
                Box(modifier = Modifier.fillMaxWidth().heightIn(max = imageMaxHeight).clip(RoundedCornerShape(12.dp))) {
                    CheckerboardCanvas(modifier = Modifier.matchParentSize())
                    Image(bmp, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                }
                if (onOpenImage != null && onShareImage != null && onSaveImage != null) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilledTonalButton(onClick = { onOpenImage(file) }, shape = CircleShape, modifier = Modifier.weight(1f)) { Text("打开") }
                        FilledTonalButton(onClick = { onShareImage(file) }, shape = CircleShape, modifier = Modifier.weight(1f)) { Text("分享") }
                        OutlinedButton(onClick = { onSaveImage(file) }, shape = CircleShape, modifier = Modifier.weight(1f)) { Text("另存为") }
                    }
                }
            } else {
                Text("图片暂未就绪或位于远端", fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        entity.kind == "files" -> {
            parseFileSummaryNames(entity.content).forEach { fileName ->
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Icon(fileIconForName(fileName), null, tint = Color(0xFF007AFF), modifier = Modifier.size(18.dp))
                    Text(fileName, fontSize = 13.5.sp, maxLines = 2, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                }
            }
            entity.sizeBytes?.takeIf { it > 0 }?.let {
                Text("总体积：${formatBytesCompact(it)}", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (onOpenFileList != null) {
                Button(onClick = onOpenFileList, shape = CircleShape, modifier = Modifier.fillMaxWidth()) {
                    Text("打开文件操作列表")
                }
            }
        }
        else -> {
            val shownText = if (showRawHtml && !entity.richContent.isNullOrBlank()) entity.richContent else entity.content
            Text(
                text = shownText,
                fontSize = if (showRawHtml) 12.5.sp else 14.sp,
                fontFamily = if (showRawHtml) FontFamily.Monospace else FontFamily.Default,
                lineHeight = 20.sp,
            )
            if (onShareText != null) {
                FilledTonalButton(onClick = onShareText, shape = CircleShape, modifier = Modifier.fillMaxWidth()) {
                    Icon(LucideIcons.Share2, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("分享给其他应用")
                }
            }
        }
    }
}

/** 4. 备注编辑输入框内芯。 */
@Composable
internal fun NoteEditorField(
    value: String,
    onValueChange: (String) -> Unit,
    maxLines: Int = 4,
) {
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        placeholder = { Text("输入备注（留空清除）") },
        modifier = Modifier.fillMaxWidth(),
        maxLines = maxLines,
    )
}

/** 5. 删除确认脱敏摘要文案生成。 */
internal fun deleteConfirmPreview(item: ClipboardListItem, redactSecrets: Boolean, maxLen: Int = 80): String =
    if (item.isSensitive && redactSecrets) "••••••••（敏感内容已隐藏）" else item.summary.orEmpty().take(maxLen)

/** 分组标记色选择行（新建与编辑共用）。 */
@Composable
internal fun GroupColorSwatches(
    selectedHex: String,
    colors: PurePastePalette,
    swatchSize: Dp = 22.dp,
    onSelect: (String) -> Unit,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
        PurePasteColors.GroupColorPalette.forEach { hex ->
            val selected = selectedHex.equals(hex, ignoreCase = true)
            Box(
                modifier = Modifier
                    .size(swatchSize)
                    .clip(CircleShape)
                    .background(parseHexColor(hex) ?: colors.primary)
                    .border(
                        width = if (selected) 2.2.dp else 0.dp,
                        color = if (selected) MaterialTheme.colorScheme.onSurface else Color.Transparent,
                        shape = CircleShape,
                    )
                    .clickable { onSelect(hex) },
            )
        }
    }
}
