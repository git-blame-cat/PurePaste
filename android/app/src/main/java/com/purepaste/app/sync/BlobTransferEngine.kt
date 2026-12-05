package com.purepaste.app.sync

import com.purepaste.app.crypto.DerivedKeys
import com.purepaste.app.crypto.ProtocolCrypto
import com.purepaste.app.crypto.ProtocolTime
import com.purepaste.app.crypto.UuidV7
import com.purepaste.app.storage.PurePasteDatabase
import com.purepaste.app.storage.SyncBlobTransferEntity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

data class BlobChunkManifest(val index: Int, val length: Int, val sha256: String)
data class BlobHead(val complete: Boolean, val verified: Set<Int>)
data class DownloadedBlobChunk(val bytes: ByteArray, val declaredLength: Int, val declaredSha256: String)

interface BlobTransport {
    suspend fun head(blobId: String): BlobHead
    suspend fun putChunk(blobId: String, chunk: BlobChunkManifest, chunkCount: Int, bytes: ByteArray)
    suspend fun getChunk(blobId: String, chunk: BlobChunkManifest): ByteArray
    suspend fun getChunk(blobId: String, index: Int): DownloadedBlobChunk
    suspend fun complete(blobId: String, chunks: List<BlobChunkManifest>, ciphertextBytes: Long)
}

