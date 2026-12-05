package com.purepaste.app.sync

import com.purepaste.app.crypto.EventIdentity
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.storage.ClipboardAppEntity
import com.purepaste.app.storage.ClipboardGroupEntity
import com.purepaste.app.storage.ClipboardItemEntity
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.KSerializer
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull

const val MAX_DECRYPTED_EVENT_BYTES = 1_048_576
const val MAX_ENVELOPE_BYTES = 1_048_606
const val MAX_EVENT_JSON_BYTES = 1_500_000
const val MAX_WS_MESSAGE_BYTES = 2 * 1024 * 1024
const val BLOB_CHUNK_BYTES = 4 * 1024 * 1024

enum class OperationType(val wire: String) {
    UPSERT_ITEM("upsert_item"), UPDATE_META("update_meta"), DELETE_ITEM("delete_item"),
    UPSERT_GROUP("upsert_group"), DELETE_GROUP("delete_group");
    companion object { fun parse(value: String): OperationType = entries.firstOrNull { it.wire == value } ?: throw ProtocolFailure("invalid_event_record") }
}

@Serializable
data class EventRecord(
    @SerialName("protocol_version") val protocolVersion: Int,
    @SerialName("crypto_profile") val cryptoProfile: Int,
    @SerialName("event_id") val eventId: String,
    @SerialName("space_id") val spaceId: String,
    @SerialName("key_epoch") val keyEpoch: Long,
    @SerialName("sender_device_id") val senderDeviceId: String,
    @SerialName("sender_seq") val senderSeq: Long,
    @SerialName("sync_key") val syncKey: String,
    @SerialName("op_type") val opType: String,
    @SerialName("source_revision") val sourceRevision: String,
    @SerialName("created_at") val createdAt: String,
    val envelope: String,
    @SerialName("envelope_sha256") val envelopeSha256: String,
) {
    fun identity() = EventIdentity(spaceId, keyEpoch, eventId, syncKey, opType, senderDeviceId, senderSeq, sourceRevision, createdAt)
    fun validateOuter(): ByteArray {
        require(protocolVersion == 2 && cryptoProfile == 1) { "unsupported_protocol_version" }
        OperationType.parse(opType)
        require(ProtocolValidation.uuidV7(eventId) && ProtocolValidation.uuidV4or7(spaceId) && ProtocolValidation.uuidV4(senderDeviceId)) { "invalid_event_record" }
        require(ProtocolValidation.uuidV4or7(syncKey) && ProtocolValidation.uuidV7(sourceRevision)) { "invalid_event_record" }
        require(keyEpoch in 1..Int.MAX_VALUE && senderSeq >= 1) { "invalid_event_record" }
        ProtocolTime.requireValid(createdAt)
        require(envelopeSha256.matches(Regex("[0-9a-f]{64}"))) { "invalid_event_record" }
        val bytes = ProtocolCrypto.decodeBase64Url(envelope)
        require(bytes.size in 30..MAX_ENVELOPE_BYTES && ProtocolCrypto.sha256Hex(bytes) == envelopeSha256) { "invalid_envelope" }
        require(ProtocolJson.codec.encodeToString(this).toByteArray().size <= MAX_EVENT_JSON_BYTES) { "event_too_large" }
        return bytes
    }
}

@Serializable
data class EventAck(
    @SerialName("protocol_version") val protocolVersion: Int,
    @SerialName("event_id") val eventId: String,
    @SerialName("sender_device_id") val senderDeviceId: String,
    @SerialName("sender_seq") val senderSeq: Long,
    @SerialName("sync_key") val syncKey: String,
    @SerialName("source_revision") val sourceRevision: String,
    val route: String,
    val status: String,
    @SerialName("committed_at") val committedAt: String,
    @SerialName("hub_seq") val hubSeq: Long? = null,
    @SerialName("peer_device_id") val peerDeviceId: String? = null,
) {
    fun validate() {
        require(protocolVersion == 2 && ProtocolValidation.uuidV7(eventId) && ProtocolValidation.uuidV4(senderDeviceId))
        require(senderSeq >= 1 && ProtocolValidation.uuidV4or7(syncKey) && ProtocolValidation.uuidV7(sourceRevision))
        require(route in setOf("hub_ingest", "hub_apply", "peer_lan") && status in setOf("committed", "already_committed"))
        ProtocolTime.requireValid(committedAt)
        when (route) {
            "hub_ingest" -> require(hubSeq != null && hubSeq >= 1 && peerDeviceId == null)
            "hub_apply" -> require(hubSeq != null && hubSeq >= 1 && peerDeviceId?.let(ProtocolValidation::uuidV4) == true)
            "peer_lan" -> require(hubSeq == null && peerDeviceId?.let(ProtocolValidation::uuidV4) == true)
        }
        require(ProtocolJson.codec.encodeToString(this).toByteArray().size <= 4096)
    }

    fun requireMatches(record: EventRecord, expectedRoute: String, expectedPeer: String? = null) {
        validate()
        require(
            eventId == record.eventId && senderDeviceId == record.senderDeviceId && senderSeq == record.senderSeq &&
                syncKey == record.syncKey && sourceRevision == record.sourceRevision && route == expectedRoute
        ) { "ack_identity_mismatch" }
        if (expectedPeer != null) require(peerDeviceId == expectedPeer) { "ack_peer_mismatch" }
    }
}

