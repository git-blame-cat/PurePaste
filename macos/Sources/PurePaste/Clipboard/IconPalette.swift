import Foundation

/// 三端使用相同的色相分组和明度规则。输入为原图降采样后的预乘 RGBA。
enum IconPalette {
    static let sampleSize = 32
    static let defaultGradient = ("#2B8FF7", "#1B80F4")
    private static let darkMonochrome = ("#1E293B", "#0F172A")

    static func gradient(premultipliedRGBA pixels: [UInt8]) -> (String, String) {
        precondition(pixels.count.isMultiple(of: 4))
        var buckets = [(r: Double, g: Double, b: Double, weight: Double)](repeating: (0, 0, 0, 0), count: 12)
        var totalSampled = 0
        var totalDarkNeutral = 0
        var totalColored = 0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let a = Int(pixels[idx + 3])
            if a < 100 { continue }
            totalSampled += 1

            let alphaF = Double(a) / 255.0
            let r = min(255.0, Double(pixels[idx]) / alphaF)
            let g = min(255.0, Double(pixels[idx + 1]) / alphaF)
            let b = min(255.0, Double(pixels[idx + 2]) / alphaF)

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let delta = maxC - minC
            let brightness = (r + g + b) / 3.0

            if delta < 22 && brightness < 120 {
                totalDarkNeutral += 1
            }

            let (h, s, l) = rgbToHsl(r: r, g: g, b: b)
            if delta < 25 || s < 15 || l < 12 || l > 92 { continue }

            totalColored += 1
            let bucketIdx = min(11, Int(floor(h / 30.0)))
            let weight = (s / 100.0) * 2.0 + (delta / 255.0)
            buckets[bucketIdx].r += r * weight
            buckets[bucketIdx].g += g * weight
            buckets[bucketIdx].b += b * weight
            buckets[bucketIdx].weight += weight
        }

        if totalColored < 8 && Double(totalDarkNeutral) > Double(totalSampled) * 0.1 {
            return darkMonochrome
        }

        var bestIdx = -1
        var maxWeight = 0.0
        for i in 0..<buckets.count where buckets[i].weight > maxWeight {
            maxWeight = buckets[i].weight
            bestIdx = i
        }
        guard bestIdx >= 0, maxWeight > 0 else {
            return defaultGradient
        }

        let best = buckets[bestIdx]
        let avgR = best.r / best.weight
        let avgG = best.g / best.weight
        let avgB = best.b / best.weight
        return harmonizeAppleGradient(r: avgR, g: avgG, b: avgB)
    }

    private static func rgbToHsl(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
        let rf = r / 255.0
        let gf = g / 255.0
        let bf = b / 255.0
        let maxV = max(rf, gf, bf)
        let minV = min(rf, gf, bf)
        let l = (maxV + minV) / 2.0
        var h = 0.0
        var s = 0.0
        if maxV != minV {
            let d = maxV - minV
            s = l > 0.5 ? d / (2.0 - maxV - minV) : d / (maxV + minV)
            if maxV == rf {
                h = (gf - bf) / d + (gf < bf ? 6.0 : 0.0)
            } else if maxV == gf {
                h = (bf - rf) / d + 2.0
            } else {
                h = (rf - gf) / d + 4.0
            }
            h /= 6.0
        }
        return (h * 360.0, s * 100.0, l * 100.0)
    }

    private static func hslToHex(h: Double, s: Double, l: Double) -> String {
        let sf = s / 100.0
        let lf = l / 100.0
        let c = (1.0 - abs(2.0 * lf - 1.0)) * sf
        let x = c * (1.0 - abs(((h / 60.0).truncatingRemainder(dividingBy: 2.0)) - 1.0))
        let m = lf - c / 2.0
        let (r1, g1, b1): (Double, Double, Double)
        switch h {
        case 0..<60: (r1, g1, b1) = (c, x, 0)
        case 60..<120: (r1, g1, b1) = (x, c, 0)
        case 120..<180: (r1, g1, b1) = (0, c, x)
        case 180..<240: (r1, g1, b1) = (0, x, c)
        case 240..<300: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        let ri = max(0, min(255, Int(round((r1 + m) * 255.0))))
        let gi = max(0, min(255, Int(round((g1 + m) * 255.0))))
        let bi = max(0, min(255, Int(round((b1 + m) * 255.0))))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    private static func harmonizeAppleGradient(r: Double, g: Double, b: Double) -> (String, String) {
        var (h, s, _) = rgbToHsl(r: r, g: g, b: b)
        s = max(78.0, min(95.0, s))
        if h >= 38.0 && h <= 65.0 {
            h = 36.0
        }
        return (hslToHex(h: h, s: s, l: 58.0), hslToHex(h: h, s: s, l: 51.0))
    }
}
