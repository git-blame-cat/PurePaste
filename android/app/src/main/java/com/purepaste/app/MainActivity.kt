package com.purepaste.app

import android.content.Intent
import android.os.Bundle
import android.net.Uri
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Wifi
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
import androidx.core.content.ContextCompat
import com.purepaste.app.service.PurePasteKeepAliveService
import com.purepaste.app.storage.ClipboardListItem
import com.purepaste.app.sync.PurePasteRuntime
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private lateinit var runtime: PurePasteRuntime

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        runtime = (application as PurePasteApplication).runtime
        ContextCompat.startForegroundService(this, Intent(this, PurePasteKeepAliveService::class.java))
        lifecycleScope.launch {
            (application as PurePasteApplication).ensureRuntimeStarted().join()
            handleShareIntent(intent)
        }
        setContent {
            val colors = if (isSystemInDarkTheme()) dynamicDarkColorScheme(this) else dynamicLightColorScheme(this)
            MaterialTheme(colorScheme = colors) { PurePasteHome(runtime) }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        lifecycleScope.launch {
            (application as PurePasteApplication).ensureRuntimeStarted().join()
            handleShareIntent(intent)
        }
    }

    private suspend fun handleShareIntent(intent: Intent?) {
        if (intent?.action != Intent.ACTION_SEND && intent?.action != Intent.ACTION_SEND_MULTIPLE) return
        intent.getStringExtra(Intent.EXTRA_TEXT)?.takeIf(String::isNotBlank)?.let { runtime.clipboard.importSharedText(it) }
        val uris = buildList {
            intent.clipData?.let { clip -> repeat(clip.itemCount) { index -> clip.getItemAt(index).uri?.let(::add) } }
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let(::add)
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let(::addAll)
        }.distinct()
        if (uris.isNotEmpty()) runtime.clipboard.importSharedUris(uris)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PurePasteHome(runtime: PurePasteRuntime) {
    var keyword by remember { mutableStateOf("") }
    val repository = runtime.clipboardRepository
    val flow = remember(keyword) { repository.observe(keyword) }
    val entries by flow.collectAsState(initial = emptyList())
    val scope = rememberCoroutineScope()
    val redactSensitive = runtime.policy().redactSensitiveDisplay

    Scaffold(topBar = {
        TopAppBar(
            title = { Text("PurePaste", fontWeight = FontWeight.SemiBold) },
            actions = {
                IconButton(onClick = { runtime.setLanEnabled(true) }) { Icon(Icons.Default.Wifi, "局域网同步") }
                IconButton(onClick = {}) { Icon(Icons.Default.Cloud, "云端 Hub") }
                IconButton(onClick = {}) { Icon(Icons.Default.Settings, "设置") }
            },
        )
    }) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).padding(horizontal = 12.dp)) {
            OutlinedTextField(
                value = keyword, onValueChange = { keyword = it }, placeholder = { Text("搜索剪贴板历史...") },
                leadingIcon = { Icon(Icons.Default.Search, null) }, singleLine = true, shape = RoundedCornerShape(24.dp),
                modifier = Modifier.fillMaxWidth().padding(bottom = 10.dp),
            )
            LazyColumn(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                items(entries, key = { it.id }) { item ->
                    LaunchedEffect(item.iconHash) { item.iconHash?.let { runtime.requestSourceIcon(it) } }
                    SharedClipboardCard(
                        item,
                        redactSensitive = redactSensitive,
                        onClick = { scope.launch { runtime.copyItem(item.id) } },
                        onToggleFavorite = { scope.launch { runtime.toggleFavorite(item.id) } },
                        onDelete = { scope.launch { runtime.deleteItem(item, isFavoriteGroup = false) } },
                    )
                }
            }
        }
    }
}

@OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
fun SharedClipboardCard(item: ClipboardListItem, redactSensitive: Boolean, onClick: () -> Unit, onToggleFavorite: () -> Unit, onDelete: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val start = parsedColor(item.accentStart, MaterialTheme.colorScheme.primary)
    val end = parsedColor(item.accentEnd, MaterialTheme.colorScheme.secondary)
    Box {
        Surface(shape = RoundedCornerShape(14.dp), tonalElevation = 2.dp, modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).combinedClickable(onClick = onClick, onLongClick = { menu = true })) {
            Column {
                Row(Modifier.fillMaxWidth().background(Brush.horizontalGradient(listOf(start, end))).padding(horizontal = 12.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(item.subKind ?: when (item.kind) { "image" -> "图片"; "files" -> "文件"; else -> "文本" }, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
                        Text(item.contentDeviceName, color = Color.White.copy(alpha = .85f), fontSize = 11.sp)
                    }
                    if (item.isPinned) Icon(Icons.Default.PushPin, null, tint = Color.White, modifier = Modifier.size(16.dp))
                }
                Text(if (item.isSensitive && redactSensitive) "••••••" else item.summary.orEmpty(), maxLines = 4, overflow = TextOverflow.Ellipsis, fontSize = 13.sp, modifier = Modifier.padding(12.dp))
                Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically) {
                    Text("${item.textCharCount ?: 0} 字符", fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.weight(1f))
                    Icon(Icons.Default.Wifi, null, tint = if (item.lanAcked) Color(0xFF22C55E) else MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.size(14.dp))
                    Spacer(Modifier.width(6.dp))
                    Icon(Icons.Default.Cloud, null, tint = if (item.hubAckedSeq != null) Color(0xFF22C55E) else MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.size(14.dp))
                }
            }
        }
        DropdownMenu(menu, { menu = false }) {
            DropdownMenuItem({ Text("复制") }, { menu = false; onClick() })
            DropdownMenuItem({ Text(if (item.isFavorite) "取消收藏" else "收藏") }, { menu = false; onToggleFavorite() })
            DropdownMenuItem({ Text("删除") }, { menu = false; onDelete() })
        }
    }
}

@Composable
private fun parsedColor(value: String?, fallback: Color): Color = remember(value, fallback) {
    value?.let { runCatching { Color(android.graphics.Color.parseColor(it)) }.getOrNull() } ?: fallback
}
