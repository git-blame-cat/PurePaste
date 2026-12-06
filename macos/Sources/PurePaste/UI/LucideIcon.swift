import AppKit
import SwiftUI

/// 原生 Retina 矢量渲染 EcoPaste 同款 Lucide 24×24 线条图标。
public enum LucideGlyph: Sendable {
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
    case copyCheck
    case trash
    case clipboardPaste
    case clipboardType
    case fileSymlink
    case externalLink
    case mail
    case folderOpen
    case notebookPen
    case alertTriangle
    case x
}

public struct LucideIcon: View {
    public let glyph: LucideGlyph
    public var size: CGFloat = 16
    public var strokeWidth: CGFloat = 1.75
    public var filled: Bool = false

    public init(_ glyph: LucideGlyph, size: CGFloat = 16, strokeWidth: CGFloat = 1.75, filled: Bool = false) {
        self.glyph = glyph
        self.size = size
        self.strokeWidth = strokeWidth
        self.filled = filled
    }

    public var body: some View {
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
    public static func templateNSImage(_ glyph: LucideGlyph, size: CGFloat = 16, strokeWidth: CGFloat = 2.0) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let base = LucidePathCache.path(for: glyph)
            let scaleX = rect.width / 24.0
            let scaleY = rect.height / 24.0
            var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: scaleX, y: scaleY)
            guard let cgPath = base.copy(using: &transform),
                  let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setStrokeColor(NSColor.labelColor.cgColor)
            ctx.setFillColor(NSColor.labelColor.cgColor)
            ctx.setLineWidth(strokeWidth * (size / 24.0))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            if glyph == .moreHorizontal {
                ctx.addPath(cgPath)
                ctx.drawPath(using: .fillStroke)
            } else {
                ctx.addPath(cgPath)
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
        let scaleX = rect.width / 24.0
        let scaleY = rect.height / 24.0
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: scaleX, y: scaleY)
        return Path(base.copy(using: &transform) ?? base)
    }
}

