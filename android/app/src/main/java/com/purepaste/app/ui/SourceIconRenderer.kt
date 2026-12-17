package com.purepaste.app.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect

/** 只改变显示画布。主体占长边的 13/16，忽略半透明投影。 */
internal fun Bitmap.fitSourceIcon(): Bitmap {
    val pixels = IntArray(width * height)
    getPixels(pixels, 0, width, 0, 0, width, height)
    val bounds = Rect()
    for (y in 0 until height) {
        for (x in 0 until width) {
            if ((pixels[y * width + x] ushr 24) < 128) continue
            bounds.union(x, y, x + 1, y + 1)
        }
    }
    if (bounds.isEmpty) return this
    val edge = maxOf(bounds.width(), bounds.height())
    val side = (edge * 16 + 6) / 13
    val dx = (side - bounds.left - bounds.right) / 2
    val dy = (side - bounds.top - bounds.bottom) / 2
    if (side == width && side == height && dx == 0 && dy == 0) return this
    return Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888).also { result ->
        result.density = density
        Canvas(result).drawBitmap(this, dx.toFloat(), dy.toFloat(), null)
    }
}