@Serializable
data class EventRejection(
    @SerialName("event_id") val eventId: String,
    @SerialName("sender_device_id") val senderDeviceId: String,
    @SerialName("sender_seq") val senderSeq: Long,
    val code: String,
    val message: String,
) {
    fun matches(record: EventRecord): Boolean = eventId == record.eventId && senderDeviceId == record.senderDeviceId && senderSeq == record.senderSeq
}

@Serializable
data class EventSubmitResponse(
    @SerialName("protocol_version") val protocolVersion: Int,
    val acks: List<EventAck>,
    val rejected: List<EventRejection>,
)

sealed interface BusinessPayload { val payloadVersion: Int }

@Serializable
data class UpsertItemPayload(@SerialName("payload_version") override val payloadVersion: Int, val item: ClipboardWireItem) : BusinessPayload

@Serializable
data class UpdateMetaPayload(
    @SerialName("payload_version") override val payloadVersion: Int,
    @SerialName("updated_by_device_id") val updatedByDeviceId: String,
    @SerialName("meta_updated_at") val metaUpdatedAt: String,
    val changes: MetaChanges,
) : BusinessPayload

@Serializable
data class DeleteItemPayload(
    @SerialName("payload_version") override val payloadVersion: Int,
    @SerialName("updated_by_device_id") val updatedByDeviceId: String,
    @SerialName("meta_updated_at") val metaUpdatedAt: String,
    @SerialName("deleted_at") val deletedAt: String,
) : BusinessPayload

@Serializable
data class GroupPayload(
    @SerialName("payload_version") override val payloadVersion: Int,
    val group: GroupWire,
    @SerialName("deleted_at") val deletedAt: String? = null,
) : BusinessPayload

@Serializable
data class LegacyDeleteGroupPayload(
    @SerialName("payload_version") override val payloadVersion: Int,
    @SerialName("group_id") val groupId: String,
    @SerialName("updated_by_device_id") val updatedByDeviceId: String,
    @SerialName("updated_at") val updatedAt: String,
    @SerialName("deleted_at") val deletedAt: String,
) : BusinessPayload

object NullAsZeroNonNegativeIntSerializer : KSerializer<Int> {
    override val descriptor: SerialDescriptor = PrimitiveSerialDescriptor("NonNegativeInt", PrimitiveKind.INT)

    override fun serialize(encoder: Encoder, value: Int) {
        require(value >= 0) { "negative_integer" }
        encoder.encodeInt(value)
    }

    override fun deserialize(decoder: Decoder): Int {
        val value = if (decoder is JsonDecoder) {
            when (val element = decoder.decodeJsonElement()) {
                JsonNull -> 0
                is JsonPrimitive -> {
                    require(!element.isString) { "invalid_integer" }
                    element.intOrNull ?: error("invalid_integer")
                }
                else -> error("invalid_integer")
            }
        } else decoder.decodeInt()
        require(value >= 0) { "negative_integer" }
        return value
    }
}

object NullAsZeroNonNegativeLongSerializer : KSerializer<Long> {
    override val descriptor: SerialDescriptor = PrimitiveSerialDescriptor("NonNegativeLong", PrimitiveKind.LONG)

    override fun serialize(encoder: Encoder, value: Long) {
        require(value >= 0) { "negative_integer" }
        encoder.encodeLong(value)
    }

