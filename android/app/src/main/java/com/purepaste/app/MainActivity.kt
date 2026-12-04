package com.purepaste.app

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.os.Bundle
import android.os.PersistableBundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.lifecycleScope
import com.purepaste.app.crypto.SyncCrypto
import com.purepaste.app.data.ClipboardItemEntity
import com.purepaste.app.data.PurePasteDatabase
import kotlinx.coroutines.launch
import java.util.UUID

/**
 * PurePaste Android 15+ 主入口：
 * 主页与悬浮窗共用同一套 ClipboardCard Compose 组件，支持第 1 层 ClipDescription.extras 私有 Marker 防回环。
 */
class MainActivity : ComponentActivity() {
    companion object {
        const val ORIGIN_EXTRA_KEY = "com.purepaste.origin"
    }

    private lateinit var db: PurePasteDatabase
    private lateinit var clipboardManager: ClipboardManager
    private val deviceId: String by lazy {
        val prefs = getSharedPreferences("purepaste_meta", MODE_PRIVATE)
        prefs.getString("device_id", null) ?: UUID.randomUUID().toString().also {
            prefs.edit().putString("device_id", it).apply()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        db = PurePasteDatabase.get(this)
        clipboardManager = getSystemService(ClipboardManager::class.java)

        handleShareIntent(intent)

        setContent {
            MaterialTheme(colorScheme = dynamicDarkOrLightColorScheme()) {
                PurePasteHomeScreen(
                    db = db,
                    deviceId = deviceId,
                    onCopyItem = { item -> writeToClipboardWithMarker(item) }
                )
            }
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) captureCurrentClipboard()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleShareIntent(intent)
    }

    private fun handleShareIntent(intent: Intent?) {
        if (intent?.action == Intent.ACTION_SEND && intent.type?.startsWith("text/") == true) {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf { it.isNotBlank() } ?: return
            saveTextItem(text)
        }
    }

    private fun captureCurrentClipboard() {
        val clip = clipboardManager.primaryClip ?: return
        // 第 1 层防回环：命中私有 extras Marker 直接 0ms 跳过
        if (clip.description.extras?.getString(ORIGIN_EXTRA_KEY) != null) return
        val isSensitive = clip.description.extras?.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false) == true
        if (isSensitive) return
        if (clip.itemCount > 0) {
            val text = clip.getItemAt(0).coerceToText(this)?.toString()?.takeIf { it.isNotBlank() } ?: return
            saveTextItem(text)
        }
    }

    private fun saveTextItem(text: String) {
        val now = System.currentTimeMillis()
        val hash = SyncCrypto.sha256Hex("text:$text".toByteArray())
        val item = ClipboardItemEntity(
            id = UUID.randomUUID().toString(),
            syncKey = UUID.randomUUID().toString(),
            kind = "text",
            contentDeviceId = deviceId,
            contentDeviceName = android.os.Build.MODEL,
            updatedByDeviceId = deviceId,
            content = text,
            contentHash = hash,
            summary = text.take(256),
            textCharCount = text.length,
            sizeBytes = text.toByteArray().size.toLong(),
            createdAt = now,
            updatedAt = now,
            metaUpdatedAt = now,
        )
        lifecycleScope.launch { db.clipboardDao().upsert(item) }
    }

    private fun writeToClipboardWithMarker(item: ClipboardItemEntity) {
        val clip = ClipData.newPlainText("PurePaste", item.content)
        clip.description.extras = PersistableBundle().apply {
            putString(ORIGIN_EXTRA_KEY, "$deviceId:${item.syncKey}")
        }
        clipboardManager.setPrimaryClip(clip)
    }

