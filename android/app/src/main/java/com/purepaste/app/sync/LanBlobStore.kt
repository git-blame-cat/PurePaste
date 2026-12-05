package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import org.json.JSONObject
import java.io.File
import java.nio.file.Files

class LanBlobStore(private val root: File, private val maxBytes: Long = 20L * 1024 * 1024 * 1024) {
    init { root.mkdirs() }

    @Synchronized fun handle(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse? {
        val match = Regex("^/v2/blobs/([0-9a-f]{64})(?:/chunks/([0-9]+)|/complete)?$").matchEntire(request.path) ?: return null
        val blobId = match.groupValues[1]; val index = match.groupValues[2].toIntOrNull()
        val directory = File(root, blobId).apply { mkdirs() }
        val frozen = File(directory, "complete.json")
        return when {
            request.method == "HEAD" && index == null && !request.path.endsWith("/complete") -> head(directory, frozen)
            request.method == "PUT" && index != null -> put(request, directory, frozen, index)
            request.method == "GET" && index != null -> get(request, directory, index)
            request.method == "POST" && request.path.endsWith("/complete") -> complete(request, directory, frozen, peer)
            else -> ProtocolValidator.error(404, "route_not_found")
        }
    }

    private fun head(directory: File, frozen: File): LanHttpResponse {
        if (frozen.exists()) {
            val manifest = JSONObject(frozen.readText())
            return LanHttpResponse(200, headers = mapOf("X-Chunk-Count" to manifest.getInt("chunk_count").toString(), "X-Ciphertext-Length" to manifest.getLong("ciphertext_total_bytes").toString(), "X-Manifest-Sha256" to ProtocolCrypto.sha256Hex(frozen.readBytes())))
        }
        val values = directory.listFiles { file -> file.extension == "chunk" }?.mapNotNull { it.nameWithoutExtension.toIntOrNull() }?.toSet().orEmpty()
        if (values.isEmpty()) return ProtocolValidator.error(404, "blob_not_found")
        return LanHttpResponse(206, headers = mapOf("X-Uploaded-Ranges" to RangeCodec.encode(values)))
    }

    private fun put(request: LanHttpRequest, directory: File, frozen: File, index: Int): LanHttpResponse {
        if (frozen.exists()) return ProtocolValidator.error(409, "blob_frozen")
        val expectedHash = request.header("X-Chunk-Sha256") ?: throw ProtocolFailure("missing_chunk_sha256")
        val expectedLength = request.header("X-Chunk-Length")?.toIntOrNull() ?: throw ProtocolFailure("missing_chunk_length")
        val count = request.header("X-Chunk-Count")?.toIntOrNull() ?: throw ProtocolFailure("missing_chunk_count")
        require(count in 1..1_000_000 && index in 0 until count && expectedLength in 30..(BLOB_CHUNK_BYTES + 30))
        require(expectedLength == request.body.size && ProtocolValidation.lowerHex(expectedHash, 32) && expectedHash == ProtocolCrypto.sha256Hex(request.body))
        require(usedBytes() + request.body.size <= maxBytes) { "quota_exceeded" }
        val target = File(directory, "$index.chunk")
        val digest = File(directory, "$index.sha256")
        if (target.exists()) return if (target.length() == expectedLength.toLong() && digest.readText() == expectedHash) LanHttpResponse(204) else ProtocolValidator.error(409, "chunk_conflict")
        val temporary = File(directory, ".$index.${System.nanoTime()}.tmp")
        temporary.writeBytes(request.body)
        check(temporary.renameTo(target)); digest.writeText(expectedHash)
        return LanHttpResponse(201)
    }

    private fun get(request: LanHttpRequest, directory: File, index: Int): LanHttpResponse {
        val target = File(directory, "$index.chunk")
        if (!target.exists()) return ProtocolValidator.error(404, "chunk_not_found")
        val bytes = target.readBytes()
        return LanHttpResponse(200, bytes, "application/octet-stream", mapOf("X-Chunk-Length" to bytes.size.toString(), "X-Chunk-Sha256" to ProtocolCrypto.sha256Hex(bytes)))
    }

    private fun complete(request: LanHttpRequest, directory: File, frozen: File, peer: AuthenticatedPeer): LanHttpResponse {
        if (frozen.exists()) return LanHttpResponse(200, frozen.readBytes())
        val json = JSONObject(request.body.decodeToString()); require(json.getInt("protocol_version") == 2)
        require(json.getString("space_id") == peer.spaceId && json.getLong("key_epoch") == peer.keyEpoch)
        val count = json.getInt("chunk_count"); val declaredTotal = json.getLong("ciphertext_total_bytes")
        require(count in 1..1_000_000 && declaredTotal >= 30L * count)
        val chunks = json.getJSONArray("chunks"); require(chunks.length() == count)
        var actualTotal = 0L
        for (index in 0 until count) {
            val expected = chunks.getJSONObject(index); require(expected.getInt("index") == index)
            val file = File(directory, "$index.chunk"); require(file.isFile)
            val expectedLength = expected.getLong("length"); val expectedHash = expected.getString("sha256")
            require(expectedLength in 30..(BLOB_CHUNK_BYTES + 30).toLong() && ProtocolValidation.lowerHex(expectedHash, 32))
            require(file.length() == expectedLength && ProtocolCrypto.sha256Hex(file.readBytes()) == expectedHash)
            actualTotal = Math.addExact(actualTotal, file.length())
        }
        require(actualTotal == declaredTotal)
        val normalized = JSONObject().put("protocol_version", 2).put("chunk_count", count).put("ciphertext_total_bytes", actualTotal).put("chunks", chunks).toString().toByteArray()
        val temporary = File(directory, ".complete.tmp"); temporary.writeBytes(normalized); check(temporary.renameTo(frozen))
        return LanHttpResponse(200, normalized)
    }

    private fun usedBytes(): Long = Files.walk(root.toPath()).use { paths -> paths.filter(Files::isRegularFile).mapToLong { Files.size(it) }.sum() }
}
