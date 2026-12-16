package com.purepaste.app.ui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint

/** 只改变显示画布。主体占长边的 13/16，忽略半透明投影。 */
internal fun Bitmap.fitSourceIcon(): Bitmap {
    val pixels = IntArray(width * height)
    getPixels(pixels, 0, width, 0, 0, width, height)
    var left = width
    var top = height
    var right = 0
    var bottom = 0
    var visible = 0
    var dark = 0
    for (y in 0 until height) {
        for (x in 0 until width) {
            val pixel = pixels[y * width + x]
            if ((pixel ushr 24) < 128) continue
            visible++
            val r = Color.red(pixel)
            val g = Color.green(pixel)
            val b = Color.blue(pixel)
            if (r + 2 * g + b < 510 && (maxOf(r, g, b) - minOf(r, g, b)) * 5 < 255) dark++
            left = minOf(left, x)
            top = minOf(top, y)
            right = maxOf(right, x + 1)
            bottom = maxOf(bottom, y + 1)
        }
    }
    val edge = maxOf(right - left, bottom - top)
    if (edge <= 0) return this
    val side = (edge * 16 + 6) / 13
    val dx = (side - left - right) / 2
    val dy = (side - top - bottom) / 2
    // 排除外圈留白，只给镂空深色标志加底。
    val needsBacking = visible * 10 <= (right - left) * (bottom - top) * 7 && dark * 5 >= visible * 3
    if (!needsBacking && side == width && side == height && dx == 0 && dy == 0) return this
    return Bitmap.createBitmap(side, side, Bitmap.Config.ARGB_8888).also { result ->
        result.density = density
        val canvas = Canvas(result)
        if (needsBacking) {
            val x = (left + dx - (edge - (right - left)) / 2).toFloat()
            val y = (top + dy - (edge - (bottom - top)) / 2).toFloat()
            val radius = edge * 0.22f
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.rgb(245, 245, 245)
            }
            canvas.drawRoundRect(x, y, x + edge, y + edge, radius, radius, paint)
        }
        canvas.drawBitmap(this, dx.toFloat(), dy.toFloat(), null)
    }
}
