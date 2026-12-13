package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

const val MAX_SNAPSHOT_PLAINTEXT_BYTES = 1_048_576
const val MAX_ENVELOPE_BYTES = 1_048_606
const val MAX_TEXT_FIELD_BYTES = 524_288
const val MAX_WS_MESSAGE_BYTES = 2 * 1024 * 1024
const val INLINE_BLOB_LIMIT_BYTES = 512 * 1024
const val LAN_BUNDLE_MAX_BLOB_BYTES = 2 * 1024 * 1024
const val BLOB_CHUNK_BYTES = 4 * 1024 * 1024
const val SYNC_BUNDLE_CONTENT_TYPE = "application/vnd.purepaste.sync-bundle-v3"
const val CAPABILITIES_HEADER = "X-PurePaste-Capabilities"
const val MEMBER_ENTITY_CAPABILITY = "member_entity"
const val MEMBER_TICKET_HEADER = "X-Member-Ticket"

fun hasProtocolCapability(headerValue: String?, capability: String): Boolean {
    if (headerValue.isNullOrBlank()) return false
    return headerValue.split(',').any { it.trim().equals(capability, ignoreCase = true) }
}

/** 对同批次 member 条目做轻量不动点合并，避免 Hub/LAN 倒序拉取导致多跳背书链（A→B→C→D）在同批内漏加。 */
internal suspend fun <T> applyMemberFixedPoint(
    members: List<T>,
    tryApply: suspend (T) -> Boolean,
) {
    if (members.isEmpty()) return
    var pending = members.toList()
    while (pending.isNotEmpty()) {
        val nextPending = ArrayList<T>()
        var progressed = false
        for (item in pending) {
            if (tryApply(item)) {
                progressed = true
            } else {
                nextPending += item
            }
        }
        if (!progressed || nextPending.isEmpty()) break
        pending = nextPending
    }
}

class ProtocolFailure(val code: String) : IllegalArgumentException(code)

object ProtocolJson {
    val codec = Json {
        ignoreUnknownKeys = true
        explicitNulls = true
        encodeDefaults = true
    }
}

object ProtocolValidation {
    private val uuidAny = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
    fun canonicalUuid(value: String) = uuidAny.matches(value.lowercase())
    fun lowerHex(value: String, bytes: Int) = value.length == bytes * 2 && value.all { it in '0'..'9' || it in 'a'..'f' }
}

// --- 7 字段 CRDT 向量与纯函数合并 ---

@Serializable
data class CrdtVersion(
    val seq: Long = 0,
    @SerialName("device_id") val deviceId: String = "",
) : Comparable<CrdtVersion> {
    override fun compareTo(other: CrdtVersion): Int {
        if (seq != other.seq) return seq.compareTo(other.seq)
        return ProtocolCrypto.compareUnsignedUtf8(deviceId, other.deviceId)
    }
}

@Serializable
data class CrdtItemVersions(
    val content: CrdtVersion = CrdtVersion(),
    val presence: CrdtVersion = CrdtVersion(),
    val favorite: CrdtVersion = CrdtVersion(),
    val pinned: CrdtVersion = CrdtVersion(),
    val note: CrdtVersion = CrdtVersion(),
    @SerialName("group_ref") val groupRef: CrdtVersion = CrdtVersion(),
    val sensitive: CrdtVersion = CrdtVersion(),
) {
    val maxSeq: Long
        get() = maxOf(content.seq, presence.seq, favorite.seq, pinned.seq, note.seq, groupRef.seq, sensitive.seq)
}

@Serializable
data class CrdtGroupVersions(
    val content: CrdtVersion = CrdtVersion(),
    val presence: CrdtVersion = CrdtVersion(),
) {
    val maxSeq: Long get() = maxOf(content.seq, presence.seq)
}

// --- 明文快照载荷（payload_version = 3） ---

@Serializable
data class SnapshotSourceApp(
    val id: String,
    val name: String,
    val platform: String = "android",
    @SerialName("icon_hash") val iconHash: String? = null,
    @SerialName("accent_start") val accentStart: String = "#5B8DEF",
    @SerialName("accent_end") val accentEnd: String = "#3D6CE0",
)

@Serializable
data class SnapshotBlobDescriptor(
    @SerialName("blob_id") val blobId: String,
    val role: String, // image | file | source_icon
    val optional: Boolean = false,
    @SerialName("plaintext_sha256") val plaintextSha256: String,
    @SerialName("plaintext_bytes") val plaintextBytes: Long,
    @SerialName("ciphertext_bytes") val ciphertextBytes: Long = 0,
    @SerialName("chunk_size") val chunkSize: Int = BLOB_CHUNK_BYTES,
    @SerialName("chunk_count") val chunkCount: Int = 1,
    @SerialName("is_zip") val isZip: Boolean = false,
    @SerialName("file_name") val fileName: String? = null,
)

