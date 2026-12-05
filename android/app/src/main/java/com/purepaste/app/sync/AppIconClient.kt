package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

class AppIconClient {
    fun encrypt(png: ByteArray, spaceId: String, keyEpoch: Long, encKey: ByteArray): Pair<String, ByteArray> {
        require(png.isNotEmpty() && png.size <= 131_042)
        val hash = ProtocolCrypto.sha256Hex(png)
        return hash to ProtocolCrypto.seal(png, encKey, ProtocolCrypto.appIconAad(spaceId, keyEpoch, hash))
    }

    fun decrypt(envelope: ByteArray, expectedHash: String, spaceId: String, keyEpoch: Long, encKey: ByteArray): ByteArray {
        require(envelope.size in 30..131_072)
        val (png, flags) = ProtocolCrypto.open(envelope, encKey) { ProtocolCrypto.appIconAad(spaceId, keyEpoch, expectedHash) }
        require(flags.toInt() == 0 && ProtocolCrypto.sha256Hex(png) == expectedHash)
        return png
    }

    fun put(client: OkHttpClient, baseUrl: String, iconHash: String, envelope: ByteArray, headers: Map<String, String>) {
        val request = Request.Builder().url(baseUrl.trimEnd('/') + "/v2/assets/app-icon/$iconHash")
            .put(envelope.toRequestBody("application/octet-stream".toMediaType())).apply { headers.forEach(::header) }.build()
        client.newCall(request).execute().use { if (!it.isSuccessful) throw ProtocolFailure("icon_put_${it.code}") }
    }

    fun get(client: OkHttpClient, baseUrl: String, iconHash: String, headers: Map<String, String>): ByteArray {
        val request = Request.Builder().url(baseUrl.trimEnd('/') + "/v2/assets/app-icon/$iconHash").get().apply { headers.forEach(::header) }.build()
        return client.newCall(request).execute().use { response ->
            if (!response.isSuccessful) throw ProtocolFailure("icon_get_${response.code}")
            val bytes = response.body?.bytes() ?: throw ProtocolFailure("empty_icon")
            require(bytes.size in 30..131_072); bytes
        }
    }
}
