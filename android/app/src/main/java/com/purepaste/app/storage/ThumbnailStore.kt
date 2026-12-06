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

    /** 降采样解码防 OOM，并把方向校正后的原图真实分辨率回填到数据库。 */
    suspend fun ensureImageThumbnail(item: ClipboardItemEntity, uri: Uri): String? {
        require(item.kind == "image")
        val safeRevision = item.sourceRevision.replace("-", "")
        val finalFile = File(cacheDir, "${item.id}-$safeRevision.webp")
        if (item.thumbnailFile == finalFile.name && finalFile.isFile && finalFile.length() > 0) return finalFile.name

        val orientation = resolver.openInputStream(uri)?.use {
            ExifInterface(it).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
        } ?: ExifInterface.ORIENTATION_NORMAL

        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        val rawWidth = bounds.outWidth
        val rawHeight = bounds.outHeight
        if (rawWidth <= 0 || rawHeight <= 0) return null

        val swapped = orientation in setOf(
            ExifInterface.ORIENTATION_ROTATE_90, ExifInterface.ORIENTATION_ROTATE_270,
            ExifInterface.ORIENTATION_TRANSPOSE, ExifInterface.ORIENTATION_TRANSVERSE,
        )
        val originalWidth = if (swapped) rawHeight else rawWidth
        val originalHeight = if (swapped) rawWidth else rawHeight

        var sample = 1
        while (max(rawWidth / sample, rawHeight / sample) > 960) sample *= 2
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sample }
        val decoded = resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, decodeOpts) } ?: return null
        val oriented = applyOrientation(decoded, orientation)
        if (oriented !== decoded) decoded.recycle()

        val scale = minOf(1.0, 480.0 / max(oriented.width, oriented.height).toDouble())
        val thumbW = max(1, (oriented.width * scale).roundToInt())
        val thumbH = max(1, (oriented.height * scale).roundToInt())
        val thumbnail = if (thumbW == oriented.width && thumbH == oriented.height) oriented
            else Bitmap.createScaledBitmap(oriented, thumbW, thumbH, true)
        if (thumbnail !== oriented) oriented.recycle()

        val temporary = File(cacheDir, ".${finalFile.name}.${System.nanoTime()}.tmp")
        try {
            FileOutputStream(temporary).use { stream ->
                check(thumbnail.compress(Bitmap.CompressFormat.WEBP_LOSSY, 84, stream))
            }
            Files.move(temporary.toPath(), finalFile.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            val committed = dao.commitThumbnail(item.id, item.sourceRevision, finalFile.name, originalWidth, originalHeight)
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