@Serializable
data class SnapshotItemBody(
    val kind: String,
    @SerialName("sub_kind") val subKind: String? = null,
    @SerialName("group_id") val groupId: String? = null,
    @SerialName("source_app") val sourceApp: SnapshotSourceApp? = null,
    @SerialName("content_device_id") val contentDeviceId: String,
    @SerialName("content_device_name") val contentDeviceName: String,
    @SerialName("updated_by_device_id") val updatedByDeviceId: String,
    val content: String,
    @SerialName("search_text") val searchText: String? = null,
    @SerialName("rich_content") val richContent: String? = null,
    @SerialName("content_hash") val contentHash: String,
    val summary: String,
    @SerialName("text_char_count") val textCharCount: Int = 0,
    @SerialName("file_types") val fileTypes: String? = null,
    @SerialName("size_bytes") val sizeBytes: Long = 0,
    val width: Int? = null,
    val height: Int? = null,
    @SerialName("use_count") val useCount: Int = 0,
    @SerialName("is_favorite") val isFavorite: Boolean = false,
    @SerialName("is_pinned") val isPinned: Boolean = false,
    @SerialName("is_sensitive") val isSensitive: Boolean = false,
    val note: String? = null,
    val platform: String = "android",
    @SerialName("created_at") val createdAt: String,
    @SerialName("updated_at") val updatedAt: String,
    @SerialName("meta_updated_at") val metaUpdatedAt: String,
)

@Serializable
data class SnapshotGroupBody(
    val id: String,
    val name: String,
    val icon: String,
    @SerialName("is_hidden") val isHidden: Boolean = false,
    @SerialName("sort_order") val sortOrder: Int = 0,
    @SerialName("created_at") val createdAt: String,
    @SerialName("updated_at") val updatedAt: String,
)

@Serializable
data class ItemSnapshotPayload(
    @SerialName("payload_version") val payloadVersion: Int = 3,
    @SerialName("entity_kind") val entityKind: String = "item",
    @SerialName("sync_key") val syncKey: String,
    @SerialName("is_present") val isPresent: Boolean,
    val versions: CrdtItemVersions,
    val item: SnapshotItemBody? = null,
    val blobs: List<SnapshotBlobDescriptor> = emptyList(),
)

@Serializable
data class GroupSnapshotPayload(
    @SerialName("payload_version") val payloadVersion: Int = 3,
    @SerialName("entity_kind") val entityKind: String = "group",
    @SerialName("sync_key") val syncKey: String,
    @SerialName("is_present") val isPresent: Boolean,
    val versions: CrdtGroupVersions,
    val group: SnapshotGroupBody? = null,
)

@Serializable
data class SnapshotSpaceBody(
    @SerialName("space_id") val spaceId: String,
    val name: String,
    @SerialName("updated_at") val updatedAt: String,
)

@Serializable
data class SpaceSnapshotPayload(
    @SerialName("payload_version") val payloadVersion: Int = 3,
    @SerialName("entity_kind") val entityKind: String = "space",
    @SerialName("sync_key") val syncKey: String,
    @SerialName("is_present") val isPresent: Boolean = true,
    val versions: CrdtGroupVersions,
    val space: SnapshotSpaceBody,
    val blobs: List<SnapshotBlobDescriptor> = emptyList(),
)

@Serializable
data class SignedMemberRecord(
    @SerialName("space_id") val spaceId: String,
    @SerialName("key_epoch") val keyEpoch: Long,
    @SerialName("device_id") val deviceId: String,
    @SerialName("device_name") val deviceName: String,
    val platform: String,
    @SerialName("tls_spki_sha256") val tlsSpkiSha256: String,
    @SerialName("approver_device_id") val approverDeviceId: String,
    @SerialName("approver_spki_der") val approverSpkiDer: String,
    val signature: String,
    @SerialName("updated_at") val updatedAt: String,
)

@Serializable
data class MemberSnapshotPayload(
    @SerialName("payload_version") val payloadVersion: Int = 3,
    @SerialName("entity_kind") val entityKind: String = "member",
    @SerialName("sync_key") val syncKey: String,
    @SerialName("is_present") val isPresent: Boolean = true,
    val versions: CrdtGroupVersions,
    val member: SignedMemberRecord,
    val blobs: List<SnapshotBlobDescriptor> = emptyList(),
)

object CrdtMerge {
    fun mergeBool(lVal: Boolean, lVer: CrdtVersion, rVal: Boolean, rVer: CrdtVersion): Pair<Boolean, CrdtVersion> {
        val cmp = rVer.compareTo(lVer)
        if (cmp > 0) return rVal to rVer
        if (cmp < 0) return lVal to lVer
        return (lVal || rVal) to lVer
    }

    fun mergePresence(lPresent: Boolean, lVer: CrdtVersion, rPresent: Boolean, rVer: CrdtVersion): Pair<Boolean, CrdtVersion> {
        val cmp = rVer.compareTo(lVer)
        if (cmp > 0) return rPresent to rVer
        if (cmp < 0) return lPresent to lVer
        // 精确平局墓碑（false）胜出
        return (lPresent && rPresent) to lVer
    }

