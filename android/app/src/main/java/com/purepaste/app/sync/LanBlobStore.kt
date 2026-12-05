package com.purepaste.app.sync

import com.purepaste.app.crypto.ProtocolCrypto
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption

class LanBlobStore(private val root: File, private val maxBytes: Long = 20L * 1024 * 1024 * 1024) {
    private val activeDirectories = mutableMapOf<String, Int>()
    private var cachedBytes = 0L

    init {
        root.mkdirs()
        cachedBytes = calculateUsedBytes()
    }

    @Synchronized fun retain(spaceId: String, keyEpoch: Long, blobId: String): File {
        val directory = blobDirectory(spaceId, keyEpoch, blobId)
        val key = directory.canonicalPath
        activeDirectories[key] = (activeDirectories[key] ?: 0) + 1
        touch(directory)
        return directory
    }

    @Synchronized fun release(directory: File) {
        val key = directory.canonicalPath
        val count = activeDirectories[key] ?: return
        if (count == 1) activeDirectories.remove(key) else activeDirectories[key] = count - 1
    }

    @Synchronized fun touch(directory: File) {
        if (directory.isDirectory) directory.setLastModified(System.currentTimeMillis())
    }

    @Synchronized fun clear(directory: File) {
        require(directory.canonicalFile.toPath().startsWith(root.canonicalFile.toPath()))
        deleteManaged(directory)
    }

    @Synchronized fun write(directory: File, target: File, bytes: ByteArray) {
        val canonicalDirectory = directory.canonicalFile
        val canonicalTarget = target.canonicalFile
        require(canonicalDirectory.toPath().startsWith(root.canonicalFile.toPath()))
        require(canonicalTarget.toPath().startsWith(canonicalDirectory.toPath()))
        val oldBytes = target.takeIf(File::isFile)?.length() ?: 0L
        makeRoom((bytes.size.toLong() - oldBytes).coerceAtLeast(0L), setOf(canonicalDirectory.path))
        atomicWrite(target, bytes)
        cachedBytes = Math.addExact(Math.subtractExact(cachedBytes, oldBytes), target.length())
        touch(directory)
        makeRoom(0L, setOf(canonicalDirectory.path))
    }

