package com.purepaste.app.storage

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.net.Uri
import androidx.exifinterface.media.ExifInterface
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import kotlin.math.max
import kotlin.math.roundToInt

class ThumbnailStore(
    private val resolver: ContentResolver,
    private val cacheDir: File,
    private val dao: ClipboardDao,
) {
    init { cacheDir.mkdirs() }

    suspend fun ensureImageThumbnail(item: ClipboardItemEntity, uri: Uri): String? {
        require(item.kind == "image")
        val safeRevision = item.sourceRevision.replace("-", "")
        val finalFile = File(cacheDir, "${item.id}-$safeRevision.webp")
        if (item.thumbnailFile == finalFile.name && finalFile.isFile && finalFile.length() > 0) return finalFile.name

        val orientation = resolver.openInputStream(uri)?.use { ExifInterface(it).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL) }
            ?: ExifInterface.ORIENTATION_NORMAL
        val decoded = resolver.openInputStream(uri)?.use(BitmapFactory::decodeStream) ?: return null
        val oriented = applyOrientation(decoded, orientation)
        if (oriented !== decoded) decoded.recycle()
        val scale = minOf(1.0, 480.0 / max(oriented.width, oriented.height).toDouble())
        val width = max(1, (oriented.width * scale).roundToInt())
        val height = max(1, (oriented.height * scale).roundToInt())
        val thumbnail = if (width == oriented.width && height == oriented.height) oriented else Bitmap.createScaledBitmap(oriented, width, height, true)
        if (thumbnail !== oriented) oriented.recycle()

        val temporary = File(cacheDir, ".${finalFile.name}.${System.nanoTime()}.tmp")
        try {
            FileOutputStream(temporary).use { stream ->
                check(thumbnail.compress(Bitmap.CompressFormat.WEBP_LOSSY, 84, stream))
                stream.fd.sync()
            }
            Files.move(temporary.toPath(), finalFile.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            val committed = dao.commitThumbnail(item.id, item.sourceRevision, finalFile.name, width, height)
            if (committed != 1) {
                finalFile.delete()
                return null
            }
            cacheDir.listFiles { file -> file.name.startsWith("${item.id}-") && file.name != finalFile.name }?.forEach(File::delete)
            return finalFile.name
        } finally {
            thumbnail.recycle()
            temporary.delete()
        }
    }

    private fun applyOrientation(bitmap: Bitmap, orientation: Int): Bitmap {
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> { matrix.setRotate(180f); matrix.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_TRANSPOSE -> { matrix.setRotate(90f); matrix.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> { matrix.setRotate(-90f); matrix.postScale(-1f, 1f) }
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(-90f)
            else -> return bitmap
        }
        return Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    }
}