class BlobTransferEngine(
    private val db: PurePasteDatabase,
    private val ciphertextStore: LanBlobStore,
    private val legacyCiphertextRoot: File? = null,
) {
    suspend fun recoverLegacyCiphertext() = withContext(Dispatchers.IO) {
        legacyCiphertextRoot?.takeIf(File::exists)?.let { legacyRoot ->
            legacyRoot.walkTopDown()
                .filter { it.isDirectory && File(it, "manifest.json").isFile }
                .toList()
                .forEach { directory -> runCatching { migrateLegacyDirectory(directory) } }
            legacyRoot.walkBottomUp()
                .filter { it != legacyRoot && it.isDirectory && it.listFiles().orEmpty().isEmpty() }
                .forEach(File::delete)
            if (legacyRoot.listFiles().orEmpty().isEmpty()) legacyRoot.delete()
        }
        ciphertextStore.enforceQuota()
    }
    suspend fun upload(
        syncKey: String, spaceId: String, keyEpoch: Long, snapshot: File,
        plaintextSha256: String, blobId: String, keys: DerivedKeys,
        source: String, transport: BlobTransport,
    ) = withContext(Dispatchers.IO) {
        require(snapshot.isFile && source in setOf("lan", "hub"))
        require(sha256File(snapshot) == plaintextSha256)
        require(ProtocolCrypto.blobId(keys.blobIdKey, plaintextSha256) == blobId)
        val transferId = UuidV7.create()
        val count = if (snapshot.length() == 0L) 1 else ((snapshot.length() + BLOB_CHUNK_BYTES - 1) / BLOB_CHUNK_BYTES).toInt()
        var transfer = SyncBlobTransferEntity(transferId, spaceId, keyEpoch, syncKey, blobId, plaintextSha256,
            "upload", source, snapshot.absolutePath, UuidV7.create(), snapshot.length(), 0, BLOB_CHUNK_BYTES,
            count, state = "running", updatedAt = ProtocolTime.now())
        db.syncDao().upsertTransfer(transfer)
        resumeUpload(transfer, keys, transport)
    }

    suspend fun resumeUpload(existing: SyncBlobTransferEntity, keys: DerivedKeys, transport: BlobTransport) = withContext(Dispatchers.IO) {
        require(existing.direction == "upload" && existing.sourceKind in setOf("lan", "hub"))
        val snapshot = existing.snapshotFile?.let(::File) ?: throw ProtocolFailure("blob_snapshot_missing")
        require(snapshot.isFile && sha256File(snapshot) == existing.plaintextSha256)
        val blobId = existing.blobId; val spaceId = existing.spaceId; val keyEpoch = existing.keyEpoch
        val count = existing.chunkCount
        var transfer = existing.copy(state = "running", updatedAt = ProtocolTime.now())
        db.syncDao().upsertTransfer(transfer)
        val cacheDirectory = ciphertextStore.retain(spaceId, keyEpoch, blobId)
        try {
            val encrypted = prepareEncryptedUpload(transfer, snapshot, keys, cacheDirectory)
            val head = transport.head(blobId)
            if (head.complete) {
                db.syncDao().upsertTransfer(transfer.copy(
                    ciphertextBytes = encrypted.sumOf { it.first.length.toLong() }, state = "completed", updatedAt = ProtocolTime.now(),
                ))
                return@withContext
            }
            val manifests = encrypted.map { it.first }
            val verified = head.verified.toMutableSet()
            val semaphore = Semaphore(if (existing.sourceKind == "lan") 4 else 2)
            coroutineScope {
                (0 until count).map { index -> async {
                    semaphore.withPermit {
                        if (index !in verified) {
                            val (manifest, file) = encrypted[index]
                            transport.putChunk(blobId, manifest, count, file.readBytes())
                            synchronized(verified) { verified.add(index) }
                            transfer = transfer.copy(verifiedRanges = RangeCodec.encode(verified), updatedAt = ProtocolTime.now())
                            db.syncDao().upsertTransfer(transfer)
                        }
                    }
                } }.awaitAll()
            }
            transport.complete(blobId, manifests, manifests.sumOf { it.length.toLong() })
            db.syncDao().upsertTransfer(transfer.copy(ciphertextBytes = manifests.sumOf { it.length.toLong() }, verifiedRanges = RangeCodec.encode(verified), state = "completed", updatedAt = ProtocolTime.now()))
        } finally {
            ciphertextStore.release(cacheDirectory)
        }
    }

    suspend fun download(
        syncKey: String, spaceId: String, keyEpoch: Long, target: File, expectedBytes: Long,
        plaintextSha256: String, blobId: String, chunks: List<BlobChunkManifest>, keys: DerivedKeys,
        source: String, transport: BlobTransport,
    ) = withContext(Dispatchers.IO) {
        require(source in setOf("lan", "hub") && chunks.indices.all { chunks[it].index == it })
        val zipOuter = db.syncDao().contentResources(syncKey).any { it.snapshotFile == target.absolutePath && it.isZip }
        val transferId = UuidV7.create()
        val temporary = File(target.parentFile, ".${target.name}.$transferId.part")
        var transfer = SyncBlobTransferEntity(transferId, spaceId, keyEpoch, syncKey, blobId, plaintextSha256,
            "download", source, temporary.absolutePath, UuidV7.create(), expectedBytes, chunks.sumOf { it.length.toLong() },
            BLOB_CHUNK_BYTES, chunks.size, state = "running", updatedAt = ProtocolTime.now())
        db.syncDao().upsertTransfer(transfer)
        temporary.parentFile?.mkdirs()
        RandomAccessFile(temporary, "rw").use { output ->
            val semaphore = Semaphore(if (source == "lan") 4 else 2)
            val verified = mutableSetOf<Int>()
            coroutineScope {
                chunks.map { manifest -> async {
                    semaphore.withPermit {
                        val received = transport.getChunk(blobId, manifest.index)
                        require(received.declaredLength == manifest.length && received.declaredSha256 == manifest.sha256)
                        val envelope = received.bytes
                        require(envelope.size == manifest.length && ProtocolCrypto.sha256Hex(envelope) == manifest.sha256)
                        val (prepared, flags) = ProtocolCrypto.open(envelope, keys.encKey) { ProtocolCrypto.blobAad(spaceId, keyEpoch, blobId, manifest.index, chunks.size, it) }
                        require(!zipOuter || flags.toInt() == 0) { "zip_outer_must_not_be_zstd" }
                        val expectedPlainLength = minOf(BLOB_CHUNK_BYTES.toLong(), expectedBytes - manifest.index.toLong() * BLOB_CHUNK_BYTES).toInt()
                        val plain = ProtocolCrypto.restorePayload(prepared, flags, expectedPlainLength)
                        require(plain.size == expectedPlainLength)
                        synchronized(output) { output.seek(manifest.index.toLong() * BLOB_CHUNK_BYTES); output.write(plain) }
                        synchronized(verified) { verified.add(manifest.index) }
                    }
                } }.awaitAll()
            }
            output.fd.sync()
        }
        require(temporary.length() == expectedBytes && sha256File(temporary) == plaintextSha256)
        require(ProtocolCrypto.blobId(keys.blobIdKey, plaintextSha256) == blobId)
        check(temporary.renameTo(target)) { "blob_atomic_publish_failed" }
        db.syncDao().upsertTransfer(transfer.copy(snapshotFile = target.absolutePath, verifiedRanges = RangeCodec.encode(chunks.indices.toSet()), state = "completed", quotaLeaseId = null, updatedAt = ProtocolTime.now()))
    }

    suspend fun resumeDownload(existing: SyncBlobTransferEntity, keys: DerivedKeys, transport: BlobTransport) = withContext(Dispatchers.IO) {
        require(existing.direction == "download" && existing.sourceKind in setOf("lan", "hub"))
        require(existing.chunkSize == BLOB_CHUNK_BYTES && existing.chunkCount >= 1 && existing.plaintextBytes >= 0)
        val target = existing.snapshotFile?.let(::File) ?: throw ProtocolFailure("blob_target_missing")
        val zipOuter = db.syncDao().contentResources(existing.syncKey).any { it.snapshotFile == target.absolutePath && it.isZip }
        target.parentFile?.mkdirs()
        val temporary = File(target.parentFile, ".${target.name}.${existing.transferId}.part")
        var transfer = existing.copy(state = "running", updatedAt = ProtocolTime.now())
        db.syncDao().upsertTransfer(transfer)
        val verified = RangeCodec.decode(existing.verifiedRanges).toMutableSet()
        RandomAccessFile(temporary, "rw").use { output ->
            val semaphore = Semaphore(if (existing.sourceKind == "lan") 4 else 2)
            coroutineScope {
                (0 until existing.chunkCount).map { index -> async {
                    semaphore.withPermit {
                        val expectedPlainLength = minOf(BLOB_CHUNK_BYTES.toLong(), existing.plaintextBytes - index.toLong() * BLOB_CHUNK_BYTES).toInt()
                        val alreadyVerified = synchronized(verified) { index in verified }
                        if (alreadyVerified && temporary.length() >= index.toLong() * BLOB_CHUNK_BYTES + expectedPlainLength) return@withPermit
                        val chunk = transport.getChunk(existing.blobId, index)
                        require(chunk.declaredLength in 30..(BLOB_CHUNK_BYTES + 30) && chunk.bytes.size == chunk.declaredLength)
                        require(ProtocolCrypto.sha256Hex(chunk.bytes) == chunk.declaredSha256)
                        val (prepared, flags) = ProtocolCrypto.open(chunk.bytes, keys.encKey) {
                            ProtocolCrypto.blobAad(existing.spaceId, existing.keyEpoch, existing.blobId, index, existing.chunkCount, it)
                        }
                        require(!zipOuter || flags.toInt() == 0) { "zip_outer_must_not_be_zstd" }
                        val plain = ProtocolCrypto.restorePayload(prepared, flags, expectedPlainLength)
                        require(plain.size == expectedPlainLength)
                        synchronized(output) { output.seek(index.toLong() * BLOB_CHUNK_BYTES); output.write(plain) }
                        synchronized(verified) { verified.add(index) }
                        require(db.syncDao().transfer(existing.transferId)?.attemptGeneration == existing.attemptGeneration) { "stale_transfer_attempt" }
                        transfer = transfer.copy(verifiedRanges = RangeCodec.encode(verified), updatedAt = ProtocolTime.now())
                        db.syncDao().upsertTransfer(transfer)
                    }
                } }.awaitAll()
            }
            output.fd.sync()
        }
        require(temporary.length() == existing.plaintextBytes && sha256File(temporary) == existing.plaintextSha256)
        require(ProtocolCrypto.blobId(keys.blobIdKey, existing.plaintextSha256) == existing.blobId)
        require(db.syncDao().transfer(existing.transferId)?.attemptGeneration == existing.attemptGeneration) { "stale_transfer_attempt" }
        Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        db.syncDao().upsertTransfer(transfer.copy(snapshotFile = target.absolutePath, verifiedRanges = RangeCodec.encode((0 until existing.chunkCount).toSet()), state = "completed", quotaLeaseId = null, updatedAt = ProtocolTime.now()))
    }

    private fun prepareEncryptedUpload(
        transfer: SyncBlobTransferEntity,
        snapshot: File,
        keys: DerivedKeys,
        directory: File,
    ): List<Pair<BlobChunkManifest, File>> {
        val manifestFile = File(directory, "manifest.json")
        if (manifestFile.isFile) {
            runCatching { readPersistedManifest(manifestFile, directory, transfer) }
                .onSuccess { ciphertextStore.touch(directory); return it }
        }
        ciphertextStore.clear(directory)
        val result = (0 until transfer.chunkCount).map { index ->
            val file = File(directory, "$index.chunk")
            val offset = index.toLong() * BLOB_CHUNK_BYTES
            val length = minOf(BLOB_CHUNK_BYTES.toLong(), snapshot.length() - offset).coerceAtLeast(0).toInt()
            val plain = ByteArray(length)
            RandomAccessFile(snapshot, "r").use { it.seek(offset); it.readFully(plain) }
            val envelope = ProtocolCrypto.seal(
                plain, keys.encKey,
                ProtocolCrypto.blobAad(transfer.spaceId, transfer.keyEpoch, transfer.blobId, index, transfer.chunkCount, 0),
            )
            ciphertextStore.write(directory, file, envelope)
            require(file.length() in 30..(BLOB_CHUNK_BYTES + 30).toLong()) { "invalid_cached_chunk" }
            BlobChunkManifest(index, file.length().toInt(), sha256File(file)) to file
        }
        val ciphertextTotal = result.sumOf { it.first.length.toLong() }
        val manifest = JSONObject()
            .put("protocol_version", 2)
            .put("space_id", transfer.spaceId)
            .put("key_epoch", transfer.keyEpoch)
            .put("chunk_count", transfer.chunkCount)
            .put("chunks", JSONArray().also { array -> result.forEach { (chunk, _) ->
                array.put(JSONObject().put("index", chunk.index).put("length", chunk.length).put("sha256", chunk.sha256))
            } })
            .put("ciphertext_total_bytes", ciphertextTotal)
            .toString().toByteArray()
        ciphertextStore.write(directory, manifestFile, manifest)
        return result
    }

    private fun readPersistedManifest(
        manifestFile: File,
        directory: File,
        transfer: SyncBlobTransferEntity,
    ): List<Pair<BlobChunkManifest, File>> = try {
        val root = JSONObject(manifestFile.readText())
        require(root.getInt("protocol_version") == 2)
        require(root.getString("space_id") == transfer.spaceId && root.getLong("key_epoch") == transfer.keyEpoch)
        require(root.getInt("chunk_count") == transfer.chunkCount)
        val chunks = root.getJSONArray("chunks")
        require(chunks.length() == transfer.chunkCount)
        val result = (0 until chunks.length()).map { index ->
            val value = chunks.getJSONObject(index)
            require(value.getInt("index") == index)
            val chunk = BlobChunkManifest(index, value.getInt("length"), value.getString("sha256"))
            require(chunk.length in 30..(BLOB_CHUNK_BYTES + 30) && ProtocolValidation.lowerHex(chunk.sha256, 32))
            val file = File(directory, "$index.chunk")
            require(file.isFile && file.length() == chunk.length.toLong() && sha256File(file) == chunk.sha256)
            chunk to file
        }
        require(root.getLong("ciphertext_total_bytes") == result.sumOf { it.first.length.toLong() })
        result
    } catch (error: Throwable) {
        throw ProtocolFailure("invalid_cached_blob_manifest")
    }

    private fun migrateLegacyDirectory(directory: File) {
        val legacy = JSONObject(File(directory, "manifest.json").readText())
        require(legacy.getInt("protocol_version") == 2)
        val spaceId = legacy.getString("space_id")
        val keyEpoch = legacy.getLong("key_epoch")
        val blobId = legacy.getString("blob_id")
        val count = legacy.getInt("chunk_count")
        require(ProtocolValidation.uuidV4or7(spaceId) && keyEpoch in 1..Int.MAX_VALUE)
        require(ProtocolValidation.lowerHex(blobId, 32) && count in 1..1_000_000)
        val chunks = legacy.getJSONArray("chunks")
        require(chunks.length() == count)
        var total = 0L
        for (index in 0 until count) {
            val chunk = chunks.getJSONObject(index)
            val length = chunk.getInt("length")
            val hash = chunk.getString("sha256")
            val file = File(directory, "$index.chunk")
            require(chunk.getInt("index") == index && length in 30..(BLOB_CHUNK_BYTES + 30))
            require(ProtocolValidation.lowerHex(hash, 32) && file.isFile && file.length() == length.toLong() && sha256File(file) == hash)
            total = Math.addExact(total, length.toLong())
        }
        val normalized = JSONObject()
            .put("protocol_version", 2)
            .put("space_id", spaceId)
            .put("key_epoch", keyEpoch)
            .put("chunk_count", count)
            .put("chunks", chunks)
            .put("ciphertext_total_bytes", total)
            .toString().toByteArray()
        ciphertextStore.migrateLegacy(directory, spaceId, keyEpoch, blobId, normalized) { candidate ->
            validateMigratedDirectory(candidate, spaceId, keyEpoch, count, chunks, total)
        }
    }

    private fun validateMigratedDirectory(
        directory: File,
        spaceId: String,
        keyEpoch: Long,
        count: Int,
        expectedChunks: JSONArray,
        expectedTotal: Long,
    ) {
        val manifest = JSONObject(File(directory, "manifest.json").readText())
        require(manifest.keys().asSequence().toSet() == setOf(
            "protocol_version", "space_id", "key_epoch", "chunk_count", "chunks", "ciphertext_total_bytes",
        ))
        require(manifest.getInt("protocol_version") == 2 && manifest.getString("space_id") == spaceId)
        require(manifest.getLong("key_epoch") == keyEpoch && manifest.getInt("chunk_count") == count)
        require(manifest.getLong("ciphertext_total_bytes") == expectedTotal)
        val chunks = manifest.getJSONArray("chunks")
        require(chunks.length() == count)
        for (index in 0 until count) {
            val expected = expectedChunks.getJSONObject(index)
            val chunk = chunks.getJSONObject(index)
            require(chunk.getInt("index") == expected.getInt("index"))
            require(chunk.getInt("length") == expected.getInt("length") && chunk.getString("sha256") == expected.getString("sha256"))
            val file = File(directory, "$index.chunk")
            require(file.isFile && file.length() == chunk.getInt("length").toLong() && sha256File(file) == chunk.getString("sha256"))
        }
    }

    private fun sha256File(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) { val count = input.read(buffer); if (count < 0) break; digest.update(buffer, 0, count) }
        }
        return ProtocolCrypto.hex(digest.digest())
    }
}

object RangeCodec {
    fun encode(values: Set<Int>): String {
        if (values.isEmpty()) return ""
        val sorted = values.sorted()
        val ranges = mutableListOf<String>()
        var start = sorted.first(); var end = start
        sorted.drop(1).forEach { value ->
            if (value == end + 1) end = value else { ranges += if (start == end) "$start" else "$start-$end"; start = value; end = value }
        }
        ranges += if (start == end) "$start" else "$start-$end"
        return ranges.joinToString(",")
    }
    fun decode(value: String): Set<Int> = if (value.isBlank()) emptySet() else value.split(',').flatMap { part ->
        val bounds = part.split('-', limit = 2).map { it.toInt() }
        val range = if (bounds.size == 1) bounds[0]..bounds[0] else bounds[0]..bounds[1]
        require(range.first >= 0 && range.last >= range.first && range.count() <= 1_000_000)
        range.toList()
    }.toSet()
}