    override fun deserialize(decoder: Decoder): Long {
        val value = if (decoder is JsonDecoder) {
            when (val element = decoder.decodeJsonElement()) {
                JsonNull -> 0L
                is JsonPrimitive -> {
                    require(!element.isString) { "invalid_integer" }
                    element.longOrNull ?: error("invalid_integer")
                }
                else -> error("invalid_integer")
            }
        } else decoder.decodeLong()
        require(value >= 0) { "negative_integer" }
        return value
    }
}

sealed interface SparseField<out T> {
    data object Absent : SparseField<Nothing>
    data object Null : SparseField<Nothing>
    data class Value<T>(val value: T) : SparseField<T>
}

@Serializable(with = MetaChangesSerializer::class)
data class MetaChanges(
    val isFavorite: SparseField<Boolean> = SparseField.Absent,
    val isPinned: SparseField<Boolean> = SparseField.Absent,
    val isSensitive: SparseField<Boolean> = SparseField.Absent,
    val note: SparseField<String> = SparseField.Absent,
    val groupId: SparseField<String> = SparseField.Absent,
) {
    fun isEmpty(): Boolean = listOf(isFavorite, isPinned, isSensitive, note, groupId).all { it === SparseField.Absent }
}

object MetaChangesSerializer : KSerializer<MetaChanges> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("MetaChanges")

    override fun serialize(encoder: Encoder, value: MetaChanges) {
        require(!value.isEmpty()) { "empty_meta_changes" }
        val json = encoder as? JsonEncoder ?: error("json_required")
        json.encodeJsonElement(buildJsonObject {
            putSparseBoolean("is_favorite", value.isFavorite)
            putSparseBoolean("is_pinned", value.isPinned)
            putSparseBoolean("is_sensitive", value.isSensitive)
            putSparseString("note", value.note)
            putSparseString("group_id", value.groupId)
        })
    }

    override fun deserialize(decoder: Decoder): MetaChanges {
        val json = decoder as? JsonDecoder ?: error("json_required")
        val objectValue = json.decodeJsonElement() as? JsonObject ?: error("invalid_meta_changes")
        val allowed = setOf("is_favorite", "is_pinned", "is_sensitive", "note", "group_id", "use_count")
        require(objectValue.isNotEmpty() && objectValue.keys.all { it in allowed }) { "invalid_meta_changes" }
        objectValue["use_count"]?.let { element ->
            val primitive = element as? JsonPrimitive ?: error("invalid_meta_changes")
            require(!primitive.isString && primitive.intOrNull?.let { it >= 0 } == true) { "invalid_meta_changes" }
        }
        fun boolean(name: String): SparseField<Boolean> = when (val element = objectValue[name]) {
            null -> SparseField.Absent
            JsonNull -> error("invalid_meta_changes")
            else -> SparseField.Value((element as? JsonPrimitive)?.booleanOrNull ?: error("invalid_meta_changes"))
        }
        fun string(name: String): SparseField<String> = when (val element = objectValue[name]) {
            null -> SparseField.Absent
            JsonNull -> SparseField.Null
            else -> {
                val primitive = element as? JsonPrimitive ?: error("invalid_meta_changes")
                require(primitive.isString) { "invalid_meta_changes" }
                SparseField.Value(primitive.content)
            }
        }
        return MetaChanges(boolean("is_favorite"), boolean("is_pinned"), boolean("is_sensitive"), string("note"), string("group_id"))
    }

    private fun kotlinx.serialization.json.JsonObjectBuilder.putSparseBoolean(name: String, field: SparseField<Boolean>) = when (field) {
        SparseField.Absent -> Unit
        SparseField.Null -> error("invalid_meta_changes")
        is SparseField.Value -> put(name, field.value)
    }

    private fun kotlinx.serialization.json.JsonObjectBuilder.putSparseString(name: String, field: SparseField<String>) = when (field) {
        SparseField.Absent -> Unit
        SparseField.Null -> put(name, JsonNull)
        is SparseField.Value -> put(name, field.value)
    }
}

abstract class NullAsDefaultColorSerializer(private val fallback: String) : KSerializer<String> {
    override val descriptor: SerialDescriptor = PrimitiveSerialDescriptor("HexColor", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: String) = encoder.encodeString(value)

    override fun deserialize(decoder: Decoder): String = if (decoder is JsonDecoder) {
        when (val element = decoder.decodeJsonElement()) {
            JsonNull -> fallback
            is JsonPrimitive -> {
                require(element.isString) { "invalid_color" }
                element.content
            }
            else -> error("invalid_color")
        }
    } else decoder.decodeString()
}

