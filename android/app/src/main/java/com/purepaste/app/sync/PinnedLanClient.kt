package com.purepaste.app.sync

import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.TlsIdentityStore
import okhttp3.ConnectionPool
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.X509TrustManager

/** 在 TLS 握手阶段直接对叶证书公钥执行常量时间 SPKI SHA-256 强固定（LAN 与 Hub 共用）。 */
internal fun createSpkiPinnedSsl(
    spkiBase64Url: String,
    keyManagers: Array<KeyManager>? = null,
    invalidPinMessage: String = "invalid_spki_pin",
    missingCertMessage: String = "peer_certificate_missing",
    mismatchMessage: String = "tls_spki_pin_mismatch",
): Pair<SSLSocketFactory, X509TrustManager> {
    val expectedDigest = runCatching { ProtocolCrypto.decodeBase64Url(spkiBase64Url) }.getOrNull()
    require(expectedDigest != null && expectedDigest.size == 32) { invalidPinMessage }
    val trustManager = object : X509TrustManager {
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            val leaf = chain?.firstOrNull() ?: throw CertificateException(missingCertMessage)
            val actualDigest = ProtocolCrypto.sha256(leaf.publicKey.encoded)
            if (!ProtocolCrypto.constantTimeEquals(actualDigest, expectedDigest)) {
                throw CertificateException(mismatchMessage)
            }
        }
    }
    val sslFactory = SSLContext.getInstance("TLS").apply {
        init(keyManagers, arrayOf(trustManager), SecureRandom())
    }.socketFactory
    return sslFactory to trustManager
}

/** 共享底层 Dispatcher 与 ConnectionPool，并按 (host, spki) 复用 OkHttpClient，彻底消除线程池泄漏。 */
class PinnedLanClient(private val identity: TlsIdentityStore) {
    private val baseClient = OkHttpClient.Builder()
        // LAN 严格走 HTTP/1.1 Keep-Alive，显式锁定跳过 ALPN h2 试探，并扩大连接池支撑多路并发块传输
        .protocols(listOf(Protocol.HTTP_1_1))
        .connectionPool(ConnectionPool(8, 5, TimeUnit.MINUTES))
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(30, TimeUnit.SECONDS)
        .build()

    private val probeTrustAll = object : X509TrustManager {
        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
    }

    private val probeSslFactory by lazy {
        SSLContext.getInstance("TLS").apply {
            init(identity.clientKeyManagers(), arrayOf(probeTrustAll), SecureRandom())
        }.socketFactory
    }