    fun mergeOptionalString(lVal: String?, lVer: CrdtVersion, rVal: String?, rVer: CrdtVersion): Pair<String?, CrdtVersion> {
        val cmp = rVer.compareTo(lVer)
        if (cmp > 0) return rVal to rVer
        if (cmp < 0) return lVal to lVer
        return when {
            lVal == null && rVal == null -> null to lVer
            lVal != null && rVal == null -> lVal to lVer
            lVal == null && rVal != null -> rVal to rVer
            else -> if (ProtocolCrypto.compareUnsignedUtf8(lVal!!, rVal!!) < 0) rVal to rVer else lVal to lVer
        }
    }

    fun mergeItemSnapshots(local: ItemSnapshotPayload, remote: ItemSnapshotPayload): ItemSnapshotPayload {
        val (present, presenceVer) = mergePresence(local.isPresent, local.versions.presence, remote.isPresent, remote.versions.presence)
        val (fav, favVer) = mergeBool(local.item?.isFavorite ?: false, local.versions.favorite, remote.item?.isFavorite ?: false, remote.versions.favorite)
        val (pin, pinVer) = mergeBool(local.item?.isPinned ?: false, local.versions.pinned, remote.item?.isPinned ?: false, remote.versions.pinned)
        val (note, noteVer) = mergeOptionalString(local.item?.note, local.versions.note, remote.item?.note, remote.versions.note)
        val (grp, grpVer) = mergeOptionalString(local.item?.groupId, local.versions.groupRef, remote.item?.groupId, remote.versions.groupRef)
        val (sens, sensVer) = mergeBool(local.item?.isSensitive ?: false, local.versions.sensitive, remote.item?.isSensitive ?: false, remote.versions.sensitive)
        val maxContentVer = if (remote.versions.content > local.versions.content) remote.versions.content else local.versions.content
        val versions = CrdtItemVersions(maxContentVer, presenceVer, favVer, pinVer, noteVer, grpVer, sensVer)

        if (!present) {
            return ItemSnapshotPayload(3, "item", local.syncKey, false, versions, null, emptyList())
        }

        val l = local.item
        val r = remote.item
        val chosenBase: SnapshotItemBody? = when {
            l != null && r == null -> l
            l == null && r != null -> r
            l != null && r != null -> {
                val base = if (l.kind == "text" && r.kind == "text") {
                    val lRich = (l.subKind == "html" || l.subKind == "rtf") && !l.richContent.isNullOrEmpty()
                    val rRich = (r.subKind == "html" || r.subKind == "rtf") && !r.richContent.isNullOrEmpty()
                    when {
                        lRich && !rRich -> l
                        !lRich && rRich -> r
                        remote.versions.content > local.versions.content -> r
                        local.versions.content > remote.versions.content -> l
                        else -> {
                            val lKey = "${l.subKind.orEmpty()}|${l.richContent.orEmpty()}"
                            val rKey = "${r.subKind.orEmpty()}|${r.richContent.orEmpty()}"
                            if (ProtocolCrypto.compareUnsignedUtf8(lKey, rKey) < 0) r else l
                        }
                    }
                } else {
                    if (remote.versions.content > local.versions.content) r else l
                }
                val originFromLocal = if (l.createdAt != r.createdAt) {
                    l.createdAt < r.createdAt
                } else {
                    ProtocolCrypto.compareUnsignedUtf8(l.contentDeviceId, r.contentDeviceId) <= 0
                }
                val originSide = if (originFromLocal) l else r
                val fallbackApp = if (originFromLocal) r.sourceApp else l.sourceApp
                base.copy(
                    createdAt = minOf(l.createdAt, r.createdAt),
                    updatedAt = maxOf(l.updatedAt, r.updatedAt),
                    metaUpdatedAt = maxOf(l.metaUpdatedAt, r.metaUpdatedAt),
                    useCount = maxOf(l.useCount, r.useCount),
                    contentDeviceId = originSide.contentDeviceId,
                    contentDeviceName = originSide.contentDeviceName,
                    platform = originSide.platform,
                    sourceApp = originSide.sourceApp ?: fallbackApp,
                )
            }
            else -> null
        }

        val finalBody = chosenBase?.copy(
            isFavorite = fav,
            isPinned = pin,
            note = note,
            groupId = grp,
            isSensitive = sens,
        )
        val blobMap = linkedMapOf<String, SnapshotBlobDescriptor>()
        local.blobs.forEach { blobMap[it.blobId] = it }
        remote.blobs.forEach { if (it.blobId !in blobMap) blobMap[it.blobId] = it }

        return ItemSnapshotPayload(
            payloadVersion = 3,
            entityKind = "item",
            syncKey = local.syncKey,
            isPresent = true,
            versions = versions,
            item = finalBody,
            blobs = blobMap.values.sortedBy { it.blobId },
        )
    }
}

// --- 三元滑动拉取窗口状态机 ---