object AccentStartColorSerializer : NullAsDefaultColorSerializer("#5B8DEF")
object AccentEndColorSerializer : NullAsDefaultColorSerializer("#3D6CE0")

@Serializable
data class SourceAppWire(
    val id: String, val name: String,
    @SerialName("icon_hash") val iconHash: String? = null,
    @SerialName("accent_start") @Serializable(with = AccentStartColorSerializer::class) val accentStart: String = "#5B8DEF",
    @SerialName("accent_end") @Serializable(with = AccentEndColorSerializer::class) val accentEnd: String = "#3D6CE0",
) {
    fun toEntity(platform: String, now: String) = ClipboardAppEntity(id, name, iconHash, accentStart, accentEnd, platform, now, now)
    companion object { fun from(entity: ClipboardAppEntity?) = entity?.let { SourceAppWire(it.id, it.name, it.iconHash, it.accentStart ?: "#5B8DEF", it.accentEnd ?: "#3D6CE0") } }
}

@Serializable
data class BlobWire(
    @SerialName("blob_id") val blobId: String,
    @SerialName("plaintext_sha256_hex") val plaintextSha256Hex: String,
    @SerialName("plaintext_bytes") val plaintextBytes: Long,
    @SerialName("chunk_size") val chunkSize: Int,
    @SerialName("chunk_count") val chunkCount: Int,
    @SerialName("is_zip") val isZip: Boolean,
)

