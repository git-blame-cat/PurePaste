package com.purepaste.app.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.PersistableBundle
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.platform.AndroidModeManager
import com.purepaste.app.clipboard.ClipboardCaptureController
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.ResolvedFileEntry
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardGroupEntity
import com.purepaste.app.storage.ClipboardItemEntity
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.storage.ClipboardQuery
import com.purepaste.app.storage.DeletePolicy
import com.purepaste.app.sync.ClipboardPasteMode
import com.purepaste.app.sync.DecryptedCloudRecord
import com.purepaste.app.sync.DiscoveredPeer
import com.purepaste.app.sync.HubDeviceItem
import com.purepaste.app.sync.HubSpaceStatus
import com.purepaste.app.sync.LiveTransferState
import com.purepaste.app.sync.PendingPairing
import com.purepaste.app.sync.PurePasteRuntime
import com.purepaste.app.update.AndroidRelease
import com.purepaste.app.update.AndroidUpdateClient
import com.purepaste.app.update.UpdateCheckResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File


@Composable
internal fun CloudRecordPreviewCard(
    record: DecryptedCloudRecord,
    runtime: PurePasteRuntime,
    redactSecrets: Boolean,
    surfaceBg: Color,
    hairline: Color,
) {
    var revealed by remember(record.itemKey, redactSecrets) { mutableStateOf(false) }
    var imageFilePath by remember(record.imageBlobId) { mutableStateOf<String?>(null) }
    LaunchedEffect(record.imageBlobId, record.imageBlobAvailable) {
        if (record.kind == "image" && record.imageBlobId != null) {
            imageFilePath = runtime.loadCloudRecordImage(record)?.absolutePath
        }
    }
    val bmp = rememberCachedBitmap(imageFilePath)
    val redacted = record.isSensitive && redactSecrets && !revealed
    val colors = PurePasteColors.current()

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Surface(shape = CircleShape, color = colors.primary.copy(alpha = 0.12f)) {
                    Text(
                        text = itemTypeLabel(record.kind, record.subKind),
                        fontSize = 10.5.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.primary,
                        modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
                    )
                }
                if (record.isPinned) Icon(LucideIcons.Pin, null, tint = colors.primary, modifier = Modifier.size(12.dp))
                if (record.isFavorite) Icon(LucideIcons.StarFilled, null, tint = colors.warning, modifier = Modifier.size(12.dp))
                Text(
                    text = "${record.contentDeviceName} · ${formatCardTime(record.createdAt)}",
                    fontSize = 11.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                if (record.sizeBytes > 0L) {
                    Text(formatBytesCompact(record.sizeBytes), fontSize = 10.5.sp, fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            if (redacted) {
                Text(
                    text = "••••••••（敏感内容，点击临时查看）",
                    fontSize = 12.5.sp,
                    color = colors.warning,
                    modifier = Modifier.clickable { revealed = true },
                )
            } else {
                if (!record.note.isNullOrBlank()) {
                    Text("备注：${record.note}", fontSize = 12.sp, fontWeight = FontWeight.Medium, color = colors.primary, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                if (record.kind == "image" && bmp != null) {
                    Box(modifier = Modifier.fillMaxWidth().height(110.dp).clip(RoundedCornerShape(8.dp))) {
                        CheckerboardCanvas(modifier = Modifier.matchParentSize())
                        Image(bmp, contentDescription = null, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                    }
                } else {
                    Text(
                        text = record.summary.ifBlank { record.fileName ?: "（无摘要）" },
                        fontSize = 12.5.sp,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                }
            }
        }
    }
}

@Composable
internal fun TransferTaskRow(
    task: LiveTransferState,
    title: String,
    surfaceBg: Color,
    hairline: Color,
    onRetry: () -> Unit,
    onCancel: () -> Unit,
) {
    val directionLabel = if (task.direction == "upload") "上传" else "下载"
    val channelLabel = if (task.sourceKind == "hub") "Go Hub" else "局域网"
    val stateLabel = when (task.state) {
        "pending" -> "排队中"
        "running" -> "传输中"
        "paused" -> "等待手动下载"
        "completed" -> "已完成"
        "failed" -> "传输失败"
        else -> task.state
    }
    val progress = task.progress
    val pct = (progress * 100).toInt()
    val colors = PurePasteColors.current()

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Box(
                    modifier = Modifier
                        .size(30.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(
                            when (task.state) {
                                "completed" -> colors.success.copy(alpha = 0.14f)
                                "failed" -> colors.danger.copy(alpha = 0.14f)
                                else -> colors.primary.copy(alpha = 0.14f)
                            },
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = when {
                            task.state == "completed" -> LucideIcons.CircleCheck
                            task.state == "failed" -> LucideIcons.AlertCircle
                            task.direction == "upload" -> LucideIcons.Upload
                            else -> LucideIcons.Download
                        },
                        contentDescription = null,
                        tint = when (task.state) {
                            "completed" -> colors.success
                            "failed" -> colors.danger
                            else -> colors.primary
                        },
                        modifier = Modifier.size(16.dp),
                    )
                }
                Column(modifier = Modifier.weight(1f)) {
                    Text(title, fontWeight = FontWeight.Medium, fontSize = 13.5.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(
                        "$directionLabel · ${formatBytesCompact(task.plaintextBytes)} · $channelLabel · $stateLabel",
                        fontSize = 11.5.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                if (task.state == "failed" || task.state == "paused") {
                    TextButton(onClick = onRetry, contentPadding = PaddingValues(horizontal = 8.dp)) {
                        Text(if (task.state == "paused") "开始" else "重试", fontSize = 12.sp)
                    }
                } else if (task.state == "running" || task.state == "pending") {
                    TextButton(onClick = onCancel, contentPadding = PaddingValues(horizontal = 8.dp)) {
                        Text("取消", fontSize = 12.sp, color = colors.danger)
                    }
                }
            }
            if (task.state in setOf("running", "pending")) {
                val speed = task.formattedSpeed()
                val label = if (speed != null) "$pct% · $speed" else "$pct%"
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    SleekTransferBar(
                        progress = progress,
                        modifier = Modifier.weight(1f),
                    )
                    Text(
                        label,
                        fontSize = 11.sp,
                        color = colors.primary,
                        style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
                    )
                }
            }
            if (task.state == "failed" && !task.lastError.isNullOrBlank()) {
                Text(
                    text = "原因：${humanTransferError(task.lastError)}",
                    fontSize = 11.sp,
                    color = colors.danger,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/** 1:1 对齐 EcoPaste AndroidFileDetailsDrawer：列出多文件/目录内全部文件，逐项支持打开/安装 APK 与另存为，底部支持批量导出。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AndroidFileDetailsDrawer(
    entity: ClipboardItemEntity,
    runtime: PurePasteRuntime,
    surfaceBg: Color,
    hairline: Color,
    onSaveFile: (File, String) -> Unit,
    onExportZip: (File) -> Unit,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var snapshotFile by remember(entity.id) { mutableStateOf<File?>(null) }
    var externalTreeUri by remember(entity.id) { mutableStateOf<Uri?>(null) }
    var entries by remember(entity.id) { mutableStateOf<List<ResolvedFileEntry>>(emptyList()) }
    var loading by remember(entity.id) { mutableStateOf(true) }

    LaunchedEffect(entity.id, entity.sourceRevision) {
        loading = true
        val info = runtime.localContentInfo(entity.syncKey)
        val snap = info?.file?.takeIf(File::exists)
        snapshotFile = snap
        externalTreeUri = info?.externalUri?.takeIf { info.isExternalTree }
        entries = when {
            snap != null -> SafFileHelper.listSnapshotEntries(snap, parseFileSummaryNames(entity.content))
            info?.externalUri != null && info.isExternalTree -> {
                val listed = withContext(Dispatchers.IO) { SafFileHelper.listExternalTreeFiles(context, info.externalUri) }
                if (listed.isNotEmpty()) {
                    listed.map { (uri, name, size) ->
                        ResolvedFileEntry(name, name, size, null, null, externalUri = uri)
                    }
                } else {
                    parseFileSummaryNames(entity.content).map { ResolvedFileEntry(it, it, null, null, null) }
                }
            }
            info?.externalUri != null -> {
                val singleName = parseFileSummaryNames(entity.content).firstOrNull() ?: entity.summary.orEmpty().ifBlank { "file" }
                listOf(ResolvedFileEntry(singleName, singleName, entity.sizeBytes, null, null, externalUri = info.externalUri))
            }
            else -> SafFileHelper.listSnapshotEntries(null, parseFileSummaryNames(entity.content))
        }
        loading = false
    }

    suspend fun resolveSingleFile(entry: ResolvedFileEntry): File? {
        if (entry.localFile != null && entry.localFile.isFile) return entry.localFile
        val snap = snapshotFile ?: return null
        val zipEntry = entry.zipEntryName ?: return null
        return SafFileHelper.extractZipEntryToCache(context, snap, zipEntry)
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 18.dp, vertical = 4.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            MobileSheetHeader(
                icon = LucideIcons.FolderOpen,
                iconBg = Color(0xFFF97316),
                title = "文件详情 (${entries.size})",
                subtitle = entity.sizeBytes?.takeIf { it > 0 }?.let { "总体积 ${formatBytesCompact(it)}" } ?: "点击单个文件打开或另存",
                onClose = onDismiss,
            )

            if (loading) {
                Box(modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator(modifier = Modifier.size(24.dp), strokeWidth = 2.dp)
                }
            } else {
                entries.forEach { entry ->
                    val available = entry.externalUri != null || entry.localFile?.isFile == true || (snapshotFile?.isFile == true && entry.zipEntryName != null)
                    Surface(
                        shape = RoundedCornerShape(14.dp),
                        color = surfaceBg,
                        modifier = Modifier.fillMaxWidth().border(0.6.dp, hairline, RoundedCornerShape(14.dp)),
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            Icon(
                                imageVector = fileIconForName(entry.displayName),
                                contentDescription = null,
                                tint = if (available) Color(0xFF007AFF) else MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(20.dp),
                            )
                            Column(modifier = Modifier.weight(1f)) {
                                Text(entry.displayName, fontSize = 13.5.sp, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                val sub = buildList {
                                    entry.sizeBytes?.takeIf { it >= 0 }?.let { add(formatBytesCompact(it)) }
                                    if (entry.relativePath != entry.displayName) add(entry.relativePath)
                                    if (!available) add("本地文件不可用")
                                }.joinToString(" · ")
                                if (sub.isNotBlank()) {
                                    Text(sub, fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                }
                            }
                            if (available) {
                                IconButton(
                                    onClick = {
                                        scope.launch {
                                            val extUri = entry.externalUri
                                            if (extUri != null) {
                                                val (_, msg) = SafFileHelper.openExternalUri(context, extUri, entry.displayName, isTree = false)
                                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                            } else {
                                                val resolved = resolveSingleFile(entry)
                                                if (resolved != null) {
                                                    val (_, msg) = SafFileHelper.openLocalFile(context, resolved, entry.displayName)
                                                    Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                                } else {
                                                    Toast.makeText(context, "无法读取该文件", Toast.LENGTH_SHORT).show()
                                                }
                                            }
                                        }
                                    },
                                    modifier = Modifier.size(32.dp),
                                ) {
                                    Icon(LucideIcons.ExternalLink, contentDescription = "打开", tint = Color(0xFF007AFF), modifier = Modifier.size(18.dp))
                                }
                                IconButton(
                                    onClick = {
                                        scope.launch {
                                            val extUri = entry.externalUri
                                            if (extUri != null) {
                                                val (ok, msg) = SafFileHelper.shareExternalUri(context, extUri, entry.displayName, isTree = false)
                                                if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                            } else {
                                                val resolved = resolveSingleFile(entry)
                                                if (resolved != null) {
                                                    val (ok, msg) = SafFileHelper.shareLocalFile(context, resolved, entry.displayName)
                                                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                                } else {
                                                    Toast.makeText(context, "无法读取该文件", Toast.LENGTH_SHORT).show()
                                                }
                                            }
                                        }
                                    },
                                    modifier = Modifier.size(32.dp),
                                ) {
                                    Icon(LucideIcons.Share2, contentDescription = "分享", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(18.dp))
                                }
                                if (entry.externalUri == null) {
                                    IconButton(
                                        onClick = {
                                            scope.launch {
                                                val resolved = resolveSingleFile(entry)
                                                if (resolved != null) {
                                                    onDismiss()
                                                    onSaveFile(resolved, entry.displayName)
                                                } else {
                                                    Toast.makeText(context, "无法读取该文件", Toast.LENGTH_SHORT).show()
                                                }
                                            }
                                        },
                                        modifier = Modifier.size(32.dp),
                                    ) {
                                        Icon(LucideIcons.Download, contentDescription = "另存为", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(18.dp))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            snapshotFile?.let { snap ->
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                    FilledTonalButton(
                        onClick = {
                            scope.launch {
                                val fallback = entries.firstOrNull()?.displayName ?: snap.name
                                val (ok, msg) = SafFileHelper.shareZipOrDirectory(context, snap, fallback)
                                if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            }
                        },
                        shape = CircleShape,
                        modifier = Modifier.weight(1f),
                    ) { Text(if (entries.size > 1) "分享全部" else "分享") }
                    Button(
                        onClick = {
                            onDismiss()
                            if (snap.isDirectory || snap.name.lowercase().endsWith(".zip")) {
                                onExportZip(snap)
                            } else {
                                val name = entries.firstOrNull()?.displayName ?: snap.name
                                onSaveFile(snap, name)
                            }
                        },
                        shape = CircleShape,
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
                        modifier = Modifier.weight(1.4f),
                    ) { Text(if (entries.size > 1) "批量导出到文件夹" else "另存到本机") }
                }
            }
            if (snapshotFile == null) {
                externalTreeUri?.let { treeUri ->
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        FilledTonalButton(
                            onClick = {
                                scope.launch {
                                    val fallback = entries.firstOrNull()?.displayName ?: entity.summary.orEmpty().ifBlank { "files" }
                                    val (ok, msg) = SafFileHelper.shareExternalUri(context, treeUri, fallback, isTree = true)
                                    if (!ok) Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                                }
                            },
                            shape = CircleShape,
                            modifier = Modifier.weight(1f),
                        ) { Text(if (entries.size > 1) "分享全部" else "分享") }
                        Button(
                            onClick = {
                                val (_, msg) = SafFileHelper.openExternalUri(context, treeUri, entity.summary.orEmpty(), isTree = true)
                                Toast.makeText(context, msg, Toast.LENGTH_SHORT).show()
                            },
                            shape = CircleShape,
                            colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF007AFF)),
                            modifier = Modifier.weight(1.4f),
                        ) { Text("打开保存目录") }
                    }
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }
}

/** 统一底部抽屉头部（对齐 EcoPaste MobileSheet）。 */
@Composable
internal fun MobileSheetHeader(
    icon: ImageVector,
    iconBg: Color,
    title: String,
    subtitle: String? = null,
    extraActions: @Composable RowScope.() -> Unit = {},
    onClose: () -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Box(
            modifier = Modifier
                .size(34.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(iconBg.copy(alpha = 0.14f)),
            contentAlignment = Alignment.Center,
        ) {
            Icon(icon, contentDescription = null, tint = iconBg, modifier = Modifier.size(18.dp))
        }
        Column(modifier = Modifier.weight(1f)) {
            Text(title, fontSize = 16.sp, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!subtitle.isNullOrBlank()) {
                Text(subtitle, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        extraActions()
        IconButton(onClick = onClose, modifier = Modifier.size(40.dp)) {
            Icon(LucideIcons.X, contentDescription = "关闭", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(18.dp))
        }
    }
}

@Composable
internal fun ClipboardCardListPage(
    runtime: PurePasteRuntime,
    query: ClipboardQuery,
    redactSecrets: Boolean,
    fileLimit: Int,
    deletePolicy: DeletePolicy,
    isFavoriteTab: Boolean,
    callbacks: CardActionCallbacks,
    onImportFiles: () -> Unit = {},
    onOpenLan: () -> Unit = {},
) {
    val items by remember(query) { runtime.clipboardRepository.observe(query) }.collectAsState(initial = emptyList())
    if (items.isEmpty()) {
        Box(modifier = Modifier.fillMaxSize().padding(horizontal = 32.dp), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(
                    modifier = Modifier
                        .size(64.dp)
                        .clip(CircleShape)
                        .background(Color(0xFF007AFF).copy(alpha = 0.09f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        if (query.keyword.isNotBlank()) LucideIcons.SearchX else LucideIcons.ClipboardPaste,
                        contentDescription = null,
                        tint = Color(0xFF007AFF).copy(alpha = 0.72f),
                        modifier = Modifier.size(30.dp),
                    )
                }
                Text(
                    text = if (query.keyword.isNotBlank()) "未找到匹配的剪贴板记录" else "暂无剪贴板记录",
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.85f),
                )
                Text(
                    text = if (query.keyword.isNotBlank()) "试试更换关键词或切换分类标签" else "复制文字、图片或链接后将自动收录，也可直接导入文件或连接电脑同步",
                    fontSize = 12.5.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                    lineHeight = 18.sp,
                )
                if (query.keyword.isBlank()) {
                    Spacer(Modifier.height(4.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        FilledTonalButton(
                            onClick = onOpenLan,
                            shape = CircleShape,
                            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 0.dp),
                            modifier = Modifier.height(36.dp),
                        ) {
                            Icon(LucideIcons.Wifi, null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(5.dp))
                            Text("局域网配对", fontSize = 12.5.sp)
                        }
                        OutlinedButton(
                            onClick = onImportFiles,
                            shape = CircleShape,
                            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 0.dp),
                            modifier = Modifier.height(36.dp),
                        ) {
                            Icon(LucideIcons.Upload, null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(5.dp))
                            Text("导入文件", fontSize = 12.5.sp)
                        }
                    }
                }
            }
        }
    } else {
        val syncEnv = rememberSyncCardEnv(runtime)
        val listState = rememberLazyListState()
        val topKey = items.firstOrNull()?.let { "${it.id}:${it.updatedAt}" }
        var previousTopKey by remember(query) { mutableStateOf<String?>(null) }
        LaunchedEffect(query) {
            listState.scrollToItem(0)
        }
        LaunchedEffect(topKey) {
            if (topKey != null && previousTopKey != null && topKey != previousTopKey && listState.firstVisibleItemIndex <= 2) {
                listState.scrollToItem(0)
            }
            previousTopKey = topKey
        }
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(start = 12.dp, end = 12.dp, top = 4.dp, bottom = 18.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            items(items, key = { it.id }) { item ->
                SharedClipboardCard(
                    item = item,
                    runtime = runtime,
                    keyword = query.keyword,
                    redactSecrets = redactSecrets,
                    fileItemLimit = fileLimit,
                    callbacks = callbacks,
                    compact = false,
                    canDelete = deletePolicy.canDelete(item, isFavoriteTab),
                    syncEnv = syncEnv,
                )
            }
        }
    }
}

@Composable
internal fun CategoryPillChip(
    label: String,
    icon: ImageVector?,
    dotColor: Color?,
    selected: Boolean,
    surfaceBg: Color,
    onClick: () -> Unit,
) {
    Surface(
        shape = CircleShape,
        color = if (selected) Color(0xFF007AFF) else surfaceBg,
        shadowElevation = if (selected) 1.5.dp else 0.dp,
        modifier = Modifier
            .clip(CircleShape)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(3.5.dp),
        ) {
            if (dotColor != null) {
                Box(
                    modifier = Modifier
                        .size(7.5.dp)
                        .clip(CircleShape)
                        .background(if (selected) Color.White else dotColor),
                )
            } else if (icon != null) {
                Icon(
                    icon,
                    contentDescription = null,
                    tint = if (selected) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(13.dp),
                )
            }
            Text(
                text = label,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium,
                color = if (selected) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

fun platformDisplayName(platform: String): String = when (platform.lowercase()) {
    "macos" -> "macOS"
    "windows" -> "Windows"
    "android" -> "Android"
    else -> platform.ifBlank { "未知设备" }
}

fun platformDeviceIcon(platform: String): ImageVector = when (platform.lowercase()) {
    "macos" -> LucideIcons.Laptop
    "windows" -> LucideIcons.Monitor
    "android" -> LucideIcons.Smartphone
    else -> LucideIcons.MonitorSmartphone
}

@Composable
internal fun SheetActionItem(
    icon: ImageVector,
    label: String,
    tint: Color = MaterialTheme.colorScheme.onSurface,
    onClick: () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(icon, null, tint = tint, modifier = Modifier.size(20.dp))
        Text(label, fontSize = 14.5.sp, color = tint)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun GroupManagerSheet(
    groups: List<ClipboardGroupEntity>,
    runtime: PurePasteRuntime,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val colors = PurePasteColors.current()
    val palette = listOf("#007AFF", "#34C759", "#FF9500", "#AF52DE", "#FF2D55", "#0D9488")
    var newName by remember { mutableStateOf("") }
    var newColor by remember { mutableStateOf(palette.first()) }
    var editingGroup by remember { mutableStateOf<ClipboardGroupEntity?>(null) }
    var editName by remember { mutableStateOf("") }
    var editColor by remember { mutableStateOf(palette.first()) }
    var deleteGroupTarget by remember { mutableStateOf<ClipboardGroupEntity?>(null) }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 18.dp, vertical = 4.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            MobileSheetHeader(
                icon = LucideIcons.Bookmark,
                iconBg = colors.primary,
                title = "自定义分组管理",
                subtitle = "支持排序、显隐、颜色标记与多端同步",
                onClose = onDismiss,
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedTextField(
                    value = newName,
                    onValueChange = { newName = it },
                    placeholder = { Text("新建分组名称") },
                    singleLine = true,
                    modifier = Modifier.weight(1f),
                )
                Button(
                    onClick = {
                        val trimmed = newName.trim()
                        if (trimmed.isNotEmpty()) {
                            newName = ""
                            scope.launch { runtime.saveGroup(null, trimmed, newColor, false, groups.size) }
                        }
                    },
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                ) { Text("添加") }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("标记色", fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                palette.forEach { hex ->
                    val selected = newColor.equals(hex, ignoreCase = true)
                    Box(
                        modifier = Modifier
                            .size(22.dp)
                            .clip(CircleShape)
                            .background(parseHexColor(hex) ?: colors.primary)
                            .border(
                                width = if (selected) 2.2.dp else 0.dp,
                                color = if (selected) MaterialTheme.colorScheme.onSurface else Color.Transparent,
                                shape = CircleShape,
                            )
                            .clickable { newColor = hex },
                    )
                }
            }
            if (groups.isEmpty()) {
                Text(
                    text = "暂无自定义分组，可先在上方新建一个常用分组。",
                    fontSize = 12.5.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(vertical = 8.dp),
                )
            }
            groups.forEachIndexed { idx, group ->
                var menuExpanded by remember(group.id) { mutableStateOf(false) }
                Surface(
                    shape = RoundedCornerShape(12.dp),
                    color = colors.surfaceBg,
                    modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(12.dp)),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Box(Modifier.size(10.dp).clip(CircleShape).background(parseHexColor(group.icon) ?: colors.primary))
                        Spacer(Modifier.width(9.dp))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = group.name,
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Medium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (group.isHidden) {
                                Text("已在顶栏隐藏", fontSize = 10.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                        IconButton(
                            onClick = {
                                if (idx > 0) {
                                    val prev = groups[idx - 1]
                                    scope.launch {
                                        runtime.saveGroup(group.id, group.name, group.icon, group.isHidden, idx - 1)
                                        runtime.saveGroup(prev.id, prev.name, prev.icon, prev.isHidden, idx)
                                    }
                                }
                            },
                            enabled = idx > 0,
                            modifier = Modifier.size(38.dp),
                        ) {
                            Icon(LucideIcons.ChevronUp, contentDescription = "上移", modifier = Modifier.size(17.dp))
                        }
                        IconButton(
                            onClick = {
                                if (idx < groups.lastIndex) {
                                    val next = groups[idx + 1]
                                    scope.launch {
                                        runtime.saveGroup(group.id, group.name, group.icon, group.isHidden, idx + 1)
                                        runtime.saveGroup(next.id, next.name, next.icon, next.isHidden, idx)
                                    }
                                }
                            },
                            enabled = idx < groups.lastIndex,
                            modifier = Modifier.size(38.dp),
                        ) {
                            Icon(LucideIcons.ChevronDown, contentDescription = "下移", modifier = Modifier.size(17.dp))
                        }
                        IconButton(
                            onClick = { scope.launch { runtime.saveGroup(group.id, group.name, group.icon, !group.isHidden, group.sortOrder) } },
                            modifier = Modifier.size(38.dp),
                        ) {
                            Icon(
                                imageVector = if (group.isHidden) LucideIcons.EyeOff else LucideIcons.Eye,
                                contentDescription = "显示/隐藏",
                                tint = if (group.isHidden) MaterialTheme.colorScheme.onSurfaceVariant else colors.primary,
                                modifier = Modifier.size(17.dp),
                            )
                        }
                        Box {
                            IconButton(onClick = { menuExpanded = true }, modifier = Modifier.size(38.dp)) {
                                Icon(LucideIcons.MoreVertical, contentDescription = "更多操作", modifier = Modifier.size(17.dp))
                            }
                            DropdownMenu(expanded = menuExpanded, onDismissRequest = { menuExpanded = false }) {
                                DropdownMenuItem(
                                    leadingIcon = { Icon(LucideIcons.Pencil, null, modifier = Modifier.size(16.dp)) },
                                    text = { Text("编辑名称与颜色") },
                                    onClick = {
                                        menuExpanded = false
                                        editingGroup = group
                                        editName = group.name
                                        editColor = group.icon.takeIf { parseHexColor(it) != null } ?: palette.first()
                                    },
                                )
                                DropdownMenuItem(
                                    leadingIcon = { Icon(LucideIcons.Trash2, null, tint = colors.danger, modifier = Modifier.size(16.dp)) },
                                    text = { Text("删除分组", color = colors.danger) },
                                    onClick = {
                                        menuExpanded = false
                                        deleteGroupTarget = group
                                    },
                                )
                            }
                        }
                    }
                }
            }
            Spacer(Modifier.height(16.dp))
        }
    }

    editingGroup?.let { target ->
        AlertDialog(
            onDismissRequest = { editingGroup = null },
            title = { Text("编辑分组", fontSize = 16.sp, fontWeight = FontWeight.SemiBold) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    OutlinedTextField(
                        value = editName,
                        onValueChange = { editName = it },
                        label = { Text("分组名称") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text("分组颜色", fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            palette.forEach { hex ->
                                val selected = editColor.equals(hex, ignoreCase = true)
                                Box(
                                    modifier = Modifier
                                        .size(24.dp)
                                        .clip(CircleShape)
                                        .background(parseHexColor(hex) ?: colors.primary)
                                        .border(
                                            width = if (selected) 2.2.dp else 0.dp,
                                            color = if (selected) MaterialTheme.colorScheme.onSurface else Color.Transparent,
                                            shape = CircleShape,
                                        )
                                        .clickable { editColor = hex },
                                )
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    val trimmed = editName.trim()
                    if (trimmed.isNotEmpty()) {
                        scope.launch { runtime.saveGroup(target.id, trimmed, editColor, target.isHidden, target.sortOrder) }
                    }
                    editingGroup = null
                }) { Text("保存") }
            },
            dismissButton = { TextButton(onClick = { editingGroup = null }) { Text("取消") } },
        )
    }

    deleteGroupTarget?.let { target ->
        AlertDialog(
            onDismissRequest = { deleteGroupTarget = null },
            title = { Text("确认删除分组「${target.name}」？") },
            text = { Text("分组内的剪贴板记录不会丢失，会保留在全部历史中。") },
            confirmButton = {
                TextButton(onClick = {
                    deleteGroupTarget = null
                    scope.launch { runtime.deleteGroup(target.id) }
                }) { Text("删除", color = colors.danger) }
            },
            dismissButton = { TextButton(onClick = { deleteGroupTarget = null }) { Text("取消") } },
        )
    }
}

/** 主页同步抽屉与设置页云端记录抽屉共用的云端快照状态控制器。 */
@Stable
internal class CloudSnapshotState(
    private val runtime: PurePasteRuntime,
    private val hubConfigured: Boolean,
) {
    var hubDevices by mutableStateOf<List<HubDeviceItem>>(emptyList())
    var hubStatus by mutableStateOf<HubSpaceStatus?>(null)
    var cloudRecords by mutableStateOf<List<DecryptedCloudRecord>>(emptyList())
    var cloudTotal by mutableIntStateOf(0)
    var cloudHasMore by mutableStateOf(false)
    var cloudNextBefore by mutableStateOf<Long?>(null)
    var cloudLoading by mutableStateOf(false)
    var hubErrorMsg by mutableStateOf<String?>(null)

    suspend fun load(append: Boolean = false) {
        if (!hubConfigured) return
        cloudLoading = true
        hubErrorMsg = null
        runCatching {
            if (!append) {
                runtime.refreshHubServerVersion()
                val dResp = runtime.hubManagement.devices()
                hubDevices = dResp.devices
                hubStatus = dResp.hubStatus
            }
            val page = runtime.fetchDecryptedCloudRecords(
                before = if (append) cloudNextBefore else null,
                limit = 20,
            ).getOrThrow()
            hubStatus = page.hubStatus
            cloudTotal = page.total
            cloudHasMore = page.hasMore
            cloudNextBefore = page.nextBeforeSeq
            cloudRecords = if (append) cloudRecords + page.records else page.records
        }.onFailure { err ->
            hubErrorMsg = "快照读取失败：${err.message ?: err.javaClass.simpleName}"
        }
        cloudLoading = false
    }
}

@Composable
internal fun rememberCloudSnapshotState(
    runtime: PurePasteRuntime,
    hubConfigured: Boolean,
): CloudSnapshotState = remember(runtime, hubConfigured) {
    CloudSnapshotState(runtime, hubConfigured)
}

/** 主页与设置页共用的云端状态、配额、设备列表与只读解密记录区段。 */
internal fun LazyListScope.cloudSyncItems(
    state: CloudSnapshotState,
    runtime: PurePasteRuntime,
    hubConfigured: Boolean,
    hubConnected: Boolean,
    spaceName: String,
    serverVersion: String?,
    redactSecrets: Boolean,
    colors: PurePastePalette,
    onCopyUrl: () -> Unit,
    onReconnect: () -> Unit,
    onLoadMore: () -> Unit,
    onManageHub: (() -> Unit)? = null,
) {
    if (!hubConfigured) {
        item(key = "hub_unconfigured") {
            CloudHubUnconfiguredCard(colors = colors, onConfigure = onManageHub)
        }
        return
    }
    item(key = "hub_status") {
        CloudStatusSummaryCard(
            hubConnected = hubConnected,
            spaceName = spaceName,
            serverVersion = serverVersion,
            hubUrl = runtime.configuredHubUrl(),
            colors = colors,
            onCopyUrl = onCopyUrl,
            onReconnect = onReconnect,
        )
    }
    state.hubErrorMsg?.let { msg ->
        item(key = "hub_error") { Text(msg, fontSize = 12.sp, color = colors.danger) }
    }
    state.hubStatus?.let { st ->
        item(key = "hub_quota") {
            CloudQuotaSummaryCard(st = st, colors = colors)
        }
    }
    if (state.hubDevices.isNotEmpty()) {
        item(key = "hub_devices_title") {
            Text(
                "云端设备 (${state.hubDevices.size})",
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        item(key = "hub_devices_list") {
            CloudDevicesCard(devices = state.hubDevices, localDeviceId = runtime.deviceId, colors = colors)
        }
    }
    item(key = "hub_records_title") {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                text = "云端剪贴板记录（只读 · ${state.cloudTotal} 条）",
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.weight(1f),
            )
            if (state.cloudLoading) {
                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 1.8.dp)
            }
        }
    }
    if (state.cloudRecords.isEmpty() && !state.cloudLoading) {
        item(key = "hub_records_empty") {
            Surface(
                shape = RoundedCornerShape(14.dp),
                color = colors.surfaceBg,
                modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
            ) {
                Text(
                    text = "云端暂无存活记录（端到端加密存储，本机自动解密预览）",
                    fontSize = 12.sp,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(12.dp),
                )
            }
        }
    } else {
        items(state.cloudRecords, key = { it.itemKey }) { rec ->
            CloudRecordPreviewCard(
                record = rec,
                runtime = runtime,
                redactSecrets = redactSecrets,
                surfaceBg = colors.surfaceBg,
                hairline = colors.hairline,
            )
        }
        if (state.cloudHasMore && !state.cloudLoading) {
            item(key = "hub_load_more") {
                OutlinedButton(
                    onClick = onLoadMore,
                    shape = CircleShape,
                    modifier = Modifier.fillMaxWidth(),
                ) { Text("加载更多云端记录", fontSize = 12.sp) }
            }
        }
    }
    if (onManageHub != null) {
        item(key = "hub_manage_btn") {
            Button(
                onClick = onManageHub,
                shape = CircleShape,
                colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                modifier = Modifier.fillMaxWidth(),
            ) { Text("管理云端同步设置") }
        }
    }
}

/** 可复用的只读端到端解密「云端剪贴板记录与设备」底部抽屉（LazyColumn 虚拟化列表，供主页与设置页共用）。 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CloudRecordsBottomSheet(
    runtime: PurePasteRuntime,
    redactSecrets: Boolean,
    hubConfigured: Boolean,
    hubConnected: Boolean,
    onManageHub: (() -> Unit)? = null,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = PurePasteColors.current()
    val syncState by runtime.syncState.collectAsState(initial = null)
    val hubServerVersion by runtime.hubServerVersion.collectAsState()
    val spaceTitle = syncState?.spaceName?.trim()?.ifEmpty { "我的同步空间" } ?: "我的同步空间"
    val cloudState = rememberCloudSnapshotState(runtime, hubConfigured)

    LaunchedEffect(hubConfigured) {
        if (hubConfigured) cloudState.load(append = false)
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        LazyColumn(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(max = 620.dp),
            contentPadding = PaddingValues(start = 18.dp, end = 18.dp, top = 4.dp, bottom = 22.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            item(key = "header") {
                MobileSheetHeader(
                    icon = if (hubConfigured) LucideIcons.Cloud else LucideIcons.CloudOff,
                    iconBg = when {
                        !hubConfigured -> colors.muted
                        hubConnected -> colors.success
                        else -> colors.primary
                    },
                    title = "云端同步",
                    subtitle = if (hubConfigured) "$spaceTitle · ${if (hubConnected) "已连接" else "重连中"}" else "纯局域网模式（未启用云端）",
                    extraActions = {
                        if (hubConfigured) {
                            TextButton(onClick = { scope.launch { cloudState.load(append = false) } }) {
                                Text("刷新", fontSize = 12.sp)
                            }
                        }
                    },
                    onClose = onDismiss,
                )
            }

            cloudSyncItems(
                state = cloudState,
                runtime = runtime,
                hubConfigured = hubConfigured,
                hubConnected = hubConnected,
                spaceName = spaceTitle,
                serverVersion = hubServerVersion,
                redactSecrets = redactSecrets,
                colors = colors,
                onCopyUrl = { copyUiTextIgnoringCapture(context, "云端地址", runtime.configuredHubUrl()) },
                onReconnect = {
                    scope.launch {
                        runtime.reconnectHubOnly()
                        Toast.makeText(context, "已触发云端重连", Toast.LENGTH_SHORT).show()
                    }
                },
                onLoadMore = { scope.launch { cloudState.load(append = true) } },
                onManageHub = onManageHub?.let { fn -> { onDismiss(); fn() } },
            )
        }
    }
}

internal fun copyUiTextIgnoringCapture(context: Context, label: String, text: String) {
    if (text.isBlank()) return
    val cm = context.getSystemService(ClipboardManager::class.java)
    val clip = ClipData.newPlainText(label, text).apply {
        description.extras = PersistableBundle().apply {
            putString(ClipboardCaptureController.ORIGIN_EXTRA, "purepaste-ui-copy")
        }
    }
    cm?.setPrimaryClip(clip)
    Toast.makeText(context, "已复制$label", Toast.LENGTH_SHORT).show()
}

@Composable
internal fun CloudStatusSummaryCard(
    hubConnected: Boolean,
    spaceName: String,
    serverVersion: String?,
    hubUrl: String,
    colors: PurePastePalette,
    onCopyUrl: () -> Unit,
    onReconnect: (() -> Unit)? = null,
) {
    val versionLabel = serverVersion?.trim()?.takeIf(String::isNotEmpty)?.let {
        if (it.startsWith("v", ignoreCase = true)) "服务端 $it" else "服务端 v$it"
    } ?: if (hubConnected) "服务端版本未知 · 建议更新镜像" else "连接后读取服务端版本"
    val badgeColor = if (hubConnected) colors.success else colors.primary

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = colors.surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Box(
                    modifier = Modifier.size(30.dp).clip(RoundedCornerShape(8.dp)).background(badgeColor.copy(alpha = 0.14f)),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(LucideIcons.Cloud, contentDescription = null, tint = badgeColor, modifier = Modifier.size(16.dp))
                }
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = if (hubConnected) "云端已同步" else "正在等待重连…",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                        )
                        Surface(
                            shape = CircleShape,
                            color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.06f),
                        ) {
                            Text(
                                text = spaceName,
                                fontSize = 10.5.sp,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
                            )
                        }
                    }
                    Text(
                        text = versionLabel,
                        fontSize = 11.5.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                if (onReconnect != null) {
                    TextButton(
                        onClick = onReconnect,
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                        modifier = Modifier.height(28.dp),
                    ) {
                        Text("重连", fontSize = 12.sp)
                    }
                }
            }
            if (hubUrl.isNotBlank()) {
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.055f),
                    modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable(onClick = onCopyUrl),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Icon(
                            LucideIcons.Link,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.size(13.dp),
                        )
                        Text(
                            text = hubUrl,
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        Text(
                            text = "复制",
                            fontSize = 10.5.sp,
                            color = colors.primary,
                            fontWeight = FontWeight.Medium,
                        )
                    }
                }
            }
        }
    }
}

@Composable
internal fun CloudHubUnconfiguredCard(
    colors: PurePastePalette,
    onConfigure: (() -> Unit)? = null,
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = colors.surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(
            modifier = Modifier.padding(16.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(
                modifier = Modifier.size(44.dp).clip(CircleShape).background(colors.primary.copy(alpha = 0.10f)),
                contentAlignment = Alignment.Center,
            ) {
                Icon(LucideIcons.CloudOff, contentDescription = null, tint = colors.primary, modifier = Modifier.size(22.dp))
            }
            Text("当前处于纯局域网模式", fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
            Text(
                text = "未开启云端同步时，同一 Wi-Fi / 热点下仍可满速端到端加密直连；配置自建云端服务后可补充跨公网与离线中转，并在此解密查看云端记录与设备。",
                fontSize = 12.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
                lineHeight = 17.sp,
            )
            if (onConfigure != null) {
                Button(
                    onClick = onConfigure,
                    shape = CircleShape,
                    colors = ButtonDefaults.buttonColors(containerColor = colors.primary),
                    modifier = Modifier.padding(top = 4.dp).fillMaxWidth(),
                ) { Text("前往同步设置", fontSize = 13.sp) }
            }
        }
    }
}

@Composable
internal fun CloudQuotaSummaryCard(
    st: HubSpaceStatus,
    colors: PurePastePalette,
) {
    val ratio = if (st.maxBytes > 0L) (st.usedBytes.toFloat() / st.maxBytes.toFloat()).coerceIn(0f, 1f) else 0f
    val percent = (ratio * 100f).toInt()
    val itemsPart = if (st.maxItems > 0) "记录 ${st.itemCount}/${st.maxItems}" else "记录 ${st.itemCount}"
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = colors.surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("云端存储", fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
                Text(
                    text = "$percent%",
                    fontSize = 11.5.sp,
                    fontFamily = FontFamily.Monospace,
                    color = if (ratio > 0.85f) colors.warning else colors.primary,
                )
            }
            LinearProgressIndicator(
                progress = { ratio },
                modifier = Modifier.fillMaxWidth().height(5.dp).clip(CircleShape),
                color = if (ratio > 0.85f) colors.warning else colors.primary,
            )
            val retentionPart = if (st.retentionDays > 0) "保留 ${st.retentionDays} 天" else "永久保留"
            Text(
                text = "已用 ${formatBytesCompact(st.usedBytes)} / ${formatBytesCompact(st.maxBytes)} · $itemsPart · 附件 ${st.blobCount} · $retentionPart",
                fontSize = 11.sp,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
internal fun CloudDevicesCard(
    devices: List<HubDeviceItem>,
    localDeviceId: String,
    colors: PurePastePalette,
) {
    Surface(
        shape = RoundedCornerShape(14.dp),
        color = colors.surfaceBg,
        modifier = Modifier.fillMaxWidth().border(0.6.dp, colors.hairline, RoundedCornerShape(14.dp)),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            devices.forEach { dev ->
                val isSelf = dev.deviceId.equals(localDeviceId, ignoreCase = true)
                val verSuffix = dev.appVersion.trim().takeIf(String::isNotEmpty)?.let {
                    if (it.startsWith("v", ignoreCase = true)) " · $it" else " · v$it"
                } ?: ""
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(Modifier.size(7.dp).clip(CircleShape).background(if (dev.online) colors.success else colors.muted))
                    Text(
                        text = dev.deviceName.ifBlank { dev.deviceId.take(8) },
                        fontSize = 13.sp,
                        fontWeight = FontWeight.Medium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (isSelf) {
                        Surface(
                            shape = CircleShape,
                            color = colors.primary.copy(alpha = 0.12f),
                        ) {
                            Text(
                                text = "本机",
                                fontSize = 10.sp,
                                fontWeight = FontWeight.Medium,
                                color = colors.primary,
                                modifier = Modifier.padding(horizontal = 6.dp, vertical = 1.dp),
                            )
                        }
                    }
                    Spacer(modifier = Modifier.weight(1f))
                    Text(
                        text = "${platformDisplayName(dev.platform)}$verSuffix",
                        fontSize = 11.sp,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}