data class SyncWindowCursor(
    var syncedSeq: Long = 0,
    var windowHigh: Long = 0,
    var catchupBefore: Long? = null,
) {
    /** 对端序列号回退（如 Hub 换库/重建或 LAN 对端重装）时，将游标安全复位至 prunedThroughSeq 并在本轮立刻补拉全量存活记录。 */
    fun rewindIfRegressed(remoteLatestSeq: Long, prunedThroughSeq: Long = 0L): Boolean {
        if (syncedSeq <= 0L || remoteLatestSeq >= syncedSeq) return false
        val baseline = maxOf(0L, minOf(prunedThroughSeq, remoteLatestSeq))
        syncedSeq = baseline
        windowHigh = baseline
        catchupBefore = null
        return true
    }

    /** 返回是否因对端序列号回退触发了游标复位（调用方应立刻继续下一轮拉取）。 */
    fun applyPullResponse(
        preWriteLatestSeq: Long,
        prunedThroughSeq: Long,
        hasMore: Boolean,
        nextBeforeSeq: Long?,
        latestSeq: Long = 0L,
    ): Boolean {
        if (rewindIfRegressed(preWriteLatestSeq, prunedThroughSeq)) return true
        if (prunedThroughSeq > syncedSeq) syncedSeq = prunedThroughSeq
        if (catchupBefore == null) {
            windowHigh = maxOf(syncedSeq, preWriteLatestSeq)
        } else if (windowHigh < syncedSeq) {
            windowHigh = syncedSeq
        }
        if (hasMore && nextBeforeSeq != null && nextBeforeSeq > syncedSeq) {
            catchupBefore = nextBeforeSeq
        } else {
            // 仅当 windowHigh >= preWriteLatestSeq（无并发他端写入落在窗口外）时才可连同本次自推 latestSeq 一起推进，严禁跳号丢数据
            val targetSeq = if (windowHigh >= preWriteLatestSeq) maxOf(windowHigh, latestSeq) else windowHigh
            syncedSeq = maxOf(syncedSeq, targetSeq)
            windowHigh = syncedSeq
            catchupBefore = null
        }
        return false
    }

    fun applyWsInlineChange(
        cursorFromSeq: Long,
        latestSeq: Long,
        prunedThroughSeq: Long,
        maxInlineSeq: Long?,
    ): Boolean {
        if (rewindIfRegressed(latestSeq, prunedThroughSeq)) return true
        if (prunedThroughSeq > syncedSeq) return true
        if (catchupBefore == null && cursorFromSeq <= syncedSeq && maxInlineSeq != null && maxInlineSeq == latestSeq) {
            syncedSeq = maxOf(syncedSeq, latestSeq)
            windowHigh = syncedSeq
            return false
        }
        return latestSeq > maxOf(syncedSeq, windowHigh)
    }
}

// --- 两段纯函数卡片状态投影 ---

enum class CardSyncStatus { IDLE, QUEUED, METADATA, PARTIAL, COMPLETE, SYNCING, ERROR }
enum class CardSyncAction { NONE, UPLOAD, DOWNLOAD, RETRY }

data class CardStatusInput(
    val channelEnabled: Boolean,
    val isEligible: Boolean,
    val hasOnlinePeer: Boolean,
    val prepState: String = "ready",
    val prepError: String? = null,
    val origin: String = "local",
    val hasRequiredBlob: Boolean = false,
    val localAvailable: Boolean = true,
    val localState: String = "managed",
    val cloudBlobPolicy: String = "auto",
    val cloudBlobAvailable: Boolean = false,
    val pushedUpToDate: Boolean = true,
    val confirmedContent: String = "none",
    val allOnlinePeersComplete: Boolean = true,
    val anyPeerError: String? = null,
    val activeTransferDirection: String? = null,
    val activeTransferProgress: Float? = null,
)

data class CardStatusOutput(
    val status: CardSyncStatus,
    val action: CardSyncAction,
    val tooltip: String,
)

