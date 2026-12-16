package com.purepaste.app.clipboard

import java.util.Locale
import kotlin.math.abs
import kotlin.math.roundToInt

/** 从原图的非预乘像素取色，按色相分组并加权生成顶栏渐变。 */
internal object IconPalette {
    const val SAMPLE_SIZE = 32
    private val fallback = "#2B8FF7" to "#1B80F4"
    private val monochrome = "#1E293B" to "#0F172A"

    private class Bucket {
        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var weight = 0.0
    }

    fun gradient(argb: IntArray): Pair<String, String> {
        val buckets = Array(12) { Bucket() }
        var sampled = 0
        var dark = 0
        var colored = 0
        for (pixel in argb) {
            if ((pixel ushr 24) < 100) continue
            sampled++
            val r = (pixel ushr 16 and 255).toDouble()
            val g = (pixel ushr 8 and 255).toDouble()
            val b = (pixel and 255).toDouble()
            val delta = maxOf(r, g, b) - minOf(r, g, b)
            if (delta < 22 && (r + g + b) / 3 < 120) dark++
            if (delta < 25) continue
            val (h, s, l) = hsl(r, g, b)
            if (s < 15 || l < 12 || l > 92) continue
            colored++
            val w = s / 100 * 2 + delta / 255
            val bucket = buckets[(h / 30).toInt().coerceIn(0, 11)]
            bucket.red += r * w
            bucket.green += g * w
            bucket.blue += b * w
            bucket.weight += w
        }
        if (colored < 8 && dark > sampled * 0.1) return monochrome
        val best = buckets.maxBy { it.weight }
        val w = best.weight
        if (w == 0.0) return fallback
        val (hue, saturation) = hsl(best.red / w, best.green / w, best.blue / w)
        val h = if (hue in 38.0..65.0) 36.0 else hue
        val s = saturation.coerceIn(78.0, 95.0)
        return hex(h, s, 58.0) to hex(h, s, 51.0)
    }

    private fun hsl(red: Double, green: Double, blue: Double): Triple<Double, Double, Double> {
        val r = red / 255
        val g = green / 255
        val b = blue / 255
        val high = maxOf(r, g, b)
        val low = minOf(r, g, b)
        val l = (high + low) / 2
        val d = high - low
        if (d == 0.0) return Triple(0.0, 0.0, l * 100)
        val s = if (l > 0.5) d / (2 - high - low) else d / (high + low)
        val h = when (high) {
            r -> (g - b) / d + (if (g < b) 6.0 else 0.0)
            g -> (b - r) / d + 2
            else -> (r - g) / d + 4
        }
        return Triple(h / 6 * 360, s * 100, l * 100)
    }

    private fun hex(h: Double, s: Double, lightness: Double): String {
        val l = lightness / 100
        val c = (1 - abs(2 * l - 1)) * (s / 100)
        val x = c * (1 - abs(h / 60 % 2 - 1))
        val m = l - c / 2
        val (r, g, b) = when {
            h < 60 -> Triple(c, x, 0.0)
            h < 120 -> Triple(x, c, 0.0)
            h < 180 -> Triple(0.0, c, x)
            h < 240 -> Triple(0.0, x, c)
            h < 300 -> Triple(x, 0.0, c)
            else -> Triple(c, 0.0, x)
        }
        fun channel(value: Double) = ((value + m) * 255).roundToInt().coerceIn(0, 255)
        return String.format(Locale.ROOT, "#%02X%02X%02X", channel(r), channel(g), channel(b))
    }
}
