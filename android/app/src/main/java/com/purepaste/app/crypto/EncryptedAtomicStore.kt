package com.purepaste.app.crypto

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

/** 统一的 AndroidKeyStore AES-256-GCM + AtomicFile + fd.sync() 受保护持久化容器。 */
class EncryptedAtomicStore(
    val directory: File,
    private val keyAlias: String,
    private val preferStrongBox: Boolean = false,
    private val includeNonceLengthByte: Boolean = false,
) {
    // 惰性连接 AndroidKeyStore，避免冷启动构造阶段在主线程触发同步 Binder IPC
    private val keyStore: KeyStore by lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    }

    init {
        directory.mkdirs()
    }

    @Synchronized
    fun write(file: File, aad: ByteArray, plaintext: ByteArray) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, wrappingKey())
        cipher.updateAAD(aad)
        val header = if (includeNonceLengthByte) byteArrayOf(1, cipher.iv.size.toByte()) else byteArrayOf(1)
        val payload = header + cipher.iv + cipher.doFinal(plaintext)
        writeAtomic(file, payload)
    }

    @Synchronized
    fun read(file: File, aad: ByteArray): ByteArray? {
        if (!file.exists()) return null
        val payload = AtomicFile(file).readFully()
        val ivStart: Int
        val nonceLength: Int
        if (includeNonceLengthByte) {
            require(payload.size >= 2 + 12 + 16 && payload[0].toInt() == 1)
            nonceLength = payload[1].toInt() and 255
            require(nonceLength == 12 && payload.size > 2 + nonceLength)
            ivStart = 2
        } else {
            require(payload.size > 29 && payload[0].toInt() == 1)
            nonceLength = 12
            ivStart = 1
        }
        val cipherStart = ivStart + nonceLength
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, wrappingKey(), GCMParameterSpec(128, payload.copyOfRange(ivStart, cipherStart)))
        cipher.updateAAD(aad)
        return cipher.doFinal(payload, cipherStart, payload.size - cipherStart)
    }

    @Synchronized
    fun delete(file: File): Boolean = file.delete()

    private fun wrappingKey(): SecretKey {
        (keyStore.getKey(keyAlias, null) as? SecretKey)?.let { return it }
        if (!preferStrongBox) return generateWrappingKey(strongBox = false)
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
        val builder = KeyGenParameterSpec.Builder(keyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
        if (strongBox) builder.setIsStrongBoxBacked(true)
        generator.init(builder.build())
        return generator.generateKey()
    }

    companion object {
        fun writeAtomic(file: File, data: ByteArray) {
            file.parentFile?.mkdirs()
            val atomic = AtomicFile(file)
            val stream = atomic.startWrite()
            try {
                stream.write(data)
                stream.fd.sync()
                atomic.finishWrite(stream)
            } catch (error: Throwable) {
                atomic.failWrite(stream)
                throw error
            }
        }
    }
}