object CardStatusProjection {
    fun projectLan(input: CardStatusInput): CardStatusOutput {
        if (!input.channelEnabled || !input.isEligible) {
            return CardStatusOutput(CardSyncStatus.IDLE, CardSyncAction.NONE, if (input.channelEnabled) "局域网：不参与同步" else "局域网：未开启")
        }
        if (!input.prepError.isNullOrEmpty()) {
            return CardStatusOutput(CardSyncStatus.ERROR, CardSyncAction.RETRY, "局域网：准备失败（${input.prepError}），点击重试")
        }
        if (input.activeTransferDirection != null) {
            val pct = ((input.activeTransferProgress ?: 0f) * 100f).toInt().coerceIn(0, 100)
            return CardStatusOutput(
                CardSyncStatus.SYNCING, CardSyncAction.NONE,
                if (input.activeTransferDirection == "upload") "局域网：正在发送 ($pct%)" else "局域网：正在接收 ($pct%)",
            )
        }
        val localReady = input.localAvailable || input.localState == "external"
        if (input.origin == "remote" && input.hasRequiredBlob && !localReady) {
            if (input.hasOnlinePeer && input.confirmedContent == "complete") {
                return CardStatusOutput(CardSyncStatus.METADATA, CardSyncAction.DOWNLOAD, "局域网：仅同步元数据，点击高速下载")
            }
            if (!input.anyPeerError.isNullOrEmpty()) {
                return CardStatusOutput(CardSyncStatus.ERROR, CardSyncAction.RETRY, "局域网：${input.anyPeerError}（点击重试）")
            }
            return CardStatusOutput(CardSyncStatus.IDLE, CardSyncAction.NONE, "局域网：来源设备暂不在线")
        }
        if (!input.hasOnlinePeer) {
            if (input.confirmedContent == "complete" && input.pushedUpToDate && (input.origin == "local" || !input.hasRequiredBlob || localReady)) {
                return CardStatusOutput(CardSyncStatus.COMPLETE, CardSyncAction.NONE, "局域网：已同步到对端")
            }
            if (input.confirmedContent == "metadata") {
                return CardStatusOutput(CardSyncStatus.METADATA, CardSyncAction.NONE, "局域网：已推送元数据（对端离线）")
            }
            return CardStatusOutput(CardSyncStatus.IDLE, CardSyncAction.NONE, "局域网：暂无在线设备")
        }
        if (input.prepState != "ready" || !input.pushedUpToDate) {
            if (!input.anyPeerError.isNullOrEmpty()) {
                return CardStatusOutput(CardSyncStatus.ERROR, CardSyncAction.RETRY, "局域网：${input.anyPeerError}（点击重试）")
            }
            return CardStatusOutput(CardSyncStatus.QUEUED, CardSyncAction.NONE, "局域网：排队同步中")
        }
        if (!input.hasRequiredBlob) {
            if (input.confirmedContent == "complete") {
                return if (input.allOnlinePeersComplete) {
                    CardStatusOutput(CardSyncStatus.COMPLETE, CardSyncAction.NONE, "局域网：已同步")
                } else {
                    CardStatusOutput(CardSyncStatus.PARTIAL, CardSyncAction.NONE, "局域网：部分设备已同步")
                }
            }
            return CardStatusOutput(CardSyncStatus.QUEUED, CardSyncAction.NONE, "局域网：等待对端确认")
        }
        if (input.confirmedContent == "complete") {
            return if (input.allOnlinePeersComplete) {
                CardStatusOutput(CardSyncStatus.COMPLETE, CardSyncAction.NONE, "局域网：文件已就绪")
            } else {
                CardStatusOutput(CardSyncStatus.PARTIAL, CardSyncAction.NONE, "局域网：部分设备已获取文件")
            }
        }
        if (input.confirmedContent == "metadata") {
            return CardStatusOutput(CardSyncStatus.METADATA, CardSyncAction.NONE, "局域网：已送达卡片元数据，等待对端拉取文件")
        }
        return CardStatusOutput(CardSyncStatus.QUEUED, CardSyncAction.NONE, "局域网：等待同步")
    }

    fun projectHub(input: CardStatusInput): CardStatusOutput {
        if (!input.channelEnabled || !input.isEligible) {
            return CardStatusOutput(CardSyncStatus.IDLE, CardSyncAction.NONE, if (input.channelEnabled) "云端：不参与同步" else "云端：未开启")
        }
        if (!input.prepError.isNullOrEmpty()) {
            return CardStatusOutput(CardSyncStatus.ERROR, CardSyncAction.RETRY, "云端：准备失败（${input.prepError}），点击重试")
        }
        if (input.activeTransferDirection != null) {
            val pct = ((input.activeTransferProgress ?: 0f) * 100f).toInt().coerceIn(0, 100)
            return CardStatusOutput(
                CardSyncStatus.SYNCING, CardSyncAction.NONE,
                if (input.activeTransferDirection == "upload") "云端：正在上传 ($pct%)" else "云端：正在下载 ($pct%)",
            )
        }
        if (!input.anyPeerError.isNullOrEmpty() || input.cloudBlobPolicy == "blocked") {
            return CardStatusOutput(CardSyncStatus.ERROR, CardSyncAction.RETRY, "云端：${input.anyPeerError ?: "文件不可用"}（点击重试）")
        }
        val localReady = input.localAvailable || input.localState == "external"
        if (input.origin == "remote" && input.hasRequiredBlob && !localReady) {
            return if (input.cloudBlobAvailable) {
                CardStatusOutput(CardSyncStatus.COMPLETE, CardSyncAction.DOWNLOAD, "云端：文件已上传，点击下载")
            } else {
                CardStatusOutput(CardSyncStatus.IDLE, CardSyncAction.NONE, "云端：仅记录元数据，来源端未上传文件")
            }
        }
        if (input.prepState != "ready" || !input.pushedUpToDate) {
            return CardStatusOutput(CardSyncStatus.QUEUED, CardSyncAction.NONE, "云端：排队同步中")
        }
        if (input.confirmedContent == "none") {
            return CardStatusOutput(CardSyncStatus.IDLE, CardSyncAction.UPLOAD, "云端：未上传到云端（点击手动上传）")
        }
        if (!input.hasRequiredBlob) {
            return if (input.confirmedContent == "complete") {
                CardStatusOutput(CardSyncStatus.COMPLETE, CardSyncAction.NONE, "云端：已同步")
            } else {
                CardStatusOutput(CardSyncStatus.QUEUED, CardSyncAction.NONE, "云端：等待确认")
            }
        }
        if (input.confirmedContent == "complete" && input.cloudBlobAvailable) {
            return CardStatusOutput(CardSyncStatus.COMPLETE, CardSyncAction.NONE, "云端：文件已同步")
        }
        if (input.cloudBlobPolicy == "defer" || input.cloudBlobPolicy == "canceled") {
            return CardStatusOutput(CardSyncStatus.METADATA, CardSyncAction.UPLOAD, "云端：已同步记录，点击手动上传大文件")
        }
        if (input.cloudBlobPolicy == "requested" || input.cloudBlobPolicy == "auto") {
            return if (input.localAvailable) {
                CardStatusOutput(CardSyncStatus.QUEUED, CardSyncAction.NONE, "云端：排队上传文件")
            } else {
                CardStatusOutput(CardSyncStatus.METADATA, CardSyncAction.NONE, "云端：仅记录元数据")
            }
        }
        return CardStatusOutput(CardSyncStatus.METADATA, CardSyncAction.UPLOAD, "云端：已同步元数据，点击上传文件")
    }
}