    @Composable
    private fun dynamicDarkOrLightColorScheme(): ColorScheme {
        val dark = androidx.compose.foundation.isSystemInDarkTheme()
        return if (dark) dynamicDarkColorScheme(this) else dynamicLightColorScheme(this)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PurePasteHomeScreen(
    db: PurePasteDatabase,
    deviceId: String,
    onCopyItem: (ClipboardItemEntity) -> Unit,
) {
    var keyword by remember { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    val items by remember(keyword) {
        if (keyword.isBlank()) db.clipboardDao().observeAll() else db.clipboardDao().search(keyword)
    }.collectAsState(initial = emptyList())

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("PurePaste", fontWeight = FontWeight.SemiBold) },
                actions = {
                    IconButton(onClick = {}) { Icon(Icons.Default.Wifi, contentDescription = "局域网同步") }
                    IconButton(onClick = {}) { Icon(Icons.Default.Cloud, contentDescription = "云端 Hub") }
                    IconButton(onClick = {}) { Icon(Icons.Default.Settings, contentDescription = "设置") }
                }
            )
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(horizontal = 12.dp)
        ) {
            OutlinedTextField(
                value = keyword,
                onValueChange = { keyword = it },
                placeholder = { Text("搜索剪贴板历史...") },
                leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
                singleLine = true,
                shape = RoundedCornerShape(24.dp),
                modifier = Modifier.fillMaxWidth().padding(bottom = 10.dp)
            )

            LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                items(items, key = { it.id }) { item ->
                    SharedClipboardCard(
                        item = item,
                        onClick = { onCopyItem(item) },
                        onToggleFavorite = {
                            scope.launch { db.clipboardDao().toggleFavorite(item.id, deviceId, System.currentTimeMillis()) }
                        },
                        onDelete = {
                            scope.launch { db.clipboardDao().softDelete(item.id, deviceId, System.currentTimeMillis()) }
                        }
                    )
                }
            }
        }
    }
}

/** 主页与悬浮窗共用的 Paste 风格卡片组件。 */
@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun SharedClipboardCard(
    item: ClipboardItemEntity,
    onClick: () -> Unit,
    onToggleFavorite: () -> Unit,
    onDelete: () -> Unit,
) {
    var menuExpanded by remember { mutableStateOf(false) }
    val startColor = remember(item.accentStart) { Color(android.graphics.Color.parseColor(item.accentStart)) }
    val endColor = remember(item.accentEnd) { Color(android.graphics.Color.parseColor(item.accentEnd)) }

    Box {
        Surface(
            shape = RoundedCornerShape(14.dp),
            tonalElevation = 2.dp,
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(14.dp))
                .combinedClickable(onClick = onClick, onLongClick = { menuExpanded = true })
        ) {
            Column {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(Brush.horizontalGradient(listOf(startColor, endColor)))
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(item.subKind ?: "文本", color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
                        Text(item.contentDeviceName, color = Color.White.copy(alpha = 0.85f), fontSize = 11.sp)
                    }
                    if (item.isPinned) Icon(Icons.Default.PushPin, contentDescription = null, tint = Color.White, modifier = Modifier.size(16.dp))
                }
                Text(
                    text = item.summary,
                    maxLines = 4,
                    overflow = TextOverflow.Ellipsis,
                    fontSize = 13.sp,
                    modifier = Modifier.padding(12.dp)
                )
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("${item.textCharCount} 字符", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.weight(1f))
                    Icon(
                        Icons.Default.Wifi,
                        contentDescription = null,
                        tint = if (item.lanAcked) Color(0xFF22C55E) else MaterialTheme.colorScheme.outlineVariant,
                        modifier = Modifier.size(14.dp)
                    )
                    Spacer(Modifier.width(6.dp))
                    Icon(
                        Icons.Default.Cloud,
                        contentDescription = null,
                        tint = if (item.hubAckedSeq != null) Color(0xFF22C55E) else MaterialTheme.colorScheme.outlineVariant,
                        modifier = Modifier.size(14.dp)
                    )
                }
            }
        }
        DropdownMenu(expanded = menuExpanded, onDismissRequest = { menuExpanded = false }) {
            DropdownMenuItem(text = { Text("复制") }, onClick = { menuExpanded = false; onClick() })
            DropdownMenuItem(text = { Text(if (item.isFavorite) "取消收藏" else "收藏") }, onClick = { menuExpanded = false; onToggleFavorite() })
            DropdownMenuItem(text = { Text("删除") }, onClick = { menuExpanded = false; onDelete() })
        }
    }
}
