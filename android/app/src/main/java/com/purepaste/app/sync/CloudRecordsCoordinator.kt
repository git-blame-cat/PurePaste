package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncStateEntity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.decodeFromString
import java.io.ByteArrayOutputStream
import java.io.File

/** 只读云端记录端到端解密、云端图片预览缓存、Hub 连通性检测与云端空间清空协调器。 */
internal class CloudRecordsCoordinator(
    private val database: PurePasteDatabase,
    private val syncRepository: SyncRepository,
    private val hub: HubClient,
    private val hubManagement: HubManagementClient,
    private val deviceId: String,
    private val cloudPreviewCacheDir: File,
    private val configuredHubUrl: () -> String,
    private val hubConfigProvider: (SyncStateEntity) -> HubConfig?,
    private val onServerVersionObserved: (String?) -> Unit,
    private val wakeHub: () -> Unit,
) {
    suspend fun testHubConnection(url: String, token: String, spkiPin: String = ""): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            val normalized = url.trim().trimEnd('/')
            require(normalized.startsWith("https://")) { "Hub 地址必须以 https:// 开头" }
            val cleanPin = spkiPin.trim().takeIf(String::isNotEmpty)
            val health = hub.health(normalized, cleanPin)
            require(health.protocolVersion == 3) { "Hub 协议版本不兼容 (v${health.protocolVersion})" }
            val cleanVer = health.serverVersion.trim().takeIf(String::isNotEmpty)
            if (normalized.equals(configuredHubUrl().trimEnd('/'), ignoreCase = true)) {
                onServerVersionObserved(cleanVer)
            }
            val verLabel = cleanVer?.let { "服务端 v$it" } ?: "协议 v${health.protocolVersion}"
            val cleanToken = token.trim()
            val state = syncRepository.activeState()
            if (cleanToken.isNotBlank() && state.spaceId.isNotBlank() && state.keyEpoch >= 1L) {
                val probeCfg = HubConfig(normalized, cleanToken, deviceId, state.spaceId, state.keyEpoch, cleanPin)
                hubManagement.devices(overrideConfig = probeCfg)
                "连接成功（$verLabel，凭证鉴权通过）"
            } else {
                "连接成功（$verLabel，服务可达）"
            }
        }
    }

    suspend fun resetCloudSpace(): Result<Long> = withContext(Dispatchers.IO) {
        runCatching {
            val state = syncRepository.activeState()
            require(state.spaceId.isNotBlank() && state.keyEpoch >= 1L) { "当前未加入同步空间" }
            require(hubConfigProvider(state) != null) { "未配置 Go Hub" }
            val res = hubManagement.resetSpace(state.spaceId)
            syncRepository.applyCloudSpaceReset(res.spaceResetGeneration, res.latestSeq, res.prunedThroughSeq)
            wakeHub()
            res.spaceResetGeneration
        }
    }

    suspend fun fetchDecryptedCloudRecords(before: Long? = null, limit: Int = 30): Result<CloudRecordsPage> = withContext(Dispatchers.IO) {
        runCatching {
            val keys = syncRepository.currentKeys() ?: throw ProtocolFailure("key_unavailable")
            val resp = hubManagement.records(before = before, limit = limit)
            val hubStatus = resp.hubStatus ?: runCatching { hubManagement.devices().hubStatus }.getOrDefault(HubSpaceStatus())
            val decoded = mutableListOf<DecryptedCloudRecord>()
            for (rec in resp.records) {
                if (rec.deleted || rec.entityKind != "item") continue
                runCatching {
                    val env = ProtocolCrypto.decodeBase64Url(rec.envelope)
                    val (raw, flags) = ProtocolCrypto.open(env, keys.encKey) { f ->
                        ProtocolCrypto.itemSnapshotAad(keys.spaceId, keys.keyEpoch, rec.itemKey, rec.entityKind, rec.deleted, rec.protected, f)
                    }
                    val plain = ProtocolCrypto.restorePayload(raw, flags, MAX_SNAPSHOT_PLAINTEXT_BYTES)
                    val snap = ProtocolJson.codec.decodeFromString<ItemSnapshotPayload>(plain.decodeToString())
                    val body = snap.item ?: return@runCatching
                    if (!snap.isPresent) return@runCatching
                    val imgBlob = snap.blobs.firstOrNull { it.role == "image" }
                    val fileBlob = snap.blobs.firstOrNull { it.role == "file" }
                    val presentSet = rec.availableBlobIds.toSet()
                    decoded += DecryptedCloudRecord(
                        seq = rec.seq,
                        itemKey = rec.itemKey,
                        syncKey = snap.syncKey,
                        kind = body.kind,
                        subKind = body.subKind,
                        summary = body.summary.ifBlank { body.content.take(200) },
                        content = body.content,
                        contentDeviceName = body.contentDeviceName.ifBlank { "未知设备" },
                        platform = body.platform,
                        createdAt = body.createdAt,
                        sizeBytes = body.sizeBytes,
                        isSensitive = body.isSensitive,
                        isFavorite = body.isFavorite,
                        isPinned = body.isPinned,
                        note = body.note,
                        fileName = fileBlob?.fileName,
                        imageBlobId = imgBlob?.blobId,
                        imageBlobAvailable = imgBlob != null && imgBlob.blobId in presentSet,
                        imagePlaintextSha256 = imgBlob?.plaintextSha256,
                        imageChunkCount = imgBlob?.chunkCount ?: 0,
                    )
                }
            }
            CloudRecordsPage(decoded, resp.total, resp.hasMore, resp.nextBeforeSeq, hubStatus)
        }
    }

    suspend fun loadCloudRecordImage(record: DecryptedCloudRecord): File? = withContext(Dispatchers.IO) {
        val blobId = record.imageBlobId ?: return@withContext null
        database.syncDao().findLocalBlob(blobId)?.localPath?.let(::File)?.takeIf(File::isFile)?.let { return@withContext it }
        val cached = File(cloudPreviewCacheDir, "$blobId.img")
        if (cached.isFile && cached.length() > 0L) {
            cached.setLastModified(System.currentTimeMillis())
            return@withContext cached
        }
        if (!record.imageBlobAvailable || record.imageChunkCount <= 0) return@withContext null
        val keys = syncRepository.currentKeys() ?: return@withContext null
        runCatching {
            val out = ByteArrayOutputStream()
            for (idx in 0 until record.imageChunkCount) {
                val chunk = hub.getBlobChunk(blobId, idx)
                val (prepared, flags) = ProtocolCrypto.open(chunk.bytes, keys.encKey) { f ->
                    ProtocolCrypto.blobChunkAad(keys.spaceId, keys.keyEpoch, blobId, idx, record.imageChunkCount, f)
                }
                out.write(ProtocolCrypto.restorePayload(prepared, flags, BLOB_CHUNK_BYTES))
            }
            val allPlain = out.toByteArray()
            record.imagePlaintextSha256?.let { expected ->
                require(ProtocolCrypto.sha256Hex(allPlain) == expected.lowercase()) { "cloud_preview_sha_mismatch" }
            }
            val tmp = File(cloudPreviewCacheDir, ".$blobId.tmp")
            tmp.writeBytes(allPlain)
            tmp.renameTo(cached)
            trimCloudPreviewCache(50L * 1024L * 1024L)
            cached
        }.getOrNull()
    }

    private fun trimCloudPreviewCache(maxBytes: Long) {
        val files = cloudPreviewCacheDir.listFiles()?.filter(File::isFile)?.sortedBy { it.lastModified() } ?: return
        var total = files.sumOf(File::length)
        for (f in files) {
            if (total <= maxBytes) break
            total -= f.length()
            f.delete()
        }
    }
}
