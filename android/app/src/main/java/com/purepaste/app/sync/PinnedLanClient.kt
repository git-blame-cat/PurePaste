package com.purepaste.app.sync

import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.TlsIdentityStore
import okhttp3.CertificatePinner
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.HttpUrl.Companion.toHttpUrl
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

class PinnedLanClient(private val identity: TlsIdentityStore) {
    fun client(host: String, spkiBase64Url: String): OkHttpClient {
        val digest = com.purepaste.app.crypto.ProtocolCrypto.decodeBase64Url(spkiBase64Url)
        require(digest.size == 32)
        val trust = object : X509TrustManager {
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
        }
        val ssl = SSLContext.getInstance("TLS").apply { init(identity.clientKeyManagers(), arrayOf(trust), SecureRandom()) }
        val pin = "sha256/${Base64.getEncoder().encodeToString(digest)}"
        return OkHttpClient.Builder()
            .sslSocketFactory(ssl.socketFactory, trust)
            .hostnameVerifier { requested, _ -> requested == host }
            .certificatePinner(CertificatePinner.Builder().add(host, pin).build())
            .connectTimeout(10, TimeUnit.SECONDS).readTimeout(30, TimeUnit.SECONDS).writeTimeout(30, TimeUnit.SECONDS)
            .build()
    }

    fun request(
        client: OkHttpClient, method: String, url: String, deviceId: String, spaceId: String,
        keyEpoch: Long, keys: DerivedKeys, body: ByteArray? = null, lanPort: Int? = null,
        extraHeaders: Map<String, String> = emptyMap(), contentType: String = "application/json",
    ): Response {
        require(url.startsWith("https://"))
        val parsed = url.toHttpUrl()
        val target = parsed.encodedPath + (parsed.encodedQuery?.let { "?$it" } ?: "")
        val timestamp = (System.currentTimeMillis() / 1000).toString()
        val builder = Request.Builder().url(parsed)
            .header("X-PurePaste-Protocol", "2").header("X-Device-Id", deviceId)
            .header("X-Space-Id", spaceId).header("X-Key-Epoch", keyEpoch.toString())
            .header("X-Timestamp", timestamp)
            .header("X-Lan-Signature", ProtocolCrypto.lanSignature(method, target, timestamp, deviceId, spaceId, keyEpoch, keys.lanAuthKey))
        if (lanPort != null) builder.header("X-Lan-Port", lanPort.toString())
        extraHeaders.forEach(builder::header)
        val requestBody = body?.toRequestBody(contentType.toMediaType())
        builder.method(method, requestBody)
        return client.newCall(builder.build()).execute()
    }
}
