import CoreGraphics
import Foundation
import ImageIO

enum SourceIconFiles {
    static let maxPixels = 256
    static let published = Notification.Name("PurePaste.sourceIconPublished")

    static func notifyPublished(_ url: URL) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: published, object: url.path)
        }
    }

    // 历史图标与后补图标共用采样流程，文件暂缺或无法解码时保留原配色。
    @discardableResult
    static func refreshAccents(db: Database, hashes: [String]) -> Bool {
        var colors: [(String, String, String)] = []
        for hash in hashes {
            let url = db.dataDir.appendingPathComponent("app-icons/\(hash).png")
            guard let png = try? Data(contentsOf: url),
                  let (start, end) = gradient(fromPngData: png) else { continue }
            colors.append((hash, start, end))
        }
        return db.updateAppAccents(colors)
    }

    static func gradient(fromPngData pngData: Data) -> (String, String)? {
        guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        let size = IconPalette.sampleSize
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        return drawn ? IconPalette.gradient(premultipliedRGBA: pixels) : nil
    }
}