private enum LucidePathCache {
    private static let lock = NSLock()
    private static let specs: [LucideGlyph: (paths: [String], circles: [(CGFloat, CGFloat, CGFloat)], rects: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)])] = [
        .search: (["m21 21l-4.34-4.34"], [(11, 11, 8)], []),
        .history: (["M3 12a9 9 0 1 0 9-9a9.75 9.75 0 0 0-6.74 2.74L3 8", "M3 3v5h5m4-1v5l4 2"], [], []),
        .star: (["M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.12 2.12 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.12 2.12 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.12 2.12 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.12 2.12 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.12 2.12 0 0 0 1.597-1.16z"], [], []),
        .plus: (["M5 12h14m-7-7v14"], [], []),
        .wifi: (["M12 20h.01M2 8.82a15 15 0 0 1 20 0M5 12.859a10 10 0 0 1 14 0m-10.5 3.57a5 5 0 0 1 7 0"], [], []),
        .wifiOff: (["M12 20h.01M8.5 16.429a5 5 0 0 1 7 0M5 12.859a10 10 0 0 1 5.17-2.69m8.83 2.69a10 10 0 0 0-2.007-1.523M2 8.82a15 15 0 0 1 4.177-2.643M22 8.82a15 15 0 0 0-11.288-3.764M2 2l20 20"], [], []),
        .cloud: (["M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9"], [], []),
        .cloudOff: (["M10.94 5.274A7 7 0 0 1 15.71 10h1.79a4.5 4.5 0 0 1 4.222 6.057m-2.926 2.753A4.5 4.5 0 0 1 17.5 19H9A7 7 0 0 1 5.79 5.78M2 2l20 20"], [], []),
        .arrowUpDown: (["m21 16l-4 4l-4-4m4 4V4M3 8l4-4l4 4M7 4v16"], [], []),
        .pin: (["M12 17v5M9 10.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V7a1 1 0 0 1 1-1a2 2 0 0 0 0-4H8a2 2 0 0 0 0 4a1 1 0 0 1 1 1z"], [], []),
        .pinOff: (["M12 17v5m3-12.66V7a1 1 0 0 1 1-1a2 2 0 0 0 0-4H7.89M2 2l20 20M9 9v1.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h11"], [], []),
        .moreHorizontal: ([], [(12, 12, 1), (19, 12, 1), (5, 12, 1)], []),
        .copy: (["M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"], [], [(8, 8, 14, 14, 2)]),
        .circleCheck: (["m9 12l2 2l4-4"], [(12, 12, 10)], []),
        .copyCheck: (["m12 15l2 2l4-4", "M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"], [], [(8, 8, 14, 14, 2)]),
        .trash: (["M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6M3 6h18M8 6V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"], [], []),
        .clipboardPaste: (["M11 14h10M16 4h2a2 2 0 0 1 2 2v1.344M17 18l4-4l-4-4", "M8 4H6a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h12a2 2 0 0 0 1.793-1.113"], [], [(8, 2, 8, 4, 1)]),
        .clipboardType: (["M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2", "M9 12v-1h6v1m-4 5h2m-1-6v6"], [], [(8, 2, 8, 4, 1)]),
        .fileSymlink: (["M4 11V4a2 2 0 0 1 2-2h8a2.4 2.4 0 0 1 1.706.706l3.588 3.588A2.4 2.4 0 0 1 20 8v12a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h7", "M14 2v5a1 1 0 0 0 1 1h5M10 18l3-3l-3-3"], [], []),
        .externalLink: (["M21 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h6m10 0l-9 9m3-9h6v6"], [], []),
        .mail: (["m22 7l-8.991 5.727a2 2 0 0 1-2.009 0L2 7"], [], [(2, 4, 20, 16, 2)]),
        .folderOpen: (["m6 14l1.5-2.9A2 2 0 0 1 9.24 10H20a2 2 0 0 1 1.94 2.5l-1.54 6a2 2 0 0 1-1.95 1.5H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H18a2 2 0 0 1 2 2v2"], [], []),
        .notebookPen: (["M13.4 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-7.4M2 6h4m-4 4h4m-4 4h4m-4 4h4", "M21.378 5.626a1 1 0 1 0-3.004-3.004l-5.01 5.012a2 2 0 0 0-.506.854l-.837 2.87a.5.5 0 0 0 .62.62l2.87-.837a2 2 0 0 0 .854-.506z"], [], []),
        .alertTriangle: (["m21.73 18l-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3M12 9v4m0 4h.01"], [], []),
        .x: (["M18 6L6 18M6 6l12 12"], [], [])
    ]
    nonisolated(unsafe) private static var cache: [LucideGlyph: CGPath] = [:]

    static func path(for glyph: LucideGlyph) -> CGPath {
        lock.lock()
        if let existing = cache[glyph] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let spec = specs[glyph]!
        let p = CGMutablePath()
        for d in spec.paths {
            appendSvgPath(d, into: p)
        }
        for (cx, cy, r) in spec.circles {
            p.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        }
        for (x, y, w, h, rx) in spec.rects {
            p.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerWidth: rx, cornerHeight: rx)
        }

        lock.lock()
        cache[glyph] = p
        lock.unlock()
        return p
    }

    private static func appendSvgPath(_ d: String, into path: CGMutablePath) {
        let chars = Array(d.unicodeScalars)
        var i = 0
        var cmd: UnicodeScalar = "M"
        var cur = CGPoint.zero
        var start = CGPoint.zero
        var lastCtrl: CGPoint?
        var prevCmd: UnicodeScalar = " "

        func skipSep() {
            while i < chars.count && (chars[i] == " " || chars[i] == "," || chars[i] == "\n" || chars[i] == "\t") {
                i += 1
            }
        }
        func hasNumberAhead() -> Bool {
            skipSep()
            guard i < chars.count else { return false }
            let c = chars[i]
            return c == "-" || c == "+" || c == "." || (c >= "0" && c <= "9")
        }
        func nextNum() -> CGFloat {
            skipSep()
            let startIdx = i
            var hasDot = false
            var hasExp = false
            if i < chars.count && (chars[i] == "-" || chars[i] == "+") { i += 1 }
            while i < chars.count {
                let c = chars[i]
                if c >= "0" && c <= "9" {
                    i += 1
                } else if c == "." && !hasDot && !hasExp {
                    hasDot = true
                    i += 1
                } else if (c == "e" || c == "E") && !hasExp {
                    hasExp = true
                    i += 1
                    if i < chars.count && (chars[i] == "-" || chars[i] == "+") { i += 1 }
                } else {
                    break
                }
            }
            let str = String(String.UnicodeScalarView(chars[startIdx..<i]))
            return CGFloat(Double(str) ?? 0)
        }
        func nextFlag() -> Bool {
            skipSep()
            guard i < chars.count else { return false }
            let c = chars[i]
            if c == "0" || c == "1" {
                i += 1
                return c == "1"
            }
            return nextNum() != 0
        }

        while i < chars.count {
            skipSep()
            guard i < chars.count else { break }
            let ch = chars[i]
            if (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z") {
                cmd = ch
                i += 1
            }
            switch cmd {
            case "M", "m":
                let rel = (cmd == "m")
                var first = true
                while hasNumberAhead() {
                    let x = nextNum() + (rel ? cur.x : 0)
                    let y = nextNum() + (rel ? cur.y : 0)
                    let pt = CGPoint(x: x, y: y)
                    if first {
                        path.move(to: pt)
                        start = pt
                        first = false
                    } else {
                        path.addLine(to: pt)
                    }
                    cur = pt
                    lastCtrl = nil
                    prevCmd = cmd
                }
                cmd = rel ? "l" : "L"
            case "L", "l":
                let rel = (cmd == "l")
                while hasNumberAhead() {
                    let pt = CGPoint(x: nextNum() + (rel ? cur.x : 0), y: nextNum() + (rel ? cur.y : 0))
                    path.addLine(to: pt)
                    cur = pt; lastCtrl = nil; prevCmd = cmd
                }
            case "H", "h":
                let rel = (cmd == "h")
                while hasNumberAhead() {
                    cur = CGPoint(x: nextNum() + (rel ? cur.x : 0), y: cur.y)
                    path.addLine(to: cur)
                    lastCtrl = nil; prevCmd = cmd
                }
            case "V", "v":
                let rel = (cmd == "v")
                while hasNumberAhead() {
                    cur = CGPoint(x: cur.x, y: nextNum() + (rel ? cur.y : 0))
                    path.addLine(to: cur)
                    lastCtrl = nil; prevCmd = cmd
                }
            case "C", "c":
                let rel = (cmd == "c")
                while hasNumberAhead() {
                    let ox = rel ? cur.x : 0, oy = rel ? cur.y : 0
                    let c1 = CGPoint(x: nextNum() + ox, y: nextNum() + oy)
                    let c2 = CGPoint(x: nextNum() + ox, y: nextNum() + oy)
                    let end = CGPoint(x: nextNum() + ox, y: nextNum() + oy)
                    path.addCurve(to: end, control1: c1, control2: c2)
                    cur = end; lastCtrl = c2; prevCmd = cmd
                }
            case "S", "s":
                let rel = (cmd == "s")
                while hasNumberAhead() {
                    let ox = rel ? cur.x : 0, oy = rel ? cur.y : 0
                    let c1: CGPoint
                    if let lc = lastCtrl, "CcSs".unicodeScalars.contains(prevCmd) {
                        c1 = CGPoint(x: 2 * cur.x - lc.x, y: 2 * cur.y - lc.y)
                    } else {
                        c1 = cur
                    }
                    let c2 = CGPoint(x: nextNum() + ox, y: nextNum() + oy)
                    let end = CGPoint(x: nextNum() + ox, y: nextNum() + oy)
                    path.addCurve(to: end, control1: c1, control2: c2)
                    cur = end; lastCtrl = c2; prevCmd = cmd
                }
            case "A", "a":
                let rel = (cmd == "a")
                while hasNumberAhead() {
                    let rx = nextNum()
                    let ry = nextNum()
                    let angle = nextNum()
                    let largeArc = nextFlag()
                    let sweep = nextFlag()
                    let end = CGPoint(x: nextNum() + (rel ? cur.x : 0), y: nextNum() + (rel ? cur.y : 0))
                    addSvgArc(into: path, from: cur, to: end, rx: rx, ry: ry, xAxisRotationDeg: angle, largeArc: largeArc, sweep: sweep)
                    cur = end; lastCtrl = nil; prevCmd = cmd
                }
            case "Z", "z":
                path.closeSubpath()
                cur = start; lastCtrl = nil; prevCmd = cmd
            default:
                i += 1
            }
        }
    }

    private static func addSvgArc(
        into path: CGMutablePath,
        from p1: CGPoint,
        to p2: CGPoint,
        rx rxIn: CGFloat,
        ry ryIn: CGFloat,
        xAxisRotationDeg: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) {
        guard p1 != p2 else { return }
        var rx = abs(rxIn), ry = abs(ryIn)
        guard rx > 1e-6, ry > 1e-6 else {
            path.addLine(to: p2)
            return
        }
        let phi = xAxisRotationDeg * .pi / 180.0
        let cosP = cos(phi), sinP = sin(phi)
        let dx2 = (p1.x - p2.x) * 0.5, dy2 = (p1.y - p2.y) * 0.5
        let x1p = cosP * dx2 + sinP * dy2
        let y1p = -sinP * dx2 + cosP * dy2
        let rxSq = rx * rx, rySq = ry * ry, x1pSq = x1p * x1p, y1pSq = y1p * y1p
        let lambda = x1pSq / rxSq + y1pSq / rySq
        var rx2 = rxSq, ry2 = rySq
        if lambda > 1 {
            let s = sqrt(lambda)
            rx *= s; ry *= s
            rx2 = rx * rx; ry2 = ry * ry
        }
        let num = max(0, rx2 * ry2 - rx2 * y1pSq - ry2 * x1pSq)
        let den = rx2 * y1pSq + ry2 * x1pSq
        let factor = (largeArc == sweep ? -1.0 : 1.0) * (den > 1e-9 ? sqrt(num / den) : 0)
        let cxp = factor * (rx * y1p) / ry
        let cyp = factor * -(ry * x1p) / rx
        let cx = cosP * cxp - sinP * cyp + (p1.x + p2.x) * 0.5
        let cy = sinP * cxp + cosP * cyp + (p1.y + p2.y) * 0.5

        func vecAngle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let len = max(1e-9, sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy))
            var ang = acos(max(-1, min(1, dot / len)))
            if ux * vy - uy * vx < 0 { ang = -ang }
            return ang
        }

        let vx1 = (x1p - cxp) / rx, vy1 = (y1p - cyp) / ry
        let vx2 = (-x1p - cxp) / rx, vy2 = (-y1p - cyp) / ry
        let theta1 = vecAngle(1, 0, vx1, vy1)
        var dTheta = vecAngle(vx1, vy1, vx2, vy2)
        if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
        if sweep && dTheta < 0 { dTheta += 2 * .pi }

        let segments = max(1, Int(ceil(abs(dTheta) / (.pi * 0.5))))
        let delta = dTheta / CGFloat(segments)
        let t = (4.0 / 3.0) * tan(delta * 0.25)

        for s in 0..<segments {
            let a1 = theta1 + CGFloat(s) * delta
            let a2 = a1 + delta
            let cos1 = cos(a1), sin1 = sin(a1)
            let cos2 = cos(a2), sin2 = sin(a2)
            let ep1x = rx * (cos1 - t * sin1), ep1y = ry * (sin1 + t * cos1)
            let ep2x = rx * (cos2 + t * sin2), ep2y = ry * (sin2 - t * cos2)
            let epx = rx * cos2, epy = ry * sin2
            let c1 = CGPoint(x: cx + cosP * ep1x - sinP * ep1y, y: cy + sinP * ep1x + cosP * ep1y)
            let c2 = CGPoint(x: cx + cosP * ep2x - sinP * ep2y, y: cy + sinP * ep2x + cosP * ep2y)
            let end = CGPoint(x: cx + cosP * epx - sinP * epy, y: cy + sinP * epx + cosP * epy)
            path.addCurve(to: end, control1: c1, control2: c2)
        }
    }
}
