import AppKit
import SwiftUI

/// 原生 Retina 矢量渲染 EcoPaste 同款 Lucide 24×24 线条图标（零运行时 SVG 解析）。
enum LucideGlyph: Sendable {
    case search
    case history
    case star
    case plus
    case wifi
    case wifiOff
    case cloud
    case cloudOff
    case arrowUpDown
    case pin
    case pinOff
    case moreHorizontal
    case copy
    case circleCheck
    case trash
    case notebookPen
    case x
}

struct LucideIcon: View {
    let glyph: LucideGlyph
    var size: CGFloat = 16
    var strokeWidth: CGFloat = 1.75
    var filled: Bool = false

    init(_ glyph: LucideGlyph, size: CGFloat = 16, strokeWidth: CGFloat = 1.75, filled: Bool = false) {
        self.glyph = glyph
        self.size = size
        self.strokeWidth = strokeWidth
        self.filled = filled
    }

    var body: some View {
        let shape = LucideVectorShape(glyph: glyph)
        let scaledStroke = strokeWidth * (size / 24.0)
        Group {
            if filled || glyph == .moreHorizontal {
                ZStack {
                    shape.fill()
                    shape.stroke(style: StrokeStyle(lineWidth: scaledStroke, lineCap: .round, lineJoin: .round))
                }
            } else {
                shape.stroke(style: StrokeStyle(lineWidth: scaledStroke, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(width: size, height: size)
    }

    @MainActor
    static func templateNSImage(_ glyph: LucideGlyph, size: CGFloat = 16, strokeWidth: CGFloat = 2.0) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let base = LucidePathCache.path(for: glyph)
            var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
                .scaledBy(x: rect.width / 24.0, y: rect.height / 24.0)
            guard let cgPath = base.copy(using: &transform),
                  let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setStrokeColor(NSColor.labelColor.cgColor)
            ctx.setFillColor(NSColor.labelColor.cgColor)
            ctx.setLineWidth(strokeWidth * (size / 24.0))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(cgPath)
            if glyph == .moreHorizontal {
                ctx.drawPath(using: .fillStroke)
            } else {
                ctx.strokePath()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

private struct LucideVectorShape: Shape {
    let glyph: LucideGlyph

    func path(in rect: CGRect) -> Path {
        let base = LucidePathCache.path(for: glyph)
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / 24.0, y: rect.height / 24.0)
        return Path(base.copy(using: &transform) ?? base)
    }
}

private enum LucidePathCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [LucideGlyph: CGPath] = [:]

    static func path(for glyph: LucideGlyph) -> CGPath {
        lock.lock()
        if let existing = cache[glyph] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let p = buildPath(for: glyph)
        lock.lock()
        cache[glyph] = p
        lock.unlock()
        return p
    }

    private static func buildPath(for glyph: LucideGlyph) -> CGPath {
        let p = CGMutablePath()
        func m(_ x: CGFloat, _ y: CGFloat) { p.move(to: CGPoint(x: x, y: y)) }
        func l(_ x: CGFloat, _ y: CGFloat) { p.addLine(to: CGPoint(x: x, y: y)) }
        func c(_ c1x: CGFloat, _ c1y: CGFloat, _ c2x: CGFloat, _ c2y: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            p.addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: c1x, y: c1y), control2: CGPoint(x: c2x, y: c2y))
        }
        func a(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat, _ start: CGFloat, _ delta: CGFloat) {
            p.addRelativeArc(center: CGPoint(x: cx, y: cy), radius: r, startAngle: start, delta: delta)
        }
        func o(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) {
            p.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        }

        switch glyph {
        case .search:
            m(21, 21); l(16.66, 16.66); o(11, 11, 8)
        case .history:
            m(3, 12); a(12, 12, 9, 3.142, -4.712); a(12.037, 12.75, 9.75, -1.575, -0.765)
            l(3, 8); m(3, 3); l(3, 8); l(8, 8)
            m(12, 7); l(12, 12); l(16, 14)
        case .star:
            m(11.525, 2.295); a(12, 2.53, 0.53, -2.682, 2.222); l(14.785, 6.974)
            a(16.686, 6.036, 2.12, 2.683, -0.968); l(21.546, 8.89); a(21.47, 9.415, 0.53, -1.427, 2.225)
            l(18.104, 13.432); a(19.582, 14.951, 2.12, -2.343, -0.969); l(18.375, 20.45)
            a(17.853, 20.542, 0.53, -0.175, 2.235); l(12.986, 18.582); a(11.999, 20.458, 2.12, -1.087, -0.968)
            l(6.396, 21.01); a(6.148, 20.542, 0.53, 1.084, 2.231); l(6.507, 15.311)
            a(4.418, 14.952, 2.12, 0.17, -0.97); l(2.16, 9.795); a(2.528, 9.414, 0.53, 2.339, 2.233)
            l(7.619, 8.134); a(7.315, 6.036, 2.12, 1.427, -0.968); p.closeSubpath()
        case .plus:
            m(5, 12); l(19, 12); m(12, 5); l(12, 19)
        case .wifi:
            m(12, 20); l(12.01, 20); m(2, 8.82); a(12, 20, 15, -2.301, 1.459)
            m(5, 12.859); a(12, 20, 10, -2.346, 1.551); m(8.5, 16.429); a(12, 20, 5, -2.346, 1.551)
        case .wifiOff:
            m(12, 20); l(12.01, 20); m(8.5, 16.429); a(12, 20, 5, -2.346, 1.551)
            m(5, 12.859); a(12, 20, 10, -2.346, 0.591); m(19, 12.859); a(12, 20, 10, -0.795, -0.253)
            m(2, 8.82); a(11.999, 20.001, 15, -2.3, 0.331); m(22, 8.82); a(12, 20.001, 15, -0.841, -0.816)
            m(2, 2); l(22, 22)
        case .cloud:
            m(17.5, 19); l(9, 19); a(9.002, 12, 7, 1.571, 4.422)
            l(17.5, 10); a(17.5, 14.5, 4.5, -1.571, 3.142)
        case .cloudOff:
            m(10.94, 5.274); a(9.002, 12, 7, -1.29, 1); l(17.5, 10)
            a(17.5, 14.5, 4.5, -1.571, 1.924); m(18.796, 18.81); a(17.502, 14.5, 4.5, 1.279, 0.292)
            l(9, 19); a(9.001, 12, 7, 1.571, 2.665); m(2, 2); l(22, 22)
        case .arrowUpDown:
            m(21, 16); l(17, 20); l(13, 16); m(17, 20); l(17, 4)
            m(3, 8); l(7, 4); l(11, 8); m(7, 4); l(7, 20)
        case .pin:
            m(12, 17); l(12, 22); m(9, 10.76); a(7, 10.759, 2, 0.001, 1.109)
            l(6.11, 13.45); a(7, 15.241, 2, -2.032, -1.109); l(5, 16); a(6, 16, 1, 3.142, -1.571)
            l(18, 17); a(18, 16, 1, 1.571, -1.571); l(19, 15.24); a(17, 15.241, 2, -0.001, -1.109)
            l(16.11, 12.55); a(17, 10.759, 2, 2.032, 1.109); l(15, 7); a(16, 7, 1, 3.142, 1.571)
            a(16, 4, 2, 1.571, -3.142); l(8, 2); a(8, 4, 2, -1.571, -3.142); a(8, 7, 1, -1.571, 1.571)
            p.closeSubpath()
        case .pinOff:
            m(12, 17); l(12, 22); m(15, 9.34); l(15, 7)
            a(16, 7, 1, 3.142, 1.571); a(16, 4, 2, 1.571, -3.142); l(7.89, 2); m(2, 2); l(22, 22)
            m(9, 9); l(9, 10.76); a(7, 10.759, 2, 0.001, 1.109); l(6.11, 13.45)
            a(7, 15.241, 2, -2.032, -1.109); l(5, 16); a(6, 16, 1, 3.142, -1.571); l(17, 17)
        case .moreHorizontal:
            o(12, 12, 1); o(19, 12, 1); o(5, 12, 1)
        case .copy:
            m(4, 16); c(2.9, 16, 2, 15.1, 2, 14); l(2, 4)
            c(2, 2.9, 2.9, 2, 4, 2); l(14, 2); c(15.1, 2, 16, 2.9, 16, 4)
            p.addRoundedRect(in: CGRect(x: 8, y: 8, width: 14, height: 14), cornerWidth: 2, cornerHeight: 2)
        case .circleCheck:
            m(9, 12); l(11, 14); l(15, 10); o(12, 12, 10)
        case .trash:
            m(19, 6); l(19, 20); a(17, 20, 2, 0, 1.571); l(7, 22)
            a(7, 20, 2, 1.571, 1.571); l(5, 6); m(3, 6); l(21, 6)
            m(8, 6); l(8, 4); a(10, 4, 2, 3.142, 1.571); l(14, 2)
            a(14, 4, 2, -1.571, 1.571); l(16, 6)
        case .notebookPen:
            m(13.4, 2); l(6, 2); a(6, 4, 2, -1.571, -1.571); l(4, 20)
            a(6, 20, 2, 3.142, -1.571); l(18, 22); a(18, 20, 2, 1.571, -1.571); l(20, 12.6)
            m(2, 6); l(6, 6); m(2, 10); l(6, 10); m(2, 14); l(6, 14); m(2, 18); l(6, 18)
            m(21.378, 5.626); a(19.876, 4.124, 2.124, 0.785, -3.142); l(13.364, 7.634)
            a(14.778, 9.049, 2, -2.356, -0.502); l(12.021, 11.358); a(12.501, 11.498, 0.5, -2.858, -2.138)
            l(15.511, 11.141); a(14.95, 9.221, 2, 1.287, -0.502); p.closeSubpath()
        case .x:
            m(18, 6); l(6, 18); m(6, 6); l(18, 18)
        }
        return p
    }
}
