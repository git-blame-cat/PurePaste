package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONArray
import org.json.JSONObject

class HttpBlobTransport(
    private val client: OkHttpClient,
    private val baseUrl: String,
    private val headers: () -> Map<String, String>,
    private val spaceId: String,
    private val keyEpoch: Long,
) : BlobTransport {
    override suspend fun head(blobId: String): BlobHead = withContext(Dispatchers.IO) {
        val response = client.newCall(builder("$baseUrl/v2/blobs/$blobId").head().build()).execute()
        response.use {
            when (it.code) {
                200 -> BlobHead(true, emptySet())
                206 -> BlobHead(false, RangeCodec.decode(it.header("X-Uploaded-Ranges").orEmpty()))
                404 -> BlobHead(false, emptySet())
                else -> throw ProtocolFailure("blob_head_${it.code}")
            }
        }
    }
    override suspend fun putChunk(blobId: String, chunk: BlobChunkManifest, chunkCount: Int, bytes: ByteArray) = withContext(Dispatchers.IO) {
        val request = builder("$baseUrl/v2/blobs/$blobId/chunks/${chunk.index}")
            .header("X-Chunk-Sha256", chunk.sha256).header("X-Chunk-Length", chunk.length.toString()).header("X-Chunk-Count", chunkCount.toString())
            .put(bytes.toRequestBody("application/octet-stream".toMediaType())).build()
        client.newCall(request).execute().use { if (!it.isSuccessful) throw ProtocolFailure("blob_put_${it.code}") }
    }
    override suspend fun getChunk(blobId: String, chunk: BlobChunkManifest): ByteArray = withContext(Dispatchers.IO) {
        client.newCall(builder("$baseUrl/v2/blobs/$blobId/chunks/${chunk.index}").get().build()).execute().use {
            if (!it.isSuccessful) throw ProtocolFailure("blob_get_${it.code}"); it.body?.bytes() ?: throw ProtocolFailure("empty_chunk")
        }
    }
    override suspend fun getChunk(blobId: String, index: Int): DownloadedBlobChunk = withContext(Dispatchers.IO) {
        client.newCall(builder("$baseUrl/v2/blobs/$blobId/chunks/$index").get().build()).execute().use {
            if (!it.isSuccessful) throw ProtocolFailure("blob_get_${it.code}")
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
        client.newCall(builder("$baseUrl/v2/blobs/$blobId/complete").post(body.toRequestBody("application/json".toMediaType())).build()).execute().use {
            if (!it.isSuccessful) throw ProtocolFailure("blob_complete_${it.code}")
        }
    }
    private fun builder(url: String): Request.Builder = Request.Builder().url(url).apply { headers().forEach(::header) }
}
