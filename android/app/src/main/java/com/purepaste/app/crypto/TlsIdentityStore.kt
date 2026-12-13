package com.purepaste.app.crypto

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.math.BigInteger
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.Principal
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509TrustManager
import javax.security.auth.x500.X500Principal

class TlsIdentityStore(context: Context) {
    private val alias = "purepaste.lan.identity.p256.v3"
    // 惰性初始化 AndroidKeyStore 证书与 SPKI 缓存，避免冷启动首帧前在主线程执行 KeyStore IPC
    private val keyStore: KeyStore by lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    }
    private val secureRandom = SecureRandom()
    @Volatile private var identityReady = false
    @Volatile private var cachedSpkiSha256: ByteArray? = null

    fun certificate(): X509Certificate {
        ensureIdentity()
        return keyStore.getCertificate(alias) as X509Certificate
    }

    private fun spkiSha256(): ByteArray = cachedSpkiSha256 ?: synchronized(this) {
        cachedSpkiSha256 ?: ProtocolCrypto.sha256(certificate().publicKey.encoded).also { cachedSpkiSha256 = it }
    }

    fun spkiDer(): ByteArray = certificate().publicKey.encoded
    fun spkiSha256Base64Url(): String = ProtocolCrypto.base64Url(spkiSha256())
    fun okHttpPin(): String = "sha256/" + Base64.encodeToString(spkiSha256(), Base64.NO_WRAP)

    fun signEcdsaSha256(message: ByteArray): ByteArray {
        ensureIdentity()
        val privateKey = keyStore.getKey(alias, null) as PrivateKey
        val sig = Signature.getInstance("SHA256withECDSA")
        sig.initSign(privateKey)
        sig.update(message)
        return sig.sign()
    }

    /** 显式单别名 KeyManager：服务端空 CA 列表或 KeyStore 含多条旧密钥时也始终稳定送出 v3 自签 P-256 证书。 */
    private fun explicitKeyManagers(): Array<KeyManager> {
        val certChain = arrayOf(certificate())
        val privateKey = keyStore.getKey(alias, null) as PrivateKey
        val manager = object : X509ExtendedKeyManager() {
            override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?): Array<String> = arrayOf(alias)
            override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?): String = alias
            override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?): String = alias
            override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?): Array<String> = arrayOf(alias)
            override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?): String = alias
            override fun chooseEngineServerAlias(keyType: String?, issuers: Array<out Principal>?, engine: SSLEngine?): String = alias
            override fun getCertificateChain(requestedAlias: String?): Array<X509Certificate> = certChain
            override fun getPrivateKey(requestedAlias: String?): PrivateKey = privateKey
        }
        return arrayOf(manager)
    }

    fun serverSslContext(): SSLContext {
        // TLS 层只负责请求并取得自签客户端证书；业务层随后按已配对 SPKI 常量时间固定。
        val captureTrust = object : X509TrustManager {
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit
        }
        return SSLContext.getInstance("TLS").apply { init(explicitKeyManagers(), arrayOf(captureTrust), secureRandom) }
    }

    fun clientKeyManagers(): Array<KeyManager> = explicitKeyManagers()

    private fun ensureIdentity() {
        if (identityReady) return
        synchronized(this) {
            if (identityReady) return
            runCatching {
                if (keyStore.containsAlias("purepaste.lan.identity.p256.v2")) {
                    keyStore.deleteEntry("purepaste.lan.identity.p256.v2")
                }
            }
            if (!keyStore.containsAlias(alias)) {
                generate()
            }
            identityReady = true
        }
    }

    private fun generate() {
        val now = System.currentTimeMillis()
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
        // 不启用 StrongBox 且放开 NONE/SHA256/SHA384/SHA512 摘要，避免 Conscrypt TLS 1.3 ECDSA 握手在部分 OEM 机型上重置。
        val builder = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            .setDigests(
                KeyProperties.DIGEST_NONE,
                KeyProperties.DIGEST_SHA256,
                KeyProperties.DIGEST_SHA384,
                KeyProperties.DIGEST_SHA512,
            )
            .setCertificateSubject(X500Principal("CN=PurePaste LAN Device, O=PurePaste"))
            .setCertificateSerialNumber(BigInteger(160, secureRandom).abs().max(BigInteger.ONE))
            .setCertificateNotBefore(Date(now - 86_400_000L))
            .setCertificateNotAfter(Date(now + 10L * 365 * 86_400_000L))
            .setUserAuthenticationRequired(false)
        generator.initialize(builder.build())
        generator.generateKeyPair()
    }
}