    private val cacheLock = Any()
    private val clients = object : LinkedHashMap<String, OkHttpClient>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, OkHttpClient>?): Boolean = size > 16
    }

    // 共用连接池，只取消目标已不在本网段的请求。
    fun cancelRequestsTo(leftNetwork: (String) -> Boolean) {
        for (call in baseClient.dispatcher.runningCalls()) {
            if (leftNetwork(call.request().url.host)) call.cancel()
        }
        synchronized(cacheLock) {
            clients.keys.removeAll { leftNetwork(it.substringBefore('|')) }
        }
    }

    fun client(host: String, spkiBase64Url: String): OkHttpClient {
        val key = "$host|$spkiBase64Url"
        synchronized(cacheLock) {
            clients[key]?.let { return it }
        }
        val (sslFactory, pinningTrustManager) = createSpkiPinnedSsl(
            spkiBase64Url = spkiBase64Url,
            keyManagers = identity.clientKeyManagers(),
        )
        val created = baseClient.newBuilder()
            .sslSocketFactory(sslFactory, pinningTrustManager)
            .hostnameVerifier { requested, _ -> requested == host }
            .build()
        synchronized(cacheLock) {
            clients[key] = created
        }
        return created
    }

    /** 仅用于附近设备首次发起配对前读取对端叶证书 SPKI 指纹，后续所有配对请求立即强固定该指纹并通过 6 位 SAS 核验。 */
    fun probePeerSpki(host: String, port: Int): String {
        val raw = java.net.Socket()
        raw.connect(java.net.InetSocketAddress(host, port), 5_000)
        val ssl = probeSslFactory.createSocket(raw, host, port, true) as javax.net.ssl.SSLSocket
        return ssl.use { socket ->
            socket.soTimeout = 5_000
            socket.enabledProtocols = socket.supportedProtocols.filter { it == "TLSv1.2" || it == "TLSv1.3" }.toTypedArray()
            socket.startHandshake()
            val leaf = socket.session.peerCertificates.firstOrNull() as? X509Certificate
                ?: throw ProtocolFailure("peer_certificate_missing")
            ProtocolCrypto.base64Url(ProtocolCrypto.sha256(leaf.publicKey.encoded))
        }
    }

    /** 轻量级 2s 超时 /lan/v3/health 探活（复用 SPKI 强固定客户端与连接池），避免同网段存活对端因入站 TTL 过期误掉线。 */
    fun probeHealth(host: String, port: Int, spkiBase64Url: String, timeoutMs: Long = 2_000L): Boolean =
        probeHealthIdentity(host, port, spkiBase64Url, expectedDeviceId = null, timeoutMs = timeoutMs).first

    /** 2s 超时单播探测 /lan/v3/health：除 mTLS SPKI Pin 外额外核验 JSON device_id，返回 (是否命中, 最新设备名)。 */
    fun probeHealthIdentity(
        host: String,
        port: Int,
        spkiBase64Url: String,
        expectedDeviceId: String?,
        timeoutMs: Long = 2_000L,
    ): Pair<Boolean, String?> {
        val probeClient = client(host, spkiBase64Url).newBuilder()
            .connectTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .readTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .writeTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .callTimeout(timeoutMs, TimeUnit.MILLISECONDS)
            .build()
        val request = Request.Builder()
            .url("https://$host:$port/lan/v3/health")
            .header("X-PurePaste-Protocol", "3")
            .get()
            .build()
        return runCatching {
            probeClient.newCall(request).execute().use { resp ->
                if (resp.code != 200) return@use false to null
                val body = resp.body?.string().orEmpty()
                if (expectedDeviceId == null) return@use true to null
                val json = org.json.JSONObject(body)
                val did = json.optString("device_id", "")
                if (!did.equals(expectedDeviceId, ignoreCase = true)) return@use false to null
                val name = json.optString("device_name", "").trim().take(80).takeIf(String::isNotEmpty)
                true to name
            }
        }.getOrDefault(false to null)
    }

    fun request(
        client: OkHttpClient, method: String, url: String, deviceId: String, spaceId: String,
        keyEpoch: Long, keys: DerivedKeys, body: ByteArray? = null, lanPort: Int? = null,
        extraHeaders: Map<String, String> = emptyMap(), contentType: String = "application/json",
        onCallCreated: ((okhttp3.Call) -> Unit)? = null,
    ): Response {
        require(url.startsWith("https://"))
        val parsed = url.toHttpUrl()
        val target = parsed.encodedPath + (parsed.encodedQuery?.let { "?$it" } ?: "")
        val timestamp = (System.currentTimeMillis() / 1000).toString()
        val builder = Request.Builder().url(parsed)
            .header("X-PurePaste-Protocol", "3").header("X-Device-Id", deviceId)
            .header("X-Space-Id", spaceId).header("X-Key-Epoch", keyEpoch.toString())
            .header("X-Timestamp", timestamp)
            .header("X-Lan-Signature", ProtocolCrypto.lanSignature(method, target, timestamp, deviceId, spaceId, keyEpoch, keys.lanAuthKey))
        if (lanPort != null) builder.header("X-Lan-Port", lanPort.toString())
        extraHeaders.forEach(builder::header)
        val requestBody = body?.toRequestBody(contentType.toMediaType())
        builder.method(method, requestBody)
        val call = client.newCall(builder.build())
        onCallCreated?.invoke(call)
        return call.execute()
    }
}