    @Synchronized fun migrateLegacy(
        source: File,
        spaceId: String,
        keyEpoch: Long,
        blobId: String,
        normalizedManifest: ByteArray,
        validate: (File) -> Unit,
    ) {
        val sourceCanonical = source.canonicalFile
        require(sourceCanonical.isDirectory && !sourceCanonical.toPath().startsWith(root.canonicalFile.toPath()))
        val target = blobDirectory(spaceId, keyEpoch, blobId)
        if (target.isDirectory && runCatching { validate(target) }.isSuccess) {
            touch(target)
            source.deleteRecursively()
            return
        }
        val sourceBytes = directorySize(source)
        val sourceManifestBytes = File(source, "manifest.json").length()
        val targetBytes = Math.addExact(Math.subtractExact(sourceBytes, sourceManifestBytes), normalizedManifest.size.toLong())
        val targetParent = requireNotNull(target.parentFile).apply { mkdirs() }
        val staging = File(targetParent, ".$blobId.${System.nanoTime()}.migrate")
        makeRoom(targetBytes, setOf(staging.canonicalPath))
        try {
            require(source.copyRecursively(staging, overwrite = false)) { "blob_legacy_copy_failed" }
            atomicWrite(File(staging, "manifest.json"), normalizedManifest)
            validate(staging)
            if (target.exists()) {
                require(target.canonicalPath !in activeDirectories) { "blob_cache_active" }
                deleteManaged(target)
            }
            try {
                Files.move(staging.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(staging.toPath(), target.toPath())
            }
            validate(target)
            cachedBytes = Math.addExact(cachedBytes, directorySize(target))
            touch(target)
            makeRoom(0L, setOf(target.canonicalPath))
            source.deleteRecursively()
        } catch (error: Throwable) {
            cachedBytes = calculateUsedBytes()
            throw error
        } finally {
            staging.deleteRecursively()
        }
    }

    @Synchronized fun removeBlob(blobId: String) {
        require(ProtocolValidation.lowerHex(blobId, 32))
        cacheDirectories().filter { it.name == blobId && it.canonicalPath !in activeDirectories }.forEach(::deleteManaged)
    }

    @Synchronized fun enforceQuota() {
        makeRoom(0L, emptySet())
    }

    @Synchronized fun handle(request: LanHttpRequest, peer: AuthenticatedPeer): LanHttpResponse? {
        val match = Regex("^/v2/blobs/([0-9a-f]{64})(?:/chunks/([0-9]+)|/complete)?$").matchEntire(request.path) ?: return null
        val blobId = match.groupValues[1]
        val index = match.groupValues[2].toIntOrNull()
        val directory = blobDirectory(peer.spaceId, peer.keyEpoch, blobId)
        val manifestFile = File(directory, "manifest.json")
        return when {
            request.method == "HEAD" && index == null && !request.path.endsWith("/complete") -> head(directory, manifestFile, peer)
            request.method == "PUT" && index != null -> put(request, directory, manifestFile, index, peer)
            request.method == "GET" && index != null -> get(directory, manifestFile, index, peer)
            request.method == "POST" && request.path.endsWith("/complete") -> complete(request, directory, manifestFile, peer)
            else -> ProtocolValidator.error(404, "route_not_found")
        }
    }

    private fun head(directory: File, manifestFile: File, peer: AuthenticatedPeer): LanHttpResponse {
        if (manifestFile.isFile) {
            val bytes = manifestFile.readBytes()
            val manifest = readManifest(bytes, peer)
            touch(directory)
            return LanHttpResponse(200, headers = mapOf(
                "X-Key-Epoch" to peer.keyEpoch.toString(),
                "X-Chunk-Count" to manifest.getInt("chunk_count").toString(),
                "X-Ciphertext-Total-Bytes" to manifest.getLong("ciphertext_total_bytes").toString(),
                "X-Blob-Manifest-Sha256" to ProtocolCrypto.sha256Hex(bytes),
            ))
        }
        val staging = readStaging(directory, peer) ?: return ProtocolValidator.error(404, "blob_not_found")
        touch(directory)
        val count = staging.getInt("chunk_count")
        val verified = (0 until count).filterTo(mutableSetOf()) { index ->
            val metadataFile = File(directory, "$index.verified.json")
            val chunkFile = File(directory, "$index.chunk")
            runCatching {
                val metadata = JSONObject(metadataFile.readText())
                val length = metadata.getInt("length")
                val hash = metadata.getString("sha256")
                metadata.getInt("index") == index && length in 30..(BLOB_CHUNK_BYTES + 30) &&
                    ProtocolValidation.lowerHex(hash, 32) && chunkFile.isFile && chunkFile.length() == length.toLong() &&
                    sha256File(chunkFile) == hash
            }.getOrDefault(false)
        }
        return LanHttpResponse(206, headers = mapOf(
            "X-Key-Epoch" to peer.keyEpoch.toString(),
            "X-Chunk-Count" to count.toString(),
            "X-Uploaded-Ranges" to RangeCodec.encode(verified),
        ))
    }

    private fun put(
        request: LanHttpRequest,
        directory: File,
        manifestFile: File,
        index: Int,
        peer: AuthenticatedPeer,
    ): LanHttpResponse {
        if (manifestFile.isFile) return ProtocolValidator.error(409, "blob_frozen")
        val expectedHash = request.header("X-Chunk-Sha256") ?: throw ProtocolFailure("missing_chunk_sha256")
        val expectedLength = request.header("X-Chunk-Length")?.toIntOrNull() ?: throw ProtocolFailure("missing_chunk_length")
        val count = request.header("X-Chunk-Count")?.toIntOrNull() ?: throw ProtocolFailure("missing_chunk_count")
        require(count in 1..1_000_000 && index in 0 until count && expectedLength in 30..(BLOB_CHUNK_BYTES + 30))
        require(expectedLength == request.body.size && ProtocolValidation.lowerHex(expectedHash, 32))
        require(expectedHash == ProtocolCrypto.sha256Hex(request.body))
        ensureStaging(directory, peer, count)
        val target = File(directory, "$index.chunk")
        val metadata = verifiedMetadata(index, expectedLength, expectedHash)
        if (target.isFile) {
            return if (target.length() == expectedLength.toLong() && sha256File(target) == expectedHash) {
                write(directory, File(directory, "$index.verified.json"), metadata)
                LanHttpResponse(204)
            } else ProtocolValidator.error(409, "chunk_conflict")
        }
        write(directory, target, request.body)
        write(directory, File(directory, "$index.verified.json"), metadata)
        return LanHttpResponse(201)
    }

    private fun get(directory: File, manifestFile: File, index: Int, peer: AuthenticatedPeer): LanHttpResponse {
        if (!manifestFile.isFile) return ProtocolValidator.error(409, "blob_not_frozen")
        val manifest = readManifest(manifestFile.readBytes(), peer)
        val chunks = manifest.getJSONArray("chunks")
        if (index !in 0 until chunks.length()) return ProtocolValidator.error(404, "chunk_not_found")
        val expected = chunks.getJSONObject(index)
        val length = expected.getInt("length")
        val hash = expected.getString("sha256")
        val target = File(directory, "$index.chunk")
        if (!target.isFile || target.length() != length.toLong() || sha256File(target) != hash) {
            return ProtocolValidator.error(404, "chunk_not_found")
        }
        touch(directory)
        return LanHttpResponse(200, target.readBytes(), "application/octet-stream", mapOf(
            "X-Chunk-Length" to length.toString(),
            "X-Chunk-Sha256" to hash,
        ))
    }

    private fun complete(
        request: LanHttpRequest,
        directory: File,
        manifestFile: File,
        peer: AuthenticatedPeer,
    ): LanHttpResponse {
        val incoming = readManifest(request.body, peer)
        val count = incoming.getInt("chunk_count")
        val staging = readStaging(directory, peer) ?: throw ProtocolFailure("blob_staging_missing")
        require(staging.getInt("chunk_count") == count) { "blob_staging_conflict" }
        val chunks = incoming.getJSONArray("chunks")
        var actualTotal = 0L
        for (index in 0 until count) {
            val expected = chunks.getJSONObject(index)
            val file = File(directory, "$index.chunk")
            val expectedLength = expected.getInt("length")
            val expectedHash = expected.getString("sha256")
            require(file.isFile && file.length() == expectedLength.toLong() && sha256File(file) == expectedHash)
            actualTotal = Math.addExact(actualTotal, file.length())
        }
        require(actualTotal == incoming.getLong("ciphertext_total_bytes"))
        val normalized = manifestBytes(peer.spaceId, peer.keyEpoch, chunks, actualTotal)
        if (manifestFile.isFile) {
            val existing = readManifest(manifestFile.readBytes(), peer)
            return if (sameManifest(existing, incoming)) LanHttpResponse(200, manifestFile.readBytes())
            else ProtocolValidator.error(409, "blob_frozen")
        }
        write(directory, manifestFile, normalized)
        return LanHttpResponse(200, normalized)
    }

    private fun readManifest(bytes: ByteArray, peer: AuthenticatedPeer): JSONObject {
        val json = JSONObject(bytes.decodeToString())
        val allowed = setOf("protocol_version", "space_id", "key_epoch", "chunk_count", "chunks", "ciphertext_total_bytes")
        require(json.keys().asSequence().toSet() == allowed)
        require(json.getInt("protocol_version") == 2 && json.getString("space_id") == peer.spaceId && json.getLong("key_epoch") == peer.keyEpoch)
        val count = json.getInt("chunk_count")
        val total = json.getLong("ciphertext_total_bytes")
        val chunks = json.getJSONArray("chunks")
        require(count in 1..1_000_000 && chunks.length() == count && total >= 30L * count)
        var calculated = 0L
        for (index in 0 until count) {
            val chunk = chunks.getJSONObject(index)
            require(chunk.keys().asSequence().toSet() == setOf("index", "length", "sha256"))
            val length = chunk.getInt("length")
            require(chunk.getInt("index") == index && length in 30..(BLOB_CHUNK_BYTES + 30))
            require(ProtocolValidation.lowerHex(chunk.getString("sha256"), 32))
            calculated = Math.addExact(calculated, length.toLong())
        }
        require(calculated == total)
        return json
    }

    private fun ensureStaging(directory: File, peer: AuthenticatedPeer, count: Int) {
        directory.mkdirs()
        val expected = JSONObject()
            .put("protocol_version", 2)
            .put("space_id", peer.spaceId)
            .put("key_epoch", peer.keyEpoch)
            .put("chunk_count", count)
            .toString().toByteArray()
        val target = File(directory, "staging.json")
        if (target.isFile) {
            val existing = readStaging(directory, peer) ?: throw ProtocolFailure("blob_staging_conflict")
            require(existing.getInt("chunk_count") == count) { "blob_staging_conflict" }
        } else write(directory, target, expected)
    }

    private fun readStaging(directory: File, peer: AuthenticatedPeer): JSONObject? {
        val file = File(directory, "staging.json")
        if (!file.isFile) return null
        return runCatching {
            JSONObject(file.readText()).also {
                require(it.getInt("protocol_version") == 2 && it.getString("space_id") == peer.spaceId && it.getLong("key_epoch") == peer.keyEpoch)
                require(it.getInt("chunk_count") in 1..1_000_000)
            }
        }.getOrElse { throw ProtocolFailure("invalid_blob_staging") }
    }

    private fun sameManifest(left: JSONObject, right: JSONObject): Boolean {
        if (left.getInt("chunk_count") != right.getInt("chunk_count") ||
            left.getLong("ciphertext_total_bytes") != right.getLong("ciphertext_total_bytes")) return false
        val leftChunks = left.getJSONArray("chunks")
        val rightChunks = right.getJSONArray("chunks")
        return (0 until leftChunks.length()).all { index ->
            val a = leftChunks.getJSONObject(index)
            val b = rightChunks.getJSONObject(index)
            a.getInt("index") == b.getInt("index") && a.getInt("length") == b.getInt("length") && a.getString("sha256") == b.getString("sha256")
        }
    }

    private fun blobDirectory(spaceId: String, keyEpoch: Long, blobId: String): File {
        require(ProtocolValidation.uuidV4or7(spaceId) && keyEpoch in 1..Int.MAX_VALUE)
        require(ProtocolValidation.lowerHex(blobId, 32))
        return File(root, "$spaceId/$keyEpoch/$blobId")
    }

    private fun verifiedMetadata(index: Int, length: Int, hash: String): ByteArray = JSONObject()
        .put("index", index).put("length", length).put("sha256", hash).toString().toByteArray()

    private fun manifestBytes(spaceId: String, keyEpoch: Long, chunks: JSONArray, total: Long): ByteArray = JSONObject()
        .put("protocol_version", 2)
        .put("space_id", spaceId)
        .put("key_epoch", keyEpoch)
        .put("chunk_count", chunks.length())
        .put("chunks", chunks)
        .put("ciphertext_total_bytes", total)
        .toString().toByteArray()

    private fun atomicWrite(target: File, bytes: ByteArray) {
        target.parentFile?.mkdirs()
        val temporary = File(target.parentFile, ".${target.name}.${System.nanoTime()}.tmp")
        try {
            FileOutputStream(temporary).use { output -> output.write(bytes); output.fd.sync() }
            try {
                Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(temporary.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
        } finally { temporary.delete() }
    }

    private fun sha256File(file: File): String {
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(128 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                digest.update(buffer, 0, count)
            }
        }
        return ProtocolCrypto.hex(digest.digest())
    }

    private fun calculateUsedBytes(): Long = Files.walk(root.toPath()).use { paths ->
        paths.filter(Files::isRegularFile).mapToLong(Files::size).sum()
    }

    private fun makeRoom(additionalBytes: Long, protected: Set<String>) {
        require(additionalBytes in 0..maxBytes) { "quota_exceeded" }
        if (cachedBytes <= maxBytes - additionalBytes) return
        val allProtected = activeDirectories.keys + protected
        val candidates = cacheDirectories()
            .filter { it.canonicalPath !in allProtected }
            .sortedWith(compareByDescending<File> {
                File(it, "manifest.json").isFile || File(it, "complete.json").isFile
            }.thenBy(File::lastModified))
        for (candidate in candidates) {
            deleteManaged(candidate)
            if (cachedBytes <= maxBytes - additionalBytes) return
        }
        require(cachedBytes <= maxBytes - additionalBytes) { "quota_exceeded" }
    }

    private fun cacheDirectories(): List<File> = root.walkTopDown().maxDepth(4)
        .filter { directory ->
            if (!directory.isDirectory || directory == root) return@filter false
            val children = directory.listFiles().orEmpty()
            children.any(File::isFile) && children.none(File::isDirectory)
        }
        .toList()

    private fun deleteManaged(directory: File) {
        if (!directory.exists()) return
        val before = directorySize(directory)
        directory.deleteRecursively()
        val after = directorySize(directory)
        cachedBytes = (cachedBytes - (before - after)).coerceAtLeast(0L)
        var parent = directory.parentFile
        while (parent != null && parent != root && parent.listFiles().orEmpty().isEmpty()) {
            if (!parent.delete()) break
            parent = parent.parentFile
        }
    }

    private fun directorySize(directory: File): Long = if (!directory.exists()) 0L else
        directory.walkTopDown().filter(File::isFile).sumOf(File::length)
}