// --- 零 Base64 二进制附带包编码器 ---

object SyncBundleCodec {
    fun encode(json: ByteArray, blobs: List<ByteArray>): ByteArray {
        val out = ByteArrayOutputStream(4 + json.size + blobs.sumOf { it.size })
        out.write(ByteBuffer.allocate(4).putInt(json.size).array())
        out.write(json)
        blobs.forEach { out.write(it) }
        return out.toByteArray()
    }

    fun decode(body: ByteArray, expectedBlobSizes: List<Int>): Pair<ByteArray, List<ByteArray>> {
        require(body.size >= 4) { "invalid_bundle" }
        val jsonLen = ByteBuffer.wrap(body, 0, 4).int
        require(jsonLen >= 0 && 4 + jsonLen <= body.size) { "invalid_bundle" }
        val json = body.copyOfRange(4, 4 + jsonLen)
        var offset = 4 + jsonLen
        val blobs = ArrayList<ByteArray>(expectedBlobSizes.size)
        for (sz in expectedBlobSizes) {
            require(sz >= 0 && offset + sz <= body.size) { "invalid_bundle" }
            blobs.add(body.copyOfRange(offset, offset + sz))
            offset += sz
        }
        return json to blobs
    }
}

// --- Hub & LAN v3 传输 Wire DTOs（与 Go Hub v3 & macOS 100% 字节级对齐） ---

@Serializable
data class SyncPullWindow(
    @SerialName("after_seq") val afterSeq: Long = 0,
    @SerialName("before_seq") val beforeSeq: Long? = null,
    val limit: Int = 100,
)

@Serializable
data class HubSyncPushItem(
    @SerialName("item_key") val itemKey: String,
    @SerialName("entity_kind") val entityKind: String,
    @SerialName("key_epoch") val keyEpoch: Int,
    @SerialName("expected_hub_rev") val expectedHubRev: Long = 0,
    val deleted: Boolean = false,
    val protected: Boolean = false,
    @SerialName("blob_ids") val blobIds: List<String> = emptyList(),
    @SerialName("required_blob_ids") val requiredBlobIds: List<String> = emptyList(),
    @SerialName("available_blob_ids") val availableBlobIds: List<String> = emptyList(),
    val envelope: String,
    @SerialName("envelope_sha256") val envelopeSha256: String,
)

@Serializable
data class HubRemovedPeerWire(
    @SerialName("device_id") val deviceId: String,
    @SerialName("tls_spki_sha256") val tlsSpkiSha256: String? = null,
    @SerialName("removed_at_ms") val removedAtMs: Long,
    @SerialName("restored_at_ms") val restoredAtMs: Long? = null,
)

@Serializable
data class HubSyncRequest(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    @SerialName("crypto_profile") val cryptoProfile: Int = 1,
    @SerialName("space_id") val spaceId: String = "",
    @SerialName("key_epoch") val keyEpoch: Int = 1,
    @SerialName("device_id") val deviceId: String = "",
    @SerialName("device_name") val deviceName: String = "",
    val platform: String = "android",
    @SerialName("app_version") val appVersion: String = "3.0.0",
    @SerialName("tls_spki_sha256") val tlsSpkiSha256: String = "",
    @SerialName("space_reset_generation") val spaceResetGeneration: Long = 0,
    @SerialName("push_items") val pushItems: List<HubSyncPushItem> = emptyList(),
    val pull: SyncPullWindow = SyncPullWindow(),
    @SerialName("removed_devices") val removedDevices: List<HubRemovedPeerWire> = emptyList(),
)

