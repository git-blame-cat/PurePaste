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

class BlobTransferEngine(private val db: PurePasteDatabase) {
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
        val head = transport.head(blobId)
        if (head.complete) {
            db.syncDao().upsertTransfer(transfer.copy(state = "completed", quotaLeaseId = null, updatedAt = ProtocolTime.now()))
            return@withContext
        }
        val manifests = arrayOfNulls<BlobChunkManifest>(count)
        val verified = head.verified.toMutableSet()
        val semaphore = Semaphore(if (existing.sourceKind == "lan") 4 else 2)
        coroutineScope {
            (0 until count).map { index -> async {
                semaphore.withPermit {
                    val offset = index.toLong() * BLOB_CHUNK_BYTES
                    val length = minOf(BLOB_CHUNK_BYTES.toLong(), snapshot.length() - offset).toInt()
                    val plain = ByteArray(length)
                    RandomAccessFile(snapshot, "r").use { it.seek(offset); it.readFully(plain) }
                    val envelope = ProtocolCrypto.seal(plain, keys.encKey, ProtocolCrypto.blobAad(spaceId, keyEpoch, blobId, index, count, 0))
                    val manifest = BlobChunkManifest(index, envelope.size, ProtocolCrypto.sha256Hex(envelope))
                    manifests[index] = manifest
                    if (index !in verified) {
                        transport.putChunk(blobId, manifest, count, envelope)
                        synchronized(verified) { verified.add(index) }
                        transfer = transfer.copy(verifiedRanges = RangeCodec.encode(verified), updatedAt = ProtocolTime.now())
                        db.syncDao().upsertTransfer(transfer)
                    }
                }
            } }.awaitAll()
        }
        val ordered = manifests.map { requireNotNull(it) }
        transport.complete(blobId, ordered, ordered.sumOf { it.length.toLong() })
        db.syncDao().upsertTransfer(transfer.copy(ciphertextBytes = ordered.sumOf { it.length.toLong() }, verifiedRanges = RangeCodec.encode(verified), state = "completed", quotaLeaseId = null, updatedAt = ProtocolTime.now()))
    }

    suspend fun download(
        syncKey: String, spaceId: String, keyEpoch: Long, target: File, expectedBytes: Long,
        plaintextSha256: String, blobId: String, chunks: List<BlobChunkManifest>, keys: DerivedKeys,
        source: String, transport: BlobTransport,
    ) = withContext(Dispatchers.IO) {
        require(source in setOf("lan", "hub") && chunks.indices.all { chunks[it].index == it })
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
                        val (plain, flags) = ProtocolCrypto.open(envelope, keys.encKey) { ProtocolCrypto.blobAad(spaceId, keyEpoch, blobId, manifest.index, chunks.size, it) }
                        require(flags.toInt() == 0)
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
                        val (plain, flags) = ProtocolCrypto.open(chunk.bytes, keys.encKey) {
                            ProtocolCrypto.blobAad(existing.spaceId, existing.keyEpoch, existing.blobId, index, existing.chunkCount, it)
                        }
                        require(flags.toInt() == 0)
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
