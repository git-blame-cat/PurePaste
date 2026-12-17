package com.purepaste.app.ui

import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.DocumentsContract
import android.util.LruCache
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.purepaste.app.R
import com.purepaste.app.clipboard.SourceIconFiles
import com.purepaste.app.platform.PurePastePreferences
import com.purepaste.app.platform.SafFileHelper
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.sync.CardSyncAction
import com.purepaste.app.sync.CardSyncStatus
import com.purepaste.app.sync.LiveTransferState
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import org.json.JSONArray
import java.io.File
import java.net.URI
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.pow
import kotlin.math.sin

private val cardImageCache = object : LruCache<String, ImageBitmap>(64) {}

@Composable
fun rememberCachedBitmap(filePath: String?, refreshKey: Any = 0, sourceIcon: Boolean = false): ImageBitmap? {
    if (filePath.isNullOrBlank()) return null
    val cacheKey = if (sourceIcon) "icon|$filePath|$refreshKey" else "$filePath|$refreshKey"
    val initial = remember(cacheKey) { cardImageCache.get(cacheKey) }
    val state by produceState(initialValue = initial, key1 = cacheKey) {
        value = initial
        if (initial != null) return@produceState
        value = withContext(Dispatchers.IO) {
            val file = File(filePath)
            if (sourceIcon) {
                SourceIconFiles.awaitFile(file)
            } else if (!file.isFile) {
                return@withContext null
            }
            runCatching {
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(file.absolutePath, bounds)
                var sample = 1
                val limit = if (sourceIcon) SourceIconFiles.MAX_PIXELS else 640
                while (maxOf(bounds.outWidth / sample, bounds.outHeight / sample) > limit) sample *= 2
                val bitmap = BitmapFactory.decodeFile(file.absolutePath, BitmapFactory.Options().apply { inSampleSize = sample })
                    ?: return@runCatching null
                (if (sourceIcon) bitmap.fitSourceIcon() else bitmap).asImageBitmap()
            }.getOrNull()?.also { cardImageCache.put(cacheKey, it) }
        }
    }
    return state
}

/** 由父列表层统一采集并透传给所有卡片的稳定同步环境快照，避免每张卡片重复订阅 4 个全局 Flow。 */
@Immutable
data class SyncCardEnv(
    val onlinePeerCount: Int,
    val lanEnabled: Boolean,
    val hubConfigured: Boolean,
    val hubConnected: Boolean,
    val syncSensitive: Boolean,
)

@Composable
fun rememberSyncCardEnv(runtime: PurePasteRuntime): SyncCardEnv {
    val context = LocalContext.current
    val onlinePeerIds by runtime.onlinePeerIds.collectAsState()
    val hubConnected by runtime.hubConnected.collectAsState()
    val prefs = remember { PurePastePreferences.get(context) }
    val prefGen by prefs.generation.collectAsState()
    val lanEnabled = remember(prefGen) { prefs.boolean("sync_enabled", true) && prefs.boolean(PurePastePreferences.LAN_ENABLED, true) }
    val syncSensitive = remember(prefGen) { prefs.boolean(PurePastePreferences.SYNC_SENSITIVE, true) }
    val hubConfigured = remember(prefGen) { prefs.boolean("sync_enabled", true) && runtime.configuredHubUrl().isNotBlank() }
    return remember(onlinePeerIds.size, lanEnabled, hubConfigured, hubConnected, syncSensitive) {
        SyncCardEnv(
            onlinePeerCount = onlinePeerIds.size,
            lanEnabled = lanEnabled,
            hubConfigured = hubConfigured,
            hubConnected = hubConnected,
            syncSensitive = syncSensitive,
        )
    }
}

data class CardActionCallbacks(
    val onTap: (ClipboardListItem) -> Unit,
    val onLongPress: (ClipboardListItem) -> Unit,
    val onFavorite: (ClipboardListItem) -> Unit,
    val onCopy: (ClipboardListItem) -> Unit,
    val onSaveOrDownload: (ClipboardListItem) -> Unit,
    val onDelete: (ClipboardListItem) -> Unit,
    val onSyncChannel: (ClipboardListItem, String, CardSyncAction) -> Unit = { _, _, _ -> },
    val onCancelTransfer: (ClipboardListItem) -> Unit = {},
)

/** 正式全彩品牌徽标（1:1 使用 EcoPaste 原版透明底圆角图标，不二次裁切）。 */
@Composable
fun PurePasteBrandMark(
    size: Dp = 32.dp,
    modifier: Modifier = Modifier,
) {
    Image(
        painter = painterResource(R.drawable.ic_brand_logo),
        contentDescription = "PurePaste",
        contentScale = ContentScale.Fit,
        modifier = modifier.size(size),
    )
}