@Serializable
data class HubSyncAcceptedItem(
    @SerialName("item_key") val itemKey: String,
    @SerialName("hub_rev") val hubRev: Long,
    val seq: Long,
    @SerialName("available_blob_ids") val availableBlobIds: List<String> = emptyList(),
)

@Serializable
data class HubSyncPulledItem(
    val seq: Long = 0,
    @SerialName("item_key") val itemKey: String,
    @SerialName("entity_kind") val entityKind: String,
    @SerialName("key_epoch") val keyEpoch: Int = 1,
    @SerialName("hub_rev") val hubRev: Long = 0,
    val deleted: Boolean = false,
    val protected: Boolean = false,
    @SerialName("blob_ids") val blobIds: List<String> = emptyList(),
    @SerialName("required_blob_ids") val requiredBlobIds: List<String> = emptyList(),
    @SerialName("available_blob_ids") val availableBlobIds: List<String> = emptyList(),
    val envelope: String,
    @SerialName("envelope_sha256") val envelopeSha256: String,
    @SerialName("updated_at") val updatedAt: String = "",
)

@Serializable
data class HubSyncConflictItem(
    @SerialName("item_key") val itemKey: String,
    val current: HubSyncPulledItem,
)

@Serializable
data class HubSyncRejectedItem(
    @SerialName("item_key") val itemKey: String,
    val code: String,
    val message: String = "",
)

@Serializable
data class HubSyncResponse(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    @SerialName("crypto_profile") val cryptoProfile: Int = 1,
    @SerialName("space_id") val spaceId: String = "",
    @SerialName("key_epoch") val keyEpoch: Int = 1,
    @SerialName("space_reset_generation") val spaceResetGeneration: Long = 0,
    @SerialName("reset_required") val resetRequired: Boolean = false,
    @SerialName("pre_write_latest_seq") val preWriteLatestSeq: Long = 0,
    @SerialName("latest_seq") val latestSeq: Long = 0,
    @SerialName("pruned_through_seq") val prunedThroughSeq: Long = 0,
    @SerialName("latest_removed_at_ms") val latestRemovedAtMs: Long = 0,
    val accepted: List<HubSyncAcceptedItem> = emptyList(),
    val conflicts: List<HubSyncConflictItem> = emptyList(),
    val rejected: List<HubSyncRejectedItem> = emptyList(),
    @SerialName("pull_items") val pullItems: List<HubSyncPulledItem> = emptyList(),
    @SerialName("has_more") val hasMore: Boolean = false,
    @SerialName("next_before_seq") val nextBeforeSeq: Long? = null,
    @SerialName("removed_devices") val removedDevices: List<HubRemovedPeerWire> = emptyList(),
)

@Serializable
data class HubHealthQuota(
    @SerialName("max_bytes") val maxBytes: Long = 0,
    @SerialName("max_items") val maxItems: Int = 0,
    @SerialName("retention_days") val retentionDays: Int = 0,
    @SerialName("blob_ttl_days") val blobTtlDays: Int = 0,
)

@Serializable
data class HubHealthResponse(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    @SerialName("crypto_profile") val cryptoProfile: Int = 1,
    @SerialName("envelope_version") val envelopeVersion: Int = 1,
    @SerialName("server_version") val serverVersion: String = "",
    @SerialName("server_time") val serverTime: String = "",
    val capabilities: Map<String, Boolean> = emptyMap(),
    val quota: HubHealthQuota = HubHealthQuota(),
)

@Serializable
data class HubDeviceItem(
    @SerialName("device_id") val deviceId: String,
    @SerialName("device_name") val deviceName: String = "",
    val platform: String = "",
    @SerialName("app_version") val appVersion: String = "",
    @SerialName("last_seen_at") val lastSeenAt: String = "",
    val online: Boolean = false,
)

@Serializable
data class HubSpaceStatus(
    @SerialName("space_id") val spaceId: String = "",
    @SerialName("key_epoch") val keyEpoch: Long = 0,
    @SerialName("space_reset_generation") val spaceResetGeneration: Long = 0,
    @SerialName("latest_seq") val latestSeq: Long = 0,
    @SerialName("pruned_through_seq") val prunedThroughSeq: Long = 0,
    @SerialName("item_count") val itemCount: Int = 0,
    @SerialName("blob_count") val blobCount: Int = 0,
    @SerialName("used_bytes") val usedBytes: Long = 0,
    @SerialName("max_bytes") val maxBytes: Long = 0,
    @SerialName("max_items") val maxItems: Int = 0,
    @SerialName("retention_days") val retentionDays: Int = 0,
)

@Serializable
data class HubDevicesResponse(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    val devices: List<HubDeviceItem> = emptyList(),
    @SerialName("hub_status") val hubStatus: HubSpaceStatus = HubSpaceStatus(),
)

