package com.purepaste.app.sync

import com.purepaste.app.crypto.DerivedKeys
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import org.json.JSONArray
import org.json.JSONObject

class SignedLanBlobTransport(
    private val pinned: PinnedLanClient,
    private val client: OkHttpClient,
    private val baseUrl: String,
    private val deviceId: String,
    private val spaceId: String,
    private val keyEpoch: Long,
    private val keys: DerivedKeys,
    private val localPort: Int,
) : BlobTransport {
    override suspend fun head(blobId: String): BlobHead = withContext(Dispatchers.IO) {
        pinned.request(client, "HEAD", "$baseUrl/v2/blobs/$blobId", deviceId, spaceId, keyEpoch, keys, lanPort = localPort).use {
            when (it.code) {
                200 -> BlobHead(true, emptySet())
                206 -> BlobHead(false, RangeCodec.decode(it.header("X-Uploaded-Ranges").orEmpty()))
                404 -> BlobHead(false, emptySet())
                else -> throw ProtocolFailure("lan_blob_head_${it.code}")
            }
        }
    }
    override suspend fun putChunk(blobId: String, chunk: BlobChunkManifest, chunkCount: Int, bytes: ByteArray) = withContext(Dispatchers.IO) {
        val headers = mapOf("X-Chunk-Sha256" to chunk.sha256, "X-Chunk-Length" to chunk.length.toString(), "X-Chunk-Count" to chunkCount.toString())
        pinned.request(client, "PUT", "$baseUrl/v2/blobs/$blobId/chunks/${chunk.index}", deviceId, spaceId, keyEpoch, keys, bytes, localPort, headers, "application/octet-stream").use {
            if (!it.isSuccessful) throw ProtocolFailure("lan_blob_put_${it.code}")
        }
    }
    override suspend fun getChunk(blobId: String, chunk: BlobChunkManifest): ByteArray = withContext(Dispatchers.IO) {
        pinned.request(client, "GET", "$baseUrl/v2/blobs/$blobId/chunks/${chunk.index}", deviceId, spaceId, keyEpoch, keys, lanPort = localPort).use {
            if (!it.isSuccessful) throw ProtocolFailure("lan_blob_get_${it.code}"); it.body?.bytes() ?: throw ProtocolFailure("empty_chunk")
        }
    }
    override suspend fun getChunk(blobId: String, index: Int): DownloadedBlobChunk = withContext(Dispatchers.IO) {
        pinned.request(client, "GET", "$baseUrl/v2/blobs/$blobId/chunks/$index", deviceId, spaceId, keyEpoch, keys, lanPort = localPort).use {
            if (!it.isSuccessful) throw ProtocolFailure("lan_blob_get_${it.code}")
            val bytes = it.body?.bytes() ?: throw ProtocolFailure("empty_chunk")
            val length = it.header("X-Chunk-Length")?.toIntOrNull() ?: throw ProtocolFailure("missing_chunk_length")
            val hash = it.header("X-Chunk-Sha256")?.takeIf { value -> ProtocolValidation.lowerHex(value, 32) }
                ?: throw ProtocolFailure("missing_chunk_sha256")
            DownloadedBlobChunk(bytes, length, hash)
        }
    }
    override suspend fun complete(blobId: String, chunks: List<BlobChunkManifest>, ciphertextBytes: Long) = withContext(Dispatchers.IO) {
        val list = JSONArray(); chunks.forEach { list.put(JSONObject().put("index", it.index).put("length", it.length).put("sha256", it.sha256)) }
        val body = JSONObject().put("protocol_version", 2).put("space_id", spaceId).put("key_epoch", keyEpoch)
            .put("chunk_count", chunks.size).put("ciphertext_total_bytes", ciphertextBytes).put("chunks", list).toString().toByteArray()
        pinned.request(client, "POST", "$baseUrl/v2/blobs/$blobId/complete", deviceId, spaceId, keyEpoch, keys, body, localPort).use {
            if (!it.isSuccessful) throw ProtocolFailure("lan_blob_complete_${it.code}")
        }
    }
}
