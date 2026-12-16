import CoreGraphics

/// 主体长边占画布的 13/16。衬底只用于显示，原图用于同步和取色。
enum SourceIconRenderer {
    static func fit(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let source = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space, bitmapInfo: format) else { return image }
        source.setBlendMode(.copy)
        source.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = source.data else { return image }
        var left = w, top = h, right = 0, bottom = 0
        var visible = 0, dark = 0
        for y in 0..<h {
            let row = data.advanced(by: y * source.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w where row[x * 4 + 3] >= 128 {
                visible += 1
                // RGBA 已预乘，亮度和色差阈值也要乘 alpha。
                let i = x * 4
                let r = Int(row[i]), g = Int(row[i + 1]), b = Int(row[i + 2]), a = Int(row[i + 3])
                if r + 2 * g + b < 2 * a && (max(r, g, b) - min(r, g, b)) * 5 < a {
                    dark += 1
                }
                left = min(left, x)
                top = min(top, y)
                right = max(right, x + 1)
                bottom = max(bottom, y + 1)
            }
        }
        let edge = max(right - left, bottom - top)
        guard edge > 0 else { return image }
        let side = (edge * 16 + 6) / 13
        let dx = (side - left - right) / 2
        let dy = (side - top - bottom) / 2
        let needsBacking = visible * 10 <= (right - left) * (bottom - top) * 7 && dark * 5 >= visible * 3
        if !needsBacking && side == w && side == h && dx == 0 && dy == 0 { return image }
        guard let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space, bitmapInfo: format) else { return image }
        canvas.clear(CGRect(x: 0, y: 0, width: side, height: side))
        if needsBacking {
            let x = left + dx - (edge - (right - left)) / 2
            let y = top + dy - (edge - (bottom - top)) / 2
            let radius = CGFloat(edge) * 0.22
            let rect = CGRect(x: x, y: side - edge - y, width: edge, height: edge)
            canvas.setFillColor(gray: 245.0 / 255.0, alpha: 1)
            canvas.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            canvas.fillPath()
        }
        // 扫描行以左上角为原点，Quartz 绘图坐标以左下角为原点。
        canvas.draw(image, in: CGRect(x: dx, y: side - h - dy, width: w, height: h))
        return canvas.makeImage() ?? image
    }
}