@Serializable
data class HubRecordsResponse(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    val records: List<HubSyncPulledItem> = emptyList(),
    val total: Int = 0,
    @SerialName("has_more") val hasMore: Boolean = false,
    @SerialName("next_before_seq") val nextBeforeSeq: Long? = null,
    @SerialName("hub_status") val hubStatus: HubSpaceStatus? = null,
)

data class DecryptedCloudRecord(
    val seq: Long,
    val itemKey: String,
    val syncKey: String,
    val kind: String,
    val subKind: String?,
    val summary: String,
    val content: String,
    val contentDeviceName: String,
    val platform: String,
    val createdAt: String,
    val sizeBytes: Long,
    val isSensitive: Boolean,
    val isFavorite: Boolean,
    val isPinned: Boolean,
    val note: String?,
    val fileName: String?,
    val imageBlobId: String?,
    val imageBlobAvailable: Boolean,
    val imagePlaintextSha256: String?,
    val imageChunkCount: Int,
)

// --- LAN v3 Sync 结构体（与 macOS / Windows 100% 互通） ---

@Serializable
data class LanSidecarBlobMeta(
    @SerialName("blob_id") val blobId: String,
    @SerialName("chunk_count") val chunkCount: Int = 1,
    @SerialName("ciphertext_bytes") val ciphertextBytes: Int,
    @SerialName("chunk_sha256") val chunkSha256: String,
)

@Serializable
data class LanSyncAckItem(
    @SerialName("item_key") val itemKey: String,
    @SerialName("confirmed_content") val confirmedContent: String, // metadata | complete
)

@Serializable
data class LanSyncRequest(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    @SerialName("crypto_profile") val cryptoProfile: Int = 1,
    @SerialName("space_id") val spaceId: String,
    @SerialName("key_epoch") val keyEpoch: Int,
    @SerialName("sender_device_id") val senderDeviceId: String,
    @SerialName("sender_device_name") val senderDeviceName: String,
    @SerialName("sender_platform") val senderPlatform: String = "android",
    @SerialName("sender_lan_port") val senderLanPort: Int,
    val items: List<HubSyncPushItem> = emptyList(),
    @SerialName("inline_blobs") val inlineBlobs: List<LanSidecarBlobMeta> = emptyList(),
    val pull: SyncPullWindow = SyncPullWindow(),
    val acks: List<LanSyncAckItem> = emptyList(),
    @SerialName("removed_devices") val removedDevices: List<HubRemovedPeerWire> = emptyList(),
)

@Serializable
data class LanSyncResponse(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    @SerialName("crypto_profile") val cryptoProfile: Int = 1,
    @SerialName("space_id") val spaceId: String,
    @SerialName("key_epoch") val keyEpoch: Int,
    @SerialName("peer_device_id") val peerDeviceId: String,
    @SerialName("peer_device_name") val peerDeviceName: String = "",
    @SerialName("pre_write_latest_seq") val preWriteLatestSeq: Long = 0,
    @SerialName("latest_seq") val latestSeq: Long = 0,
    val acks: List<LanSyncAckItem> = emptyList(),
    @SerialName("pull_items") val pullItems: List<HubSyncPulledItem> = emptyList(),
    @SerialName("inline_blobs") val inlineBlobs: List<LanSidecarBlobMeta> = emptyList(),
    @SerialName("has_more") val hasMore: Boolean = false,
    @SerialName("next_before_seq") val nextBeforeSeq: Long? = null,
    @SerialName("removed_devices") val removedDevices: List<HubRemovedPeerWire> = emptyList(),
)

@Serializable
data class LanAcksRequest(
    @SerialName("protocol_version") val protocolVersion: Int = 3,
    @SerialName("space_id") val spaceId: String,
    @SerialName("key_epoch") val keyEpoch: Int,
    val acks: List<LanSyncAckItem> = emptyList(),
)

data class LiveTransferState(
    val transferId: String,
    val syncKey: String,
    val blobId: String,
    val direction: String, // upload | download
    val sourceKind: String, // lan | hub
    val state: String, // pending | running | completed | failed
    val plaintextBytes: Long,
    val doneChunks: Int,
    val totalChunks: Int,
    val lastError: String? = null,
    val bytesPerSecond: Long = 0L,
    val doneBytes: Long = -1L,
    val updatedAtMs: Long = System.currentTimeMillis(),
) {
    val progress: Float
        get() = when {
            state == "completed" -> 1f
            doneBytes >= 0L && plaintextBytes > 0L -> (doneBytes.toFloat() / plaintextBytes.toFloat()).coerceIn(0f, 1f)
            totalChunks <= 0 -> 0f
            else -> (doneChunks.toFloat() / totalChunks.toFloat()).coerceIn(0f, 1f)
        }

    fun formattedSpeed(): String? {
        if (bytesPerSecond < 1024L) return null
        return if (bytesPerSecond >= 1_048_576L) {
            String.format(java.util.Locale.US, "%.1f MB/s", bytesPerSecond / 1_048_576.0)
        } else {
            String.format(java.util.Locale.US, "%.0f KB/s", bytesPerSecond / 1024.0)
        }
    }
}