@Serializable
data class ClipboardWireItem(
    val id: String,
    val kind: String,
    @SerialName("sub_kind") val subKind: String? = null,
    @SerialName("group_id") val groupId: String? = null,
    @SerialName("source_app") val sourceApp: SourceAppWire? = null,
    @SerialName("content_device_id") val contentDeviceId: String,
    @SerialName("content_device_name") val contentDeviceName: String,
    @SerialName("updated_by_device_id") val updatedByDeviceId: String,
    val content: String,
    @SerialName("search_text") val searchText: String? = null,
    @SerialName("rich_content") val richContent: String? = null,
    @SerialName("content_hash") val contentHash: String,
    @SerialName("perceptual_hash") val perceptualHash: String? = null,
    val summary: String,
    @SerialName("text_char_count") @Serializable(with = NullAsZeroNonNegativeIntSerializer::class) val textCharCount: Int,
    @SerialName("file_types") val fileTypes: String? = null,
    @SerialName("size_bytes") @Serializable(with = NullAsZeroNonNegativeLongSerializer::class) val sizeBytes: Long,
    val width: Int? = null,
    val height: Int? = null,
    val blob: BlobWire? = null,
    @SerialName("use_count") val useCount: Int = 0,
    @SerialName("is_favorite") val isFavorite: Boolean = false,
    @SerialName("is_pinned") val isPinned: Boolean = false,
    @SerialName("is_sensitive") val isSensitive: Boolean = false,
    val note: String? = null,
    val platform: String,
    @SerialName("created_at") val createdAt: String,
    @SerialName("updated_at") val updatedAt: String,
    @SerialName("meta_updated_at") val metaUpdatedAt: String,
    @SerialName("deleted_at") val deletedAt: String? = null,
) {
    fun validate(syncKey: String, sourceRevision: String, localContent: String? = null): ClipboardItemEntity {
        require(ProtocolValidation.uuidV4or7(id) && id == syncKey && ProtocolValidation.uuidV7(sourceRevision))
        require(kind in setOf("text", "image", "files") && platform in setOf("macos", "windows", "android"))
        require(subKind == null || subKind in setOf("html", "rtf", "url", "email", "color", "path"))
        require(if (kind == "text" && subKind in setOf("html", "rtf")) !richContent.isNullOrEmpty() else richContent == null)
        require(ProtocolValidation.uuidV4(contentDeviceId) && ProtocolValidation.uuidV4(updatedByDeviceId))
        require(contentDeviceName.codePointCount(0, contentDeviceName.length) <= 80)
        require(groupId == null || ProtocolValidation.uuidV4or7(groupId))
        require(ProtocolValidation.lowerHex(contentHash, 32) && (perceptualHash == null || ProtocolValidation.lowerHex(perceptualHash, 32)))
        require(textCharCount >= 0 && (kind == "text" || textCharCount == 0) && sizeBytes >= 0 && useCount >= 0 && (width == null || width > 0) && (height == null || height > 0))
        val boundedFields = listOf(content, searchText, richContent, note).map { it?.toByteArray()?.size ?: 0 }
        require(boundedFields.all { it <= 512 * 1024 } && boundedFields.sum() <= MAX_DECRYPTED_EVENT_BYTES)
        listOf(createdAt, updatedAt, metaUpdatedAt).forEach(ProtocolTime::requireValid)
        deletedAt?.let(ProtocolTime::requireValid)
        sourceApp?.let {
            require(it.id.isNotBlank() && it.id.toByteArray().size <= 255 && it.name.isNotBlank() && it.name.codePointCount(0, it.name.length) <= 80)
            require(it.iconHash == null || ProtocolValidation.lowerHex(it.iconHash, 32))
            require(ProtocolValidation.hexColor(it.accentStart) && ProtocolValidation.hexColor(it.accentEnd))
        }
        blob?.let {
            val expected = if (it.plaintextBytes == 0L) 1 else ((it.plaintextBytes - 1) / BLOB_CHUNK_BYTES + 1).toInt()
            require(it.plaintextBytes >= 0 && it.chunkSize == BLOB_CHUNK_BYTES && it.chunkCount == expected && it.chunkCount in 1..1_000_000)
            require(ProtocolValidation.lowerHex(it.blobId, 32) && ProtocolValidation.lowerHex(it.plaintextSha256Hex, 32))
            require(!it.isZip || kind == "files")
        }
        return ClipboardItemEntity(id, syncKey, kind, subKind, groupId, sourceApp?.id, sourceRevision,
            contentDeviceId, contentDeviceName, updatedByDeviceId, localContent ?: content, richContent, contentHash,
            perceptualHash, summary, textCharCount, searchText, fileTypes, sizeBytes, width, height, null,
            useCount, isFavorite, isPinned, isSensitive, note, blob?.blobId, if (blob == null) null else "downloading",
            platform, createdAt, updatedAt, metaUpdatedAt, deletedAt)
    }
    companion object {
        fun from(entity: ClipboardItemEntity, sourceApp: ClipboardAppEntity?, blob: BlobWire?, contentOverride: String? = null) = ClipboardWireItem(
            entity.id, entity.kind, entity.subKind, entity.groupId, SourceAppWire.from(sourceApp),
            entity.contentDeviceId, entity.contentDeviceName, entity.updatedByDeviceId,
            contentOverride ?: if (entity.kind == "text") entity.content else if (blob != null) "附件" else "图片",
            entity.searchText, entity.richContent, entity.contentHash, entity.perceptualHash, entity.summary.orEmpty(),
            entity.textCharCount ?: 0, entity.fileTypes, entity.sizeBytes ?: 0, entity.width, entity.height, blob,
            entity.useCount, entity.isFavorite, entity.isPinned, entity.isSensitive, entity.note,
            entity.platform, entity.createdAt, entity.updatedAt, entity.metaUpdatedAt, entity.deletedAt)
    }
}

@Serializable
data class GroupWire(
    val id: String, val name: String, val icon: String,
    @SerialName("is_hidden") val isHidden: Boolean,
    @SerialName("sort_order") val sortOrder: Int,
    @SerialName("created_at") val createdAt: String,
    @SerialName("updated_at") val updatedAt: String,
    @SerialName("deleted_at") val deletedAt: String? = null,
) {
    fun toEntity(): ClipboardGroupEntity {
        require(ProtocolValidation.uuidV4or7(id) && name.isNotBlank() && name.codePointCount(0, name.length) <= 80)
        require(icon.isNotBlank() && icon.toByteArray().size <= 255 && sortOrder >= 0)
        ProtocolTime.requireValid(createdAt); ProtocolTime.requireValid(updatedAt); deletedAt?.let(ProtocolTime::requireValid)
        return ClipboardGroupEntity(id, name, icon, isHidden, sortOrder, createdAt, updatedAt, deletedAt)
    }
    companion object { fun from(value: ClipboardGroupEntity) = GroupWire(value.id, value.name, value.icon, value.isHidden, value.sortOrder, value.createdAt, value.updatedAt, value.deletedAt) }
}

