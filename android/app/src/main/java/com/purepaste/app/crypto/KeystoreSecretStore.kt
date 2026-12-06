package com.purepaste.app.crypto

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import java.security.ProviderException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

enum class SecretPurpose(val wireName: String) {
    GROUP_KEY("group-key"),
    DERIVED_ENC("derived-enc"),
    DERIVED_LAN_AUTH("derived-lan-auth"),
    DERIVED_BLOB_ID("derived-blob-id"),
    DERIVED_ITEM_KEY("derived-item-key"),
    HUB_TOKEN("hub-token"),
}

class KeystoreSecretStore(context: Context) {
    private val directory = File(context.noBackupFilesDir, "protected-secrets").apply { mkdirs() }
    private val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private val wrappingAlias = "purepaste.secret.wrap.v2"
    private val memoryCache = HashMap<String, ByteArray>()

    @Synchronized fun put(spaceId: String, keyEpoch: Long, purpose: SecretPurpose, secret: ByteArray) {
        require(spaceId.isNotBlank() && keyEpoch >= 0 && secret.isNotEmpty())
        if (purpose != SecretPurpose.HUB_TOKEN) require(keyEpoch >= 1)
        val descriptor = descriptor(spaceId, keyEpoch, purpose)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, wrappingKey())
        cipher.updateAAD(descriptor)
        val payload = byteArrayOf(1, cipher.iv.size.toByte()) + cipher.iv + cipher.doFinal(secret)
        val atomic = AtomicFile(fileFor(descriptor))
        val stream = atomic.startWrite()
        try {
            stream.write(payload)
            stream.fd.sync()
            atomic.finishWrite(stream)
            memoryCache[cacheKey(spaceId, keyEpoch, purpose)] = secret.copyOf()
        } catch (error: Throwable) {
            atomic.failWrite(stream)
            throw error
        }
    }

    @Synchronized fun get(spaceId: String, keyEpoch: Long, purpose: SecretPurpose): ByteArray? {
        memoryCache[cacheKey(spaceId, keyEpoch, purpose)]?.let { return it.copyOf() }
        val descriptor = descriptor(spaceId, keyEpoch, purpose)
        val file = fileFor(descriptor)
        if (!file.exists()) return null
        val payload = AtomicFile(file).readFully()
        require(payload.size >= 2 + 12 + 16 && payload[0].toInt() == 1)
        val nonceLength = payload[1].toInt() and 255
        require(nonceLength == 12 && payload.size > 2 + nonceLength)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, payload.copyOfRange(2, 2 + nonceLength)))
        cipher.updateAAD(descriptor)
        val plain = cipher.doFinal(payload, 2 + nonceLength, payload.size - 2 - nonceLength)
        memoryCache[cacheKey(spaceId, keyEpoch, purpose)] = plain.copyOf()
        return plain
    }

    @Synchronized fun remove(spaceId: String, keyEpoch: Long, purpose: SecretPurpose): Boolean {
        memoryCache.remove(cacheKey(spaceId, keyEpoch, purpose))
        return fileFor(descriptor(spaceId, keyEpoch, purpose)).delete()
    }

    private fun cacheKey(spaceId: String, keyEpoch: Long, purpose: SecretPurpose) = "$spaceId:$keyEpoch:${purpose.wireName}"

    fun putEpochSecrets(spaceId: String, keyEpoch: Long, groupKey: ByteArray, hubToken: String?) {
        val keys = ProtocolCrypto.deriveKeys(groupKey, spaceId, keyEpoch)
        put(spaceId, keyEpoch, SecretPurpose.GROUP_KEY, groupKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_ENC, keys.encKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_LAN_AUTH, keys.lanAuthKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_BLOB_ID, keys.blobIdKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_ITEM_KEY, keys.itemKeySecret)
        if (hubToken != null) put(spaceId, keyEpoch, SecretPurpose.HUB_TOKEN, hubToken.toByteArray())
    }

    fun derivedKeys(spaceId: String, keyEpoch: Long): DerivedKeys? {
        val enc = get(spaceId, keyEpoch, SecretPurpose.DERIVED_ENC)
        val lan = get(spaceId, keyEpoch, SecretPurpose.DERIVED_LAN_AUTH)
        val blob = get(spaceId, keyEpoch, SecretPurpose.DERIVED_BLOB_ID)
        val item = get(spaceId, keyEpoch, SecretPurpose.DERIVED_ITEM_KEY)
        if (enc != null && lan != null && blob != null && item != null) {
            return DerivedKeys(enc, lan, blob, item, spaceId.lowercase(), keyEpoch)
        }
        val group = get(spaceId, keyEpoch, SecretPurpose.GROUP_KEY) ?: return null
        val derived = ProtocolCrypto.deriveKeys(group, spaceId, keyEpoch)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_ENC, derived.encKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_LAN_AUTH, derived.lanAuthKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_BLOB_ID, derived.blobIdKey)
        put(spaceId, keyEpoch, SecretPurpose.DERIVED_ITEM_KEY, derived.itemKeySecret)
        return derived
    }

    private fun descriptor(spaceId: String, keyEpoch: Long, purpose: SecretPurpose): ByteArray = "$spaceId\n$keyEpoch\n${purpose.wireName}".toByteArray()
    private fun fileFor(descriptor: ByteArray): File = File(directory, "${ProtocolCrypto.sha256Hex(descriptor)}.bin")

    private fun wrappingKey(): SecretKey {
        (keyStore.getKey(wrappingAlias, null) as? SecretKey)?.let { return it }
        return try {
            generateWrappingKey(strongBox = true)
        } catch (_: StrongBoxUnavailableException) {
            generateWrappingKey(strongBox = false)
        } catch (_: ProviderException) {
            generateWrappingKey(strongBox = false)
        }
    }

    private fun generateWrappingKey(strongBox: Boolean): SecretKey {
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        val builder = KeyGenParameterSpec.Builder(wrappingAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
        if (strongBox) builder.setIsStrongBoxBacked(true)
        generator.init(builder.build())
        return generator.generateKey()
    }
}