/**
 * 1:1 对齐 EcoPaste 移动版 ClipboardCard 与 OverlayItemRenderer：
 * 主页（compact = false, 16:9）与悬浮面板（compact = true, 118dp）共用同一套 Compose 组件。
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun SharedClipboardCard(
    item: ClipboardListItem,
    runtime: PurePasteRuntime,
    keyword: String,
    redactSecrets: Boolean,
    fileItemLimit: Int,
    callbacks: CardActionCallbacks,
    modifier: Modifier = Modifier,
    compact: Boolean = false,
    canDelete: Boolean = true,
    syncEnv: SyncCardEnv? = null,
) {
    val context = LocalContext.current
    val dark = isSystemInDarkTheme()
    var revealed by remember(item.id, redactSecrets) { mutableStateOf(false) }

    val headerColor = parseHexColor(item.accentEnd)
        ?: ClipboardCardAppearance.fallbackHeaderColor(item.kind, item.subKind)
    val cardBg = ClipboardCardAppearance.surface(dark)
    val swatchBorder = if (dark) Color.White.copy(alpha = 0.14f) else Color.Black.copy(alpha = 0.08f)

    // 来源应用图标（通过 v3 source_icon 可选 Blob 随卡同步至 app-icons/{hash}.png，全程 IO 线程解码）
    val iconPath = remember(item.iconHash) {
        item.iconHash?.takeIf(String::isNotBlank)?.let { File(context.filesDir, "app-icons/$it.png").absolutePath }
    }
    val appIconBitmap = rememberCachedBitmap(iconPath, sourceIcon = true)

    val thumbPath = remember(item.thumbnailFile, item.id) {
        item.thumbnailFile?.takeIf(String::isNotBlank)?.let { File(context.cacheDir, "thumbnails/$it").absolutePath }
    }
    // 直接消费 Room 列表查询已投影的 imageRelPath / primaryBlobLocalPath，零 N+1 数据库查询。
    val directLocalPath = remember(item.kind, item.imageRelPath, item.primaryBlobLocalPath) {
        when (item.kind) {
            "image" -> item.imageRelPath?.takeIf(String::isNotBlank)?.let { File(context.filesDir, it).absolutePath }
                ?: item.primaryBlobLocalPath?.takeIf { !it.startsWith("content://") }
            "files" -> item.primaryBlobLocalPath?.takeIf { !it.startsWith("content://") }
            else -> null
        }
    }
    val externalUriStr = item.primaryBlobLocalPath?.takeIf { item.localState == "external" && it.startsWith("content://") }
    val localResourceAvailable by produceState(
        initialValue = item.blobLocalAvailable || externalUriStr != null,
        key1 = item.kind,
        key2 = directLocalPath,
        key3 = externalUriStr,
    ) {
        value = when {
            item.kind != "files" -> item.blobLocalAvailable || externalUriStr != null
            externalUriStr != null -> withContext(Dispatchers.IO) {
                val uri = Uri.parse(externalUriStr)
                SafFileHelper.isExternalUriReadable(context, uri, DocumentsContract.isTreeUri(uri))
            }
            directLocalPath.isNullOrBlank() -> false
            else -> withContext(Dispatchers.IO) { File(directLocalPath).exists() }
        }
    }
    val thumbBitmap = rememberCachedBitmap(thumbPath, refreshKey = item.sourceRevision)
        ?: rememberCachedBitmap(directLocalPath?.takeIf { item.kind == "image" && item.remoteFileState == null }, refreshKey = item.sourceRevision)

    val fileNames = remember(item.filesJson, item.summary, item.kind) {
        if (item.kind == "files") parseFileSummaryNames(item.filesJson ?: item.summary) else emptyList()
    }
    val singleImagePath = remember(fileNames, directLocalPath, item.isRemoteBlobUnready) {
        val single = fileNames.singleOrNull()?.lowercase().orEmpty()
        val isImg = single.endsWith(".png") || single.endsWith(".jpg") || single.endsWith(".jpeg") || single.endsWith(".webp") || single.endsWith(".gif")
        if (isImg && !item.isRemoteBlobUnready) directLocalPath else null
    }
    val singleFileBmp = rememberCachedBitmap(singleImagePath, refreshKey = item.sourceRevision)

    val isRedacted = item.isSensitive && redactSecrets && !revealed
    val hasNote = !item.note.isNullOrBlank()
    val isVisualImageCard = !isRedacted && !hasNote && (item.kind == "image" || (item.kind == "files" && singleFileBmp != null))

    val isLocal = item.isLocalOrigin(runtime.deviceId)
    val originLabel = if (isLocal) "本机" else item.contentDeviceName.ifBlank { "对端设备" }
    val resolvedSyncEnv = syncEnv ?: rememberSyncCardEnv(runtime)
    val liveTransferState = remember(item.syncKey) { runtime.observeTransfer(item.syncKey) }.collectAsState(initial = null)
    val liveTransfer = liveTransferState.value

    val lanPres = remember(item, resolvedSyncEnv, liveTransfer) {
        item.lanPresentation(resolvedSyncEnv.onlinePeerCount, resolvedSyncEnv.lanEnabled, resolvedSyncEnv.syncSensitive, liveTransfer)
    }
    val cloudPres = remember(item, resolvedSyncEnv, liveTransfer) {
        item.cloudPresentation(resolvedSyncEnv.hubConfigured, resolvedSyncEnv.hubConnected, resolvedSyncEnv.syncSensitive, liveTransfer)
    }
    var copiedFeedback by remember(item.id) { mutableStateOf(false) }
    LaunchedEffect(copiedFeedback) {
        if (copiedFeedback) {
            delay(1000)
            copiedFeedback = false
        }
    }

    val interactionSource = remember { MutableInteractionSource() }
    val isPressed by interactionSource.collectIsPressedAsState()
    val pressScale by animateFloatAsState(
        targetValue = if (isPressed) 0.985f else 1f,
        animationSpec = tween(durationMillis = 100),
        label = "card_press_scale",
    )

    // 固定合理卡片高度（手机单列与原 16:9 约 206dp 视觉一致，平板多列避免宽屏按比例撑爆整屏）
    val sizeModifier = Modifier.fillMaxWidth().height(ClipboardCardAppearance.height(compact))

    Surface(
        modifier = modifier
            .then(sizeModifier)
            .graphicsLayer {
                scaleX = pressScale
                scaleY = pressScale
            }
            .clip(ClipboardCardAppearance.shape)
            .combinedClickable(
                interactionSource = interactionSource,
                indication = ripple(bounded = true),
                onClick = { callbacks.onTap(item) },
                onLongClick = { callbacks.onLongPress(item) },
            ),
        shape = ClipboardCardAppearance.shape,
        color = cardBg,
        shadowElevation = ClipboardCardAppearance.elevation(dark),
    ) {
        Column(modifier = Modifier.fillMaxSize()) {
            // 1. 顶部纯色横幅（36dp / 悬浮窗 32dp）
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(ClipboardCardAppearance.headerHeight(compact))
                    .background(headerColor)
                    .padding(start = if (compact) 12.dp else 14.dp, end = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                val headerTextStyle = LocalTextStyle.current.copy(
                    shadow = with(LocalDensity.current) {
                        Shadow(Color.Black.copy(alpha = 0.30f), Offset(0f, 0.5.dp.toPx()), 1.dp.toPx())
                    },
                )
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.Center) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            text = itemTypeLabel(item.kind, item.subKind),
                            style = headerTextStyle,
                            color = Color.White,
                            fontSize = if (compact) 11.5.sp else 12.sp,
                            fontWeight = FontWeight.Bold,
                            lineHeight = 13.sp,
                        )
                        if (item.isPinned) {
                            Icon(
                                LucideIcons.Pin,
                                contentDescription = "已置顶",
                                tint = Color.White.copy(alpha = 0.92f),
                                modifier = Modifier.size(12.dp).rotate(45f),
                            )
                        }
                        if (item.isFavorite) {
                            Icon(
                                LucideIcons.StarFilled,
                                contentDescription = "已收藏",
                                tint = Color(0xFFFCD34D),
                                modifier = Modifier.size(12.dp),
                            )
                        }
                    }
                    Text(
                        text = "${formatCardTime(item.updatedAt)} · $originLabel",
                        style = headerTextStyle,
                        color = Color.White.copy(alpha = 0.85f),
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Medium,
                        lineHeight = 11.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }

                val iconDim = ClipboardCardAppearance.iconSize(compact)
                if (appIconBitmap != null) {
                    Image(
                        bitmap = appIconBitmap,
                        contentDescription = item.sourceAppName ?: "来源应用",
                        modifier = Modifier.size(iconDim),
                        contentScale = ContentScale.Fit,
                        filterQuality = androidx.compose.ui.graphics.FilterQuality.Medium,
                    )
                } else {
                    Box(
                        modifier = Modifier
                            .size(iconDim)
                            .padding(iconDim * (3f / 32f))
                            .background(Color.White.copy(alpha = 0.22f), RoundedCornerShape(6.dp)),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = (item.sourceAppName?.firstOrNull() ?: itemTypeLabel(item.kind, item.subKind).first()).uppercase(),
                            color = Color.White,
                            fontSize = if (compact) 10.sp else 11.sp,
                            fontWeight = FontWeight.Bold,
                        )
                    }
                }
            }

            // 2. 下半区域（图片与单图文件全铺棋盘格背景；其他类型纯卡片底色）
            Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                if (isVisualImageCard) {
                    CheckerboardCanvas(cellSize = 8.dp, modifier = Modifier.matchParentSize())
                }

                Column(modifier = Modifier.fillMaxSize()) {
                    // 内容主体区域
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxWidth()
                            .padding(
                                horizontal = if (isVisualImageCard) 8.dp else if (compact) 11.dp else 13.dp,
                                vertical = if (isVisualImageCard) 4.dp else if (compact) 6.dp else 10.dp,
                            ),
                    ) {
                        when {
                            isRedacted -> {
                                Row(
                                    modifier = Modifier
                                        .fillMaxSize()
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(if (dark) Color.White.copy(alpha = 0.06f) else Color(0xFFF3F4F6))
                                        .clickable { revealed = true }
                                        .padding(horizontal = 12.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    Icon(LucideIcons.EyeOff, null, tint = Color(0xFFFF9500), modifier = Modifier.size(18.dp))
                                    Column(modifier = Modifier.weight(1f)) {
                                        Text("敏感内容已脱敏隐藏", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                                        Text("点击临时查看原文", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                            }

                            hasNote -> {
                                Column(
                                    modifier = Modifier.fillMaxSize(),
                                    verticalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    Row(
                                        verticalAlignment = Alignment.Top,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        modifier = Modifier.weight(1f, fill = false),
                                    ) {
                                        Icon(
                                            LucideIcons.NotebookPen,
                                            contentDescription = null,
                                            tint = Color(0xFF007AFF),
                                            modifier = Modifier.padding(top = 2.dp).size(15.dp),
                                        )
                                        Text(
                                            text = highlightedText(item.note.orEmpty(), keyword, dark),
                                            fontSize = if (compact) 13.sp else 14.sp,
                                            lineHeight = if (compact) 17.5.sp else 19.5.sp,
                                            fontWeight = FontWeight.Medium,
                                            color = MaterialTheme.colorScheme.onSurface,
                                            maxLines = if (compact) 2 else 4,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    if (!compact) {
                                        val originPreview = when (item.kind) {
                                            "files" -> fileNames.joinToString("、").ifBlank { item.summary.orEmpty() }
                                            "image" -> item.summary.orEmpty().ifBlank { "图片" }
                                            else -> item.summary.orEmpty().replace('\n', ' ')
                                        }
                                        if (originPreview.isNotBlank()) {
                                            Text(
                                                text = originPreview,
                                                fontSize = 11.5.sp,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.72f),
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                            )
                                        }
                                    }
                                }
                            }

                            item.kind == "image" -> {
                                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                    if (thumbBitmap != null) {
                                        Image(
                                            bitmap = thumbBitmap,
                                            contentDescription = item.summary ?: "图片",
                                            modifier = Modifier.fillMaxSize(),
                                            contentScale = ContentScale.Fit,
                                        )
                                    } else {
                                        Column(
                                            horizontalAlignment = Alignment.CenterHorizontally,
                                            verticalArrangement = Arrangement.spacedBy(4.dp),
                                        ) {
                                            Icon(LucideIcons.Image, null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(26.dp))
                                            val isLiveDownloading = liveTransfer != null &&
                                                liveTransfer.direction == "download" &&
                                                liveTransfer.state in setOf("running", "pending")
                                            Text(
                                                text = when {
                                                    isLiveDownloading -> "正在下载远端图片…"
                                                    item.remoteFileState == "failed" -> "图片下载失败 · 点击重试"
                                                    item.remoteFileState == "available" -> "远端图片 · 点击下载"
                                                    else -> item.summary ?: "图片"
                                                },
                                                fontSize = 11.5.sp,
                                                color = if (item.remoteFileState == "failed" && !isLiveDownloading) Color(0xFFFF4D4F) else MaterialTheme.colorScheme.onSurfaceVariant,
                                            )
                                        }
                                    }
                                    if (liveTransfer != null && liveTransfer.state in setOf("running", "pending")) {
                                        ActiveTransferOverlayPill(
                                            transfer = liveTransfer,
                                            onCancel = { callbacks.onCancelTransfer(item) },
                                            modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 2.dp),
                                        )
                                    }
                                }
                            }

                            item.kind == "files" -> {
                                if (singleFileBmp != null) {
                                    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                                        Image(
                                            bitmap = singleFileBmp,
                                            contentDescription = fileNames.firstOrNull(),
                                            modifier = Modifier.fillMaxSize(),
                                            contentScale = ContentScale.Fit,
                                        )
                                        if (liveTransfer != null && liveTransfer.state in setOf("running", "pending")) {
                                            ActiveTransferOverlayPill(
                                                transfer = liveTransfer,
                                                onCancel = { callbacks.onCancelTransfer(item) },
                                                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 2.dp),
                                            )
                                        }
                                    }
                                } else {
                                    val limit = if (compact) 2 else fileItemLimit.coerceIn(1, 5)
                                    val shown = fileNames.take(limit)
                                    val isPreparing = item.prepState == "pending_content"
                                    val isLocalRelayCleared = item.syncOrigin == "local" && item.localState == "metadata"
                                    val missingLocal = !item.isRemoteBlobUnready && !isPreparing && !isLocalRelayCleared && !localResourceAvailable && fileNames.isNotEmpty()
                                    Column(
                                        modifier = Modifier.fillMaxSize(),
                                        verticalArrangement = Arrangement.spacedBy(if (compact) 3.dp else 4.dp),
                                    ) {
                                        shown.forEach { fileName ->
                                            Row(
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.spacedBy(7.dp),
                                            ) {
                                                Icon(
                                                    imageVector = fileIconForName(fileName),
                                                    contentDescription = null,
                                                    tint = if (missingLocal) MaterialTheme.colorScheme.onSurfaceVariant else Color(0xFF007AFF),
                                                    modifier = Modifier.size(15.dp),
                                                )
                                                Text(
                                                    text = highlightedText(fileName, keyword, dark),
                                                    fontSize = if (compact) 12.5.sp else 13.sp,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                    textDecoration = if (missingLocal) TextDecoration.LineThrough else TextDecoration.None,
                                                    color = if (missingLocal) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
                                                )
                                            }
                                        }
                                        if (fileNames.size > shown.size) {
                                            Text(
                                                text = "等共 ${fileNames.size} 个文件",
                                                fontSize = 11.sp,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                            )
                                        }
                                        Spacer(Modifier.weight(1f, fill = true))
                                        when {
                                            isPreparing -> {
                                                Surface(
                                                    shape = RoundedCornerShape(8.dp),
                                                    color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.12f),
                                                ) {
                                                    Text(
                                                        text = "正在准备文件…",
                                                        fontSize = 11.sp,
                                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                                                    )
                                                }
                                            }
                                            liveTransfer != null && liveTransfer.state in setOf("running", "pending") -> {
                                                InlineTransferProgressRow(transfer = liveTransfer, onCancel = { callbacks.onCancelTransfer(item) })
                                            }
                                            item.isRemoteBlobUnready -> {
                                                RemoteFileStateChip(item.remoteFileState ?: "available", liveTransfer?.lastError) {
                                                    callbacks.onSaveOrDownload(item)
                                                }
                                            }
                                            liveTransfer != null && liveTransfer.state == "failed" -> {
                                                RemoteFileStateChip("failed", liveTransfer.lastError) {
                                                    val retryAction = if (liveTransfer.direction == "download") CardSyncAction.DOWNLOAD else CardSyncAction.UPLOAD
                                                    callbacks.onSyncChannel(item, liveTransfer.sourceKind, retryAction)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            item.subKind == "color" -> {
                                val raw = item.summary.orEmpty().trim()
                                val cssSpec = remember(raw) { parseCssBrush(raw) }
                                Column(
                                    modifier = Modifier.fillMaxSize(),
                                    verticalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .weight(1f)
                                            .clip(RoundedCornerShape(10.dp))
                                            .border(0.8.dp, swatchBorder, RoundedCornerShape(10.dp)),
                                    ) {
                                        CheckerboardCanvas(cellSize = 6.dp, modifier = Modifier.fillMaxSize())
                                        CssBrushFillCanvas(spec = cssSpec, modifier = Modifier.fillMaxSize())
                                    }
                                    Text(
                                        text = highlightedText(raw, keyword, dark),
                                        fontFamily = FontFamily.Monospace,
                                        fontSize = 12.sp,
                                        fontWeight = FontWeight.SemiBold,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        color = MaterialTheme.colorScheme.onSurface,
                                    )
                                }
                            }

                            else -> {
                                Text(
                                    text = highlightedText(item.summary.orEmpty().ifBlank { "空内容" }, keyword, dark),
                                    fontSize = if (compact) 13.sp else 14.sp,
                                    lineHeight = if (compact) 17.5.sp else 19.5.sp,
                                    maxLines = if (compact) 2 else 5,
                                    overflow = TextOverflow.Ellipsis,
                                    color = MaterialTheme.colorScheme.onSurface,
                                )
                            }
                        }
                    }

                    // 3. 底部元信息 + 复制次数 + 6 态同步状态 + 右侧操作区
                    val metaText = cardMetaText(item)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(ClipboardCardAppearance.footerHeight(compact))
                            .then(
                                if (isVisualImageCard) Modifier.background(cardBg.copy(alpha = 0.78f)) else Modifier,
                            )
                            .padding(start = 12.dp, end = if (compact) 10.dp else 6.dp, bottom = 3.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        if (metaText != null) {
                            Text(
                                text = "$metaText ·",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Medium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.80f),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Spacer(Modifier.width(4.dp))
                        }
                        Icon(
                            LucideIcons.Copy,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.68f),
                            modifier = Modifier.size(12.dp),
                        )
                        Spacer(Modifier.width(3.dp))
                        Text(
                            text = "${item.useCount} ·",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Medium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.80f),
                        )
                        Spacer(Modifier.width(4.dp))
                        SyncStatusIconsInline(
                            lanState = lanPres.status,
                            lanAction = lanPres.action,
                            lanTooltip = lanPres.tooltip,
                            cloudState = cloudPres.status,
                            cloudAction = cloudPres.action,
                            cloudTooltip = cloudPres.tooltip,
                            onLanClick = { callbacks.onSyncChannel(item, "lan", lanPres.action) },
                            onCloudClick = { callbacks.onSyncChannel(item, "hub", cloudPres.action) },
                        )
                        Spacer(Modifier.weight(1f))

                        if (compact) {
                            Text(
                                text = "点击粘贴",
                                fontSize = 10.5.sp,
                                fontWeight = FontWeight.Medium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.72f),
                            )
                        } else {
                            Row(horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.CenterVertically) {
                                CompactRoundButton(
                                    icon = if (item.isFavorite) LucideIcons.StarFilled else LucideIcons.Star,
                                    tint = if (item.isFavorite) Color(0xFFF59E0B) else MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.78f),
                                    contentDescription = "收藏",
                                    onClick = { callbacks.onFavorite(item) },
                                )
                                if (item.kind != "files") {
                                    CompactRoundButton(
                                        icon = if (copiedFeedback) LucideIcons.CircleCheck else LucideIcons.Copy,
                                        tint = if (copiedFeedback) Color(0xFF22C55E) else MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.78f),
                                        contentDescription = "复制",
                                        onClick = {
                                            copiedFeedback = true
                                            callbacks.onCopy(item)
                                        },
                                    )
                                }
                                if (item.kind == "image" || item.kind == "files") {
                                    CompactRoundButton(
                                        icon = LucideIcons.Download,
                                        tint = if (item.isRemoteBlobUnready) Color(0xFF007AFF) else MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.78f),
                                        contentDescription = "另存或下载",
                                        onClick = { callbacks.onSaveOrDownload(item) },
                                    )
                                }
                                CompactRoundButton(
                                    icon = LucideIcons.Trash2,
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = if (canDelete) 0.78f else 0.30f),
                                    contentDescription = "删除",
                                    onClick = { callbacks.onDelete(item) },
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun SleekTransferBar(
    progress: Float,
    modifier: Modifier = Modifier,
    height: androidx.compose.ui.unit.Dp = 3.5.dp,
    onDark: Boolean = false,
) {
    val target = progress.coerceIn(0f, 1f)
    val animated by animateFloatAsState(
        targetValue = target,
        animationSpec = tween(durationMillis = 220),
        label = "transfer_progress",
    )
    val trackColor = if (onDark) Color.White.copy(alpha = 0.22f) else Color(0xFF0A84FF).copy(alpha = 0.14f)
    val fillBrush = remember(onDark) {
        Brush.horizontalGradient(
            if (onDark) listOf(Color(0xFF38BDF8), Color(0xFF60A5FA))
            else listOf(Color(0xFF0A84FF), Color(0xFF38BDF8)),
        )
    }
    Box(
        modifier = modifier
            .height(height)
            .clip(CircleShape)
            .background(trackColor),
    ) {
        if (animated > 0f) {
            Box(
                modifier = Modifier
                    .fillMaxHeight()
                    .fillMaxWidth(animated.coerceAtLeast(0.02f))
                    .clip(CircleShape)
                    .background(fillBrush),
            )
        }
    }
}

@Composable
private fun InlineTransferProgressRow(transfer: LiveTransferState, onCancel: () -> Unit) {
    TransferProgressContent(
        transfer = transfer,
        onDark = false,
        onCancel = onCancel,
        modifier = Modifier.fillMaxWidth().padding(top = 2.dp),
    )
}

@Composable
private fun ActiveTransferOverlayPill(transfer: LiveTransferState, onCancel: () -> Unit, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier.fillMaxWidth().padding(horizontal = 6.dp),
        shape = RoundedCornerShape(8.dp),
        color = Color.Black.copy(alpha = 0.64f),
    ) {
        TransferProgressContent(
            transfer = transfer,
            onDark = true,
            onCancel = onCancel,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 5.dp),
        )
    }
}

@Composable
private fun TransferProgressContent(
    transfer: LiveTransferState,
    onDark: Boolean,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val route = if (transfer.sourceKind == "lan") "局域网" else "云端"
    val action = when {
        transfer.direction == "download" -> "下载"
        transfer.sourceKind == "lan" -> "发送"
        else -> "上传"
    }
    val pct = (transfer.progress * 100).toInt().coerceIn(0, 100)
    val speed = transfer.formattedSpeed()
    val rightText = if (speed != null) "$pct% · $speed" else "$pct%"
    val canCancel = !transfer.transferId.startsWith("lan-serve:")
    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy(if (onDark) 3.5.dp else 4.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Icon(
                imageVector = if (transfer.direction == "upload") LucideIcons.ArrowUp else LucideIcons.ArrowDown,
                contentDescription = null,
                tint = if (onDark) Color(0xFF38BDF8) else Color(0xFF0A84FF),
                modifier = Modifier.size(if (onDark) 10.dp else 11.dp),
            )
            Text(
                text = "$route$action",
                fontSize = if (onDark) 10.sp else 10.5.sp,
                fontWeight = FontWeight.Medium,
                color = if (onDark) Color.White.copy(alpha = 0.9f) else MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
            )
            Spacer(Modifier.weight(1f))
            Text(
                text = rightText,
                fontSize = if (onDark) 10.sp else 10.5.sp,
                fontWeight = if (onDark) FontWeight.SemiBold else FontWeight.Medium,
                color = if (onDark) Color.White else Color(0xFF0A84FF),
                style = LocalTextStyle.current.copy(fontFeatureSettings = "tnum"),
                maxLines = 1,
            )
            if (canCancel) {
                Box(
                    modifier = Modifier
                        .size(if (onDark) 24.dp else 28.dp)
                        .clip(CircleShape)
                        .clickable(onClick = onCancel),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        LucideIcons.X,
                        contentDescription = "取消传输",
                        tint = if (onDark) Color.White.copy(alpha = 0.9f) else MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.size(14.dp),
                    )
                }
            }
        }
        SleekTransferBar(
            progress = transfer.progress,
            modifier = Modifier.fillMaxWidth(),
            height = if (onDark) 3.dp else 3.5.dp,
            onDark = onDark,
        )
    }
}

@Composable
private fun CompactRoundButton(
    icon: ImageVector,
    tint: Color,
    contentDescription: String,
    onClick: () -> Unit,
) {
    Box(
        modifier = Modifier
            .size(26.dp)
            .clip(CircleShape)
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, contentDescription = contentDescription, tint = tint, modifier = Modifier.size(14.dp))
    }
}

@Composable
private fun SyncStatusIconsInline(
    lanState: CardSyncStatus,
    lanAction: CardSyncAction,
    lanTooltip: String,
    cloudState: CardSyncStatus,
    cloudAction: CardSyncAction,
    cloudTooltip: String,
    onLanClick: () -> Unit,
    onCloudClick: () -> Unit,
) {
    val isPulsing = lanState == CardSyncStatus.SYNCING || cloudState == CardSyncStatus.SYNCING
    val pulseAlpha = if (isPulsing) {
        val pulseTransition = rememberInfiniteTransition(label = "sync_pulse")
        pulseTransition.animateFloat(
            initialValue = 1f,
            targetValue = 0.35f,
            animationSpec = infiniteRepeatable(tween(750, easing = LinearEasing), RepeatMode.Reverse),
            label = "sync_alpha",
        ).value
    } else {
        1f
    }

    fun tintFor(state: CardSyncStatus): Color = when (state) {
        CardSyncStatus.COMPLETE -> Color(0xFF52C41A)
        CardSyncStatus.METADATA, CardSyncStatus.SYNCING -> Color(0xFF1677FF)
        CardSyncStatus.QUEUED -> Color(0xFF64748B)
        CardSyncStatus.ERROR -> Color(0xFFFF4D4F)
        CardSyncStatus.IDLE -> Color(0xFF94A3B8).copy(alpha = 0.55f)
    }

    Row(horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(
            modifier = Modifier
                .size(20.dp)
                .clip(RoundedCornerShape(6.dp))
                .clickable(enabled = lanAction != CardSyncAction.NONE, onClick = onLanClick),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = LucideIcons.Wifi,
                contentDescription = lanTooltip,
                tint = tintFor(lanState),
                modifier = Modifier
                    .size(14.dp)
                    .alpha(if (lanState == CardSyncStatus.SYNCING) pulseAlpha else 1f),
            )
        }
        Box(
            modifier = Modifier
                .size(20.dp)
                .clip(RoundedCornerShape(6.dp))
                .clickable(enabled = cloudAction != CardSyncAction.NONE, onClick = onCloudClick),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = LucideIcons.Cloud,
                contentDescription = cloudTooltip,
                tint = tintFor(cloudState),
                modifier = Modifier
                    .size(14.dp)
                    .alpha(if (cloudState == CardSyncStatus.SYNCING) pulseAlpha else 1f),
            )
        }
    }
}

@Composable
fun CheckerboardCanvas(modifier: Modifier = Modifier, cellSize: Dp = 8.dp) {
    val dark = isSystemInDarkTheme()
    val a = if (dark) Color(0xFF2B2E35) else Color(0xFFF4F4F5)
    val b = if (dark) Color(0xFF202228) else Color.White
    Canvas(modifier = modifier) {
        val cell = cellSize.toPx().coerceAtLeast(2f)
        var y = 0f
        var row = 0
        while (y < size.height) {
            var x = 0f
            var col = 0
            while (x < size.width) {
                drawRect(
                    color = if ((row + col) % 2 == 0) a else b,
                    topLeft = Offset(x, y),
                    size = Size(cell, cell),
                )
                x += cell
                col++
            }
            y += cell
            row++
        }
    }
}

@Composable
private fun CssBrushFillCanvas(spec: CssBrush?, modifier: Modifier = Modifier) {
    Canvas(modifier = modifier) {
        when (spec) {
            is CssBrush.Solid -> drawRect(color = spec.color)
            is CssBrush.Linear -> {
                val rad = (spec.angleDeg - 90f) * PI.toFloat() / 180f
                val cx = size.width / 2f
                val cy = size.height / 2f
                val halfLen = (abs(size.width * cos(rad)) + abs(size.height * sin(rad))) / 2f
                val dx = cos(rad) * halfLen
                val dy = sin(rad) * halfLen
                drawRect(
                    brush = Brush.linearGradient(
                        colors = spec.colors,
                        start = Offset(cx - dx, cy - dy),
                        end = Offset(cx + dx, cy + dy),
                    ),
                )
            }
            is CssBrush.Radial -> drawRect(brush = Brush.radialGradient(colors = spec.colors))
            is CssBrush.Sweep -> drawRect(brush = Brush.sweepGradient(colors = spec.colors))
            null -> drawRect(color = Color(0xFF007AFF))
        }
    }
}

@Composable
private fun RemoteFileStateChip(state: String, errorCode: String? = null, onClick: () -> Unit) {
    val (label, color) = when (state) {
        "failed" -> {
            val reason = errorCode?.takeIf(String::isNotBlank)?.let { "（${humanTransferError(it)}）" }.orEmpty()
            "传输失败$reason · 点击重试" to Color(0xFFFF4D4F)
        }
        else -> "远端文件 · 点击下载到本地" to Color(0xFF007AFF)
    }
    Surface(
        shape = RoundedCornerShape(8.dp),
        color = color.copy(alpha = 0.12f),
        modifier = Modifier.clickable(onClick = onClick),
    ) {
        Text(
            text = label,
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            color = color,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
        )
    }
}

fun fileIconForName(fileName: String): ImageVector {
    val low = fileName.lowercase()
    return when {
        low.endsWith(".apk") -> LucideIcons.Smartphone
        low.endsWith(".pdf") -> LucideIcons.FileText
        low.endsWith(".zip") || low.endsWith(".rar") || low.endsWith(".7z") || low.endsWith(".tar") || low.endsWith(".gz") -> LucideIcons.FolderArchive
        low.endsWith(".png") || low.endsWith(".jpg") || low.endsWith(".jpeg") || low.endsWith(".webp") || low.endsWith(".gif") -> LucideIcons.Image
        low.endsWith(".mp4") || low.endsWith(".mov") || low.endsWith(".mkv") || low.endsWith(".webm") -> LucideIcons.Film
        low.endsWith(".mp3") || low.endsWith(".wav") || low.endsWith(".flac") || low.endsWith(".m4a") -> LucideIcons.Music
        else -> LucideIcons.File
    }
}

fun humanTransferError(code: String?): String = when {
    code.isNullOrBlank() -> "网络异常"
    code == "cancelled_by_user" -> "已手动取消"
    code.contains("timeout", ignoreCase = true) -> "连接超时"
    code.contains("quota", ignoreCase = true) -> "存储配额不足"
    code.contains("route", ignoreCase = true) -> "未找到可用路由"
    code.contains("key", ignoreCase = true) -> "同步密钥未就绪"
    code.contains("401") || code.contains("403") -> "鉴权失败"
    code.contains("404") -> "远端文件已过期"
    else -> code.take(36)
}

fun itemTypeLabel(kind: String, subKind: String?): String = when {
    subKind == "html" || subKind == "rtf" -> "富文本"
    subKind == "url" -> "链接"
    subKind == "email" -> "邮箱"
    subKind == "color" -> "颜色"
    subKind == "path" -> "路径"
    kind == "image" -> "图片"
    kind == "files" -> "文件"
    else -> "文本"
}

fun cardMetaText(item: ClipboardListItem): String? {
    if (item.subKind == "color") return null
    val size = item.sizeBytes?.takeIf { it > 0 }?.let(::formatBytesCompact)
    return when {
        item.subKind == "url" -> parseUrlHost(item.summary.orEmpty()) ?: "网页"
        item.kind == "image" -> {
            if (item.width != null && item.height != null) "${item.width} × ${item.height}" else "图片"
        }
        item.kind == "files" -> {
            val names = parseFileSummaryNames(item.filesJson ?: item.summary)
            val count = names.size.coerceAtLeast(1)
            when {
                count == 1 && size != null -> size
                size != null -> "$count 项 · $size"
                else -> "$count 项"
            }
        }
        else -> "${item.textCharCount ?: item.summary?.length ?: 0} 字"
    }
}

fun parseUrlHost(raw: String): String? = runCatching {
    val trimmed = raw.trim()
    val norm = if (trimmed.startsWith("http://", true) || trimmed.startsWith("https://", true)) trimmed else "https://$trimmed"
    URI(norm).host?.removePrefix("www.")?.takeIf(String::isNotBlank)
}.getOrNull()

sealed interface CssBrush {
    data class Solid(val color: Color) : CssBrush
    data class Linear(val colors: List<Color>, val angleDeg: Float) : CssBrush
    data class Radial(val colors: List<Color>) : CssBrush
    data class Sweep(val colors: List<Color>) : CssBrush
}

fun parseCssBrush(raw: String): CssBrush? {
    val s = raw.trim()
    val low = s.lowercase()
    if (low.startsWith("linear-gradient(") || low.startsWith("repeating-linear-gradient(")) {
        val inner = s.substringAfter('(').substringBeforeLast(')')
        val parts = splitTopLevelArgs(inner)
        if (parts.isNotEmpty()) {
            val colors = parts.mapNotNull { part ->
                val token = part.trim()
                val base = token.substringBefore(' ').trim()
                parseAnyCssColor(base) ?: parseAnyCssColor(token)
            }
            if (colors.size >= 2) {
                val first = parts.first().trim().lowercase()
                val angle = when {
                    first.endsWith("deg") -> first.removeSuffix("deg").toFloatOrNull() ?: 180f
                    first == "to top" -> 0f
                    first == "to right" -> 90f
                    first == "to bottom" -> 180f
                    first == "to left" -> 270f
                    first == "to top right" || first == "to right top" -> 45f
                    first == "to bottom right" || first == "to right bottom" -> 135f
                    first == "to bottom left" || first == "to left bottom" -> 225f
                    first == "to top left" || first == "to left top" -> 315f
                    else -> 180f
                }
                return CssBrush.Linear(colors = colors, angleDeg = angle)
            }
        }
    }
    if (low.startsWith("radial-gradient(") || low.startsWith("repeating-radial-gradient(")) {
        val inner = s.substringAfter('(').substringBeforeLast(')')
        val parts = splitTopLevelArgs(inner)
        val colors = parts.mapNotNull { part ->
            val token = part.trim()
            parseAnyCssColor(token.substringBefore(' ').trim()) ?: parseAnyCssColor(token)
        }
        if (colors.size >= 2) return CssBrush.Radial(colors = colors)
    }
    if (low.startsWith("conic-gradient(") || low.startsWith("repeating-conic-gradient(")) {
        val inner = s.substringAfter('(').substringBeforeLast(')')
        val parts = splitTopLevelArgs(inner)
        val colors = parts.mapNotNull { part ->
            val token = part.trim()
            parseAnyCssColor(token.substringBefore(' ').trim()) ?: parseAnyCssColor(token)
        }
        if (colors.size >= 2) return CssBrush.Sweep(colors = colors)
    }
    return parseAnyCssColor(s)?.let { CssBrush.Solid(it) }
}

private fun splitTopLevelArgs(input: String): List<String> {
    val result = mutableListOf<String>()
    var depth = 0
    var start = 0
    input.forEachIndexed { idx, ch ->
        when (ch) {
            '(' -> depth++
            ')' -> if (depth > 0) depth--
            ',' -> if (depth == 0) {
                result += input.substring(start, idx).trim()
                start = idx + 1
            }
        }
    }
    if (start <= input.length) result += input.substring(start).trim()
    return result.filter(String::isNotEmpty)
}

fun parseAnyCssColor(raw: String): Color? {
    val s = raw.trim()
    parseHexColor(s)?.let { return it }
    val low = s.lowercase()
    val open = low.indexOf('(')
    if (open <= 0 || !low.endsWith(")")) return null
    val fn = low.substring(0, open).trim()
    val inner = s.substring(open + 1, s.length - 1).trim()
    val alphaParts = inner.split('/').map(String::trim)
    val base = alphaParts[0].split(Regex("[,\\s]+")).filter(String::isNotEmpty)
    val explicitAlpha = alphaParts.getOrNull(1)?.let { a ->
        if (a.endsWith("%")) (a.removeSuffix("%").toFloatOrNull()?.div(100f)) else a.toFloatOrNull()
    }
    return when (fn) {
        "rgb", "rgba" -> if (base.size >= 3) {
            fun ch(v: String) = if (v.endsWith("%")) ((v.removeSuffix("%").toFloatOrNull() ?: 0f) / 100f).coerceIn(0f, 1f) else ((v.toFloatOrNull() ?: 0f) / 255f).coerceIn(0f, 1f)
            val a = explicitAlpha ?: base.getOrNull(3)?.let { v -> if (v.endsWith("%")) v.removeSuffix("%").toFloatOrNull()?.div(100f) else v.toFloatOrNull() } ?: 1f
            Color(ch(base[0]), ch(base[1]), ch(base[2]), a.coerceIn(0f, 1f))
        } else null
        "hsl", "hsla" -> if (base.size >= 3) {
            val h = (((base[0].removeSuffix("deg").toFloatOrNull() ?: 0f) % 360f) + 360f) % 360f
            val sat = (base[1].removeSuffix("%").toFloatOrNull() ?: 0f).coerceIn(0f, 100f) / 100f
            val l = (base[2].removeSuffix("%").toFloatOrNull() ?: 0f).coerceIn(0f, 100f) / 100f
            val a = explicitAlpha ?: base.getOrNull(3)?.toFloatOrNull() ?: 1f
            val c = (1f - abs(2f * l - 1f)) * sat
            val x = c * (1f - abs((h / 60f) % 2f - 1f))
            val m = l - c / 2f
            val (r1, g1, b1) = when {
                h < 60 -> Triple(c, x, 0f)
                h < 120 -> Triple(x, c, 0f)
                h < 180 -> Triple(0f, c, x)
                h < 240 -> Triple(0f, x, c)
                h < 300 -> Triple(x, 0f, c)
                else -> Triple(c, 0f, x)
            }
            Color((r1 + m).coerceIn(0f, 1f), (g1 + m).coerceIn(0f, 1f), (b1 + m).coerceIn(0f, 1f), a.coerceIn(0f, 1f))
        } else null
        "hwb" -> if (base.size >= 3) {
            val h = (((base[0].removeSuffix("deg").toFloatOrNull() ?: 0f) % 360f) + 360f) % 360f
            var w = (base[1].removeSuffix("%").toFloatOrNull() ?: 0f).coerceIn(0f, 100f) / 100f
            var b = (base[2].removeSuffix("%").toFloatOrNull() ?: 0f).coerceIn(0f, 100f) / 100f
            val a = (explicitAlpha ?: 1f).coerceIn(0f, 1f)
            val sum = w + b
            if (sum >= 1f) {
                val gray = w / sum
                Color(gray, gray, gray, a)
            } else {
                val x = 1f - abs((h / 60f) % 2f - 1f)
                val (r0, g0, b0) = when {
                    h < 60 -> Triple(1f, x, 0f)
                    h < 120 -> Triple(x, 1f, 0f)
                    h < 180 -> Triple(0f, 1f, x)
                    h < 240 -> Triple(0f, x, 1f)
                    h < 300 -> Triple(x, 0f, 1f)
                    else -> Triple(1f, 0f, x)
                }
                val scale = 1f - w - b
                Color((r0 * scale + w).coerceIn(0f, 1f), (g0 * scale + w).coerceIn(0f, 1f), (b0 * scale + w).coerceIn(0f, 1f), a)
            }
        } else null
        "oklch" -> if (base.size >= 3) {
            val l = if (base[0].endsWith("%")) (base[0].removeSuffix("%").toFloatOrNull() ?: 0f) / 100f else (base[0].toFloatOrNull() ?: 0f)
            val c = base[1].toFloatOrNull() ?: 0f
            val hDeg = base[2].removeSuffix("deg").toFloatOrNull() ?: 0f
            val hRad = hDeg * PI.toFloat() / 180f
            oklabToColor(l, c * cos(hRad), c * sin(hRad), (explicitAlpha ?: 1f).coerceIn(0f, 1f))
        } else null
        "oklab" -> if (base.size >= 3) {
            val l = if (base[0].endsWith("%")) (base[0].removeSuffix("%").toFloatOrNull() ?: 0f) / 100f else (base[0].toFloatOrNull() ?: 0f)
            oklabToColor(l, base[1].toFloatOrNull() ?: 0f, base[2].toFloatOrNull() ?: 0f, (explicitAlpha ?: 1f).coerceIn(0f, 1f))
        } else null
        else -> null
    }
}

private fun oklabToColor(l: Float, a: Float, b: Float, alpha: Float): Color {
    val l_ = l + 0.39633778f * a + 0.21580376f * b
    val m_ = l - 0.105561346f * a - 0.06385417f * b
    val s_ = l - 0.08948418f * a - 1.2914855f * b
    val ll = l_ * l_ * l_; val mm = m_ * m_ * m_; val ss = s_ * s_ * s_
    fun srgb(lin: Float): Float {
        val x = lin.coerceIn(0f, 1f)
        return if (x <= 0.0031308f) 12.92f * x else 1.055f * x.pow(1f / 2.4f) - 0.055f
    }
    return Color(
        srgb(+4.0767417f * ll - 3.3077116f * mm + 0.23096994f * ss),
        srgb(-1.268438f * ll + 2.6097574f * mm - 0.34131938f * ss),
        srgb(-0.0041960863f * ll - 0.7034186f * mm + 1.7076147f * ss),
        alpha,
    )
}

fun formatBytesCompact(bytes: Long): String = when {
    bytes >= 1024L * 1024 * 1024 -> String.format("%.2f GB", bytes / (1024.0 * 1024 * 1024))
    bytes >= 1024L * 1024 -> String.format("%.1f MB", bytes / (1024.0 * 1024))
    bytes >= 1024L -> String.format("%.1f KB", bytes / 1024.0)
    else -> "$bytes B"
}

private val todayFormatter = DateTimeFormatter.ofPattern("HH:mm")
private val yearFormatter = DateTimeFormatter.ofPattern("MM-dd HH:mm")
private val fullFormatter = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm")

fun formatCardTime(iso: String): String = runCatching {
    val zoned = Instant.parse(iso).atZone(ZoneId.systemDefault())
    val today = LocalDate.now()
    when {
        zoned.toLocalDate() == today -> zoned.format(todayFormatter)
        zoned.year == today.year -> zoned.format(yearFormatter)
        else -> zoned.format(fullFormatter)
    }
}.getOrDefault(iso.take(16))

fun parseFileSummaryNames(summary: String?): List<String> {
    val raw = summary?.trim().orEmpty()
    if (raw.isEmpty()) return listOf("文件")
    if (raw.startsWith("[")) {
        runCatching {
            val arr = JSONArray(raw)
            return List(arr.length()) { arr.optString(it) }.filter(String::isNotBlank)
        }
    }
    return listOf(raw)
}

fun parseHexColor(raw: String?): Color? {
    val text = raw?.trim().orEmpty()
    if (!text.startsWith("#")) return null
    val hex = text.drop(1)
    return runCatching {
        val argb = when (hex.length) {
            3 -> {
                val r = hex[0].toString().repeat(2)
                val g = hex[1].toString().repeat(2)
                val b = hex[2].toString().repeat(2)
                "FF$r$g$b".toLong(16)
            }
            4 -> {
                val r = hex[0].toString().repeat(2)
                val g = hex[1].toString().repeat(2)
                val b = hex[2].toString().repeat(2)
                val a = hex[3].toString().repeat(2)
                "$a$r$g$b".toLong(16)
            }
            6 -> "FF$hex".toLong(16)
            8 -> (hex.substring(6, 8) + hex.substring(0, 6)).toLong(16)
            else -> return null
        }
        Color(argb.toInt())
    }.getOrNull()
}

fun highlightedText(text: String, keyword: String, dark: Boolean) = buildAnnotatedString {
    val query = keyword.trim()
    if (query.isEmpty()) {
        append(text)
        return@buildAnnotatedString
    }
    val lowerText = text.lowercase()
    val lowerQuery = query.lowercase()
    var cursor = 0
    while (cursor < text.length) {
        val idx = lowerText.indexOf(lowerQuery, cursor)
        if (idx < 0) {
            append(text.substring(cursor))
            break
        }
        if (idx > cursor) append(text.substring(cursor, idx))
        withStyle(
            SpanStyle(
                background = if (dark) Color(0xFF8A6D00) else Color(0xFFFFE58F),
                fontWeight = FontWeight.SemiBold,
            ),
        ) {
            append(text.substring(idx, idx + query.length))
        }
        cursor = idx + query.length
    }
}