object ProtocolPayloadCodec {
    fun encode(type: OperationType, payload: BusinessPayload): ByteArray {
        require(payload.payloadVersion == 2 && payload !is LegacyDeleteGroupPayload && matches(type, payload)) { "invalid_event_payload" }
        return when (payload) {
            is UpsertItemPayload -> ProtocolJson.codec.encodeToString(payload)
            is UpdateMetaPayload -> ProtocolJson.codec.encodeToString(payload)
            is DeleteItemPayload -> ProtocolJson.codec.encodeToString(payload)
            is GroupPayload -> ProtocolJson.codec.encodeToString(payload)
            is LegacyDeleteGroupPayload -> throw ProtocolFailure("invalid_event_payload")
        }.toByteArray()
    }
    fun decode(type: OperationType, bytes: ByteArray): BusinessPayload = try {
        val payload: BusinessPayload = when (type) {
            OperationType.UPSERT_ITEM -> ProtocolJson.codec.decodeFromString<UpsertItemPayload>(bytes.decodeToString())
            OperationType.UPDATE_META -> ProtocolJson.codec.decodeFromString<UpdateMetaPayload>(bytes.decodeToString())
            OperationType.DELETE_ITEM -> ProtocolJson.codec.decodeFromString<DeleteItemPayload>(bytes.decodeToString())
            OperationType.UPSERT_GROUP -> ProtocolJson.codec.decodeFromString<GroupPayload>(bytes.decodeToString())
            OperationType.DELETE_GROUP -> decodeDeleteGroup(bytes.decodeToString())
        }
        require(payload.payloadVersion == 2 && matches(type, payload)); payload
    } catch (_: Throwable) { throw ProtocolFailure("invalid_event_payload") }
    private fun matches(type: OperationType, payload: BusinessPayload): Boolean = when (type) {
        OperationType.UPSERT_ITEM -> payload is UpsertItemPayload
        OperationType.UPDATE_META -> payload is UpdateMetaPayload
        OperationType.DELETE_ITEM -> payload is DeleteItemPayload
        OperationType.UPSERT_GROUP -> payload is GroupPayload && payload.deletedAt == null && payload.group.deletedAt == null
        OperationType.DELETE_GROUP ->
            (payload is GroupPayload && payload.deletedAt != null && payload.group.deletedAt == payload.deletedAt &&
                payload.group.updatedAt == payload.deletedAt) ||
                (payload is LegacyDeleteGroupPayload && payload.updatedAt == payload.deletedAt)
    }

    private fun decodeDeleteGroup(value: String): BusinessPayload {
        val root = ProtocolJson.codec.parseToJsonElement(value) as? JsonObject ?: error("invalid_event_payload")
        if ("group" in root) return ProtocolJson.codec.decodeFromString<GroupPayload>(value)
        require(root.keys == setOf("payload_version", "group_id", "updated_by_device_id", "updated_at", "deleted_at"))
        fun string(name: String): String {
            val primitive = root[name] as? JsonPrimitive ?: error("invalid_event_payload")
            require(primitive.isString)
            return primitive.content
        }
        val payloadVersion = (root["payload_version"] as? JsonPrimitive)?.intOrNull ?: error("invalid_event_payload")
        return LegacyDeleteGroupPayload(
            payloadVersion,
            string("group_id"),
            string("updated_by_device_id"),
            string("updated_at"),
            string("deleted_at"),
        ).also {
            require(ProtocolValidation.uuidV4or7(it.groupId) && ProtocolValidation.uuidV4(it.updatedByDeviceId))
            ProtocolTime.requireValid(it.updatedAt)
            ProtocolTime.requireValid(it.deletedAt)
            require(it.updatedAt == it.deletedAt)
        }
    }
}

object ProtocolValidation {
    private val uuid = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-[47][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
    private val uuid4 = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
    private val uuid7 = Regex("^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
    fun canonicalUuid(value: String) = uuid.matches(value)
    fun uuidV4(value: String) = uuid4.matches(value)
    fun uuidV4or7(value: String) = uuid.matches(value)
    fun uuidV7(value: String) = uuid7.matches(value)
    fun lowerHex(value: String, bytes: Int) = value.length == bytes * 2 && value.all { it in '0'..'9' || it in 'a'..'f' }
    fun hexColor(value: String) = Regex("^#[0-9A-Fa-f]{6}$").matches(value)
}

object ProtocolJson { val codec = Json { ignoreUnknownKeys = true; explicitNulls = true; encodeDefaults = true } }
