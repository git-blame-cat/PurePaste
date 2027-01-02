package com.purepaste.app.crypto

import android.content.Context
import java.io.File

enum class SecretPurpose(val wireName: String) {
    GROUP_KEY("group-key"),
    DERIVED_ENC("derived-enc"),
    DERIVED_LAN_AUTH("derived-lan-auth"),
    DERIVED_BLOB_ID("derived-blob-id"),
    DERIVED_ITEM_KEY("derived-item-key"),
    HUB_TOKEN("hub-token"),
}

class KeystoreSecretStore(context: Context) {
    private val store = EncryptedAtomicStore(
        directory = File(context.noBackupFilesDir, "protected-secrets"),
        keyAlias = "purepaste.secret.wrap.v2",
        preferStrongBox = true,
        includeNonceLengthByte = true,
    )
    private val memoryCache = HashMap<String, ByteArray>()

    @Synchronized fun put(spaceId: String, keyEpoch: Long, purpose: SecretPurpose, secret: ByteArray) {
        require(spaceId.isNotBlank() && keyEpoch >= 0 && secret.isNotEmpty())
        if (purpose != SecretPurpose.HUB_TOKEN) require(keyEpoch >= 1)
        val descriptor = descriptor(spaceId, keyEpoch, purpose)
        store.write(fileFor(descriptor), descriptor, secret)
        memoryCache[cacheKey(spaceId, keyEpoch, purpose)] = secret.copyOf()
    }

    @Synchronized fun get(spaceId: String, keyEpoch: Long, purpose: SecretPurpose): ByteArray? {
        memoryCache[cacheKey(spaceId, keyEpoch, purpose)]?.let { return it.copyOf() }
        val descriptor = descriptor(spaceId, keyEpoch, purpose)
        val plain = store.read(fileFor(descriptor), descriptor) ?: return null
        memoryCache[cacheKey(spaceId, keyEpoch, purpose)] = plain.copyOf()
        return plain
    }

    @Synchronized fun remove(spaceId: String, keyEpoch: Long, purpose: SecretPurpose): Boolean {
        memoryCache.remove(cacheKey(spaceId, keyEpoch, purpose))
        return store.delete(fileFor(descriptor(spaceId, keyEpoch, purpose)))
    }

    @Synchronized fun clearAllSecrets() {
        memoryCache.clear()
        store.clearAll()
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
    private fun fileFor(descriptor: ByteArray): File = File(store.directory, "${ProtocolCrypto.sha256Hex(descriptor)}.bin")
}
