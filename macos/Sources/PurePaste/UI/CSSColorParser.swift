import AppKit
import SwiftUI

/// 解析 CSS 颜色与渐变字符串（对齐 EcoPaste 颜色卡片视觉效果）：
/// 支持 `#RGB/#RGBA/#RRGGBB/#RRGGBBAA`、`rgb/rgba/hsl/hsla/hwb`、`oklch/oklab`、以及 `linear/radial/conic-gradient`。
public enum CSSColorParser {
    public enum ParsedBrush {
        case solid(Color)
        case linear(LinearGradient)
        case radial(RadialGradient)
        case angular(AngularGradient)
    }

    public static func parse(_ raw: String) -> ParsedBrush? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("repeating-linear-gradient(") || lower.hasPrefix("linear-gradient(") {
            if let gradient = parseLinearGradient(trimmed) { return .linear(gradient) }
        }
        if lower.hasPrefix("repeating-radial-gradient(") || lower.hasPrefix("radial-gradient(") {
            if let gradient = parseRadialGradient(trimmed) { return .radial(gradient) }
        }
        if lower.hasPrefix("repeating-conic-gradient(") || lower.hasPrefix("conic-gradient(") {
            if let gradient = parseConicGradient(trimmed) { return .angular(gradient) }
        }
        if let color = parseSingleColor(trimmed) {
            return .solid(color)
        }
        return nil
    }

    public static func parseSingleColor(_ raw: String) -> Color? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") {
            return parseHex(s)
        }
        let lower = s.lowercased()
        guard let open = lower.firstIndex(of: "("), lower.hasSuffix(")") else { return nil }
        let fn = String(lower[..<open]).trimmingCharacters(in: .whitespaces)
        let inner = String(s[lower.index(after: open)..<lower.index(before: lower.endIndex)])
        switch fn {
        case "rgb", "rgba":
            return parseRgb(inner)
        case "hsl", "hsla":
            return parseHsl(inner)
        case "hwb":
            return parseHwb(inner)
        case "oklch":
            return parseOklch(inner)
        case "oklab":
            return parseOklab(inner)
        default:
            return nil
        }
    }

    public static func parseHex(_ raw: String) -> Color? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.hasPrefix("#") else { return nil }
        let hex = String(cleaned.dropFirst())
        guard hex.allSatisfy(\.isHexDigit) else { return nil }
        let expanded: String
        switch hex.count {
        case 3:
            expanded = hex.map { "\($0)\($0)" }.joined() + "FF"
        case 4:
            expanded = hex.map { "\($0)\($0)" }.joined()
        case 6:
            expanded = hex + "FF"
        case 8:
            expanded = hex
        default:
            return nil
        }
        var value: UInt64 = 0
        guard Scanner(string: expanded).scanHexInt64(&value) else { return nil }
        let r = Double((value >> 24) & 0xFF) / 255.0
        let g = Double((value >> 16) & 0xFF) / 255.0
        let b = Double((value >> 8) & 0xFF) / 255.0
        let a = Double(value & 0xFF) / 255.0
        return Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    private static func splitColorArgs(_ inner: String) -> (channels: [String], alpha: Double) {
        let slashParts = inner.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let alpha = slashParts.count == 2 ? parseUnitOrPercent(slashParts[1], hundredScale: 1.0) : 1.0
        let rawList = slashParts[0]
        let tokens: [String]
        if rawList.contains(",") {
            tokens = rawList.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        } else {
            tokens = rawList.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        if slashParts.count == 1, tokens.count == 4 {
            return (Array(tokens.prefix(3)), parseUnitOrPercent(tokens[3], hundredScale: 1.0))
        }
        return (Array(tokens.prefix(3)), alpha)
    }

    private static func parseUnitOrPercent(_ token: String, hundredScale: Double) -> Double {
        let t = token.trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("%"), let v = Double(t.dropLast()) {
            return (v / 100.0) * hundredScale
        }
        return Double(t) ?? 0
    }

    private static func parseAngleDegrees(_ token: String) -> Double {
        let t = token.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasSuffix("deg"), let v = Double(t.dropLast(3)) { return v }
        if t.hasSuffix("rad"), let v = Double(t.dropLast(3)) { return v * 180.0 / .pi }
        if t.hasSuffix("grad"), let v = Double(t.dropLast(4)) { return v * 0.9 }
        if t.hasSuffix("turn"), let v = Double(t.dropLast(4)) { return v * 360.0 }
        return Double(t) ?? 0
    }

    private static func parseRgb(_ inner: String) -> Color? {
        let (c, a) = splitColorArgs(inner)
        guard c.count >= 3 else { return nil }
        let r = max(0, min(1, parseUnitOrPercent(c[0], hundredScale: 255.0) / 255.0))
        let g = max(0, min(1, parseUnitOrPercent(c[1], hundredScale: 255.0) / 255.0))
        let b = max(0, min(1, parseUnitOrPercent(c[2], hundredScale: 255.0) / 255.0))
        return Color(.sRGB, red: r, green: g, blue: b, opacity: max(0, min(1, a)))
    }

    private static func parseHsl(_ inner: String) -> Color? {
        let (c, a) = splitColorArgs(inner)
        guard c.count >= 3 else { return nil }
        var h = parseAngleDegrees(c[0]).truncatingRemainder(dividingBy: 360.0)
        if h < 0 { h += 360.0 }
        let s = max(0, min(1, parseUnitOrPercent(c[1], hundredScale: 100.0) / 100.0))
        let l = max(0, min(1, parseUnitOrPercent(c[2], hundredScale: 100.0) / 100.0))
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        func hue2rgb(_ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1 / 6 { return p + (q - p) * 6 * t }
            if t < 1 / 2 { return q }
            if t < 2 / 3 { return p + (q - p) * (2 / 3 - t) * 6 }
            return p
        }
        let hNorm = h / 360.0
        return Color(.sRGB, red: hue2rgb(hNorm + 1 / 3), green: hue2rgb(hNorm), blue: hue2rgb(hNorm - 1 / 3), opacity: max(0, min(1, a)))
    }

    private static func parseHwb(_ inner: String) -> Color? {
        let (c, a) = splitColorArgs(inner)
        guard c.count >= 3 else { return nil }
        var h = parseAngleDegrees(c[0]).truncatingRemainder(dividingBy: 360.0)
        if h < 0 { h += 360.0 }
        let w = max(0, min(1, parseUnitOrPercent(c[1], hundredScale: 100.0) / 100.0))
        let b = max(0, min(1, parseUnitOrPercent(c[2], hundredScale: 100.0) / 100.0))
        if w + b >= 1 {
            let gray = w / (w + b)
            return Color(.sRGB, red: gray, green: gray, blue: gray, opacity: max(0, min(1, a)))
        }
        let ns = NSColor(hue: CGFloat(h / 360.0), saturation: 1, brightness: 1, alpha: 1).usingColorSpace(.sRGB)
        let r0 = Double(ns?.redComponent ?? 0), g0 = Double(ns?.greenComponent ?? 0), b0 = Double(ns?.blueComponent ?? 0)
        let factor = 1.0 - w - b
        return Color(.sRGB, red: r0 * factor + w, green: g0 * factor + w, blue: b0 * factor + w, opacity: max(0, min(1, a)))
    }

    private static func parseOklch(_ inner: String) -> Color? {
        let (c, a) = splitColorArgs(inner)
        guard c.count >= 3 else { return nil }
        let l = parseUnitOrPercent(c[0], hundredScale: 1.0)
        let chroma = parseUnitOrPercent(c[1], hundredScale: 0.4)
        let hRad = parseAngleDegrees(c[2]) * .pi / 180.0
        return oklabToColor(l: l, a: chroma * cos(hRad), b: chroma * sin(hRad), alpha: a)
    }

    private static func parseOklab(_ inner: String) -> Color? {
        let (c, a) = splitColorArgs(inner)
        guard c.count >= 3 else { return nil }
        let l = parseUnitOrPercent(c[0], hundredScale: 1.0)
        let av = parseUnitOrPercent(c[1], hundredScale: 0.4)
        let bv = parseUnitOrPercent(c[2], hundredScale: 0.4)
        return oklabToColor(l: l, a: av, b: bv, alpha: a)
    }

    private static func oklabToColor(l: Double, a: Double, b: Double, alpha: Double) -> Color {
        let l_ = l + 0.3963377774 * a + 0.2158037573 * b
        let m_ = l - 0.1055613458 * a - 0.0638541728 * b
        let s_ = l - 0.0894841775 * a - 1.2914855480 * b
        let ll = l_ * l_ * l_, mm = m_ * m_ * m_, ss = s_ * s_ * s_
        let rLin = +4.0767416621 * ll - 3.3077115913 * mm + 0.2309699292 * ss
        let gLin = -1.2684380046 * ll + 2.6097574011 * mm - 0.3413193965 * ss
        let bLin = -0.0041960863 * ll - 0.7034186147 * mm + 1.7076147010 * ss
        func srgb(_ x: Double) -> Double {
            let v = max(0, min(1, x))
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
        }
        return Color(.sRGB, red: srgb(rLin), green: srgb(gLin), blue: srgb(bLin), opacity: max(0, min(1, alpha)))
    }

    private static func splitTopLevelCommas(_ inner: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        for ch in inner {
            if ch == "(" { depth += 1 }
            else if ch == ")" { depth = max(0, depth - 1) }
            if ch == "," && depth == 0 {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty { result.append(last) }
        return result
    }

    private static func parseStops(_ stopStrings: [String]) -> [Gradient.Stop] {
        var colors: [(Color, CGFloat?)] = []
        for s in stopStrings {
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            // Find last whitespace at paren depth 0 for optional stop position
            var depth = 0
            var splitIdx: String.Index?
            for idx in trimmed.indices {
                let ch = trimmed[idx]
                if ch == "(" { depth += 1 }
                else if ch == ")" { depth = max(0, depth - 1) }
                else if ch.isWhitespace && depth == 0 { splitIdx = idx }
            }
            if let splitIdx {
                let head = String(trimmed[..<splitIdx]).trimmingCharacters(in: .whitespaces)
                let tail = String(trimmed[splitIdx...]).trimmingCharacters(in: .whitespaces)
                if let col = parseSingleColor(head), tail.hasSuffix("%"), let pct = Double(tail.dropLast()) {
                    colors.append((col, CGFloat(max(0, min(1, pct / 100.0)))))
                    continue
                }
            }
            if let col = parseSingleColor(trimmed) {
                colors.append((col, nil))
            }
        }
        guard colors.count >= 2 else {
            if let single = colors.first { return [.init(color: single.0, location: 0), .init(color: single.0, location: 1)] }
            return []
        }
        let n = colors.count
        return colors.enumerated().map { idx, entry in
            let loc = entry.1 ?? (CGFloat(idx) / CGFloat(n - 1))
            return Gradient.Stop(color: entry.0, location: loc)
        }
    }

    private static func parseLinearGradient(_ raw: String) -> LinearGradient? {
        guard let open = raw.firstIndex(of: "("), raw.hasSuffix(")") else { return nil }
        let inner = String(raw[raw.index(after: open)..<raw.index(before: raw.endIndex)])
        var args = splitTopLevelCommas(inner)
        guard !args.isEmpty else { return nil }
        var startPoint = UnitPoint.top
        var endPoint = UnitPoint.bottom
        let firstLower = args[0].lowercased()
        if firstLower.hasPrefix("to ") || firstLower.hasSuffix("deg") || firstLower.hasSuffix("turn") || firstLower.hasSuffix("rad") {
            let dir = args.removeFirst().lowercased()
            let angleDeg: Double
            if dir.hasPrefix("to ") {
                let parts = Set(dir.dropFirst(3).split(whereSeparator: \.isWhitespace).map(String.init))
                switch parts {
                case ["top"]: angleDeg = 0
                case ["right"]: angleDeg = 90
                case ["bottom"]: angleDeg = 180
                case ["left"]: angleDeg = 270
                case ["top", "right"]: angleDeg = 45
                case ["bottom", "right"]: angleDeg = 135
                case ["bottom", "left"]: angleDeg = 225
                case ["top", "left"]: angleDeg = 315
                default: angleDeg = 180
                }
            } else {
                angleDeg = parseAngleDegrees(dir)
            }
            let rad = angleDeg * .pi / 180.0
            let dx = sin(rad) * 0.5
            let dy = -cos(rad) * 0.5
            startPoint = UnitPoint(x: 0.5 - dx, y: 0.5 - dy)
            endPoint = UnitPoint(x: 0.5 + dx, y: 0.5 + dy)
        }
        let stops = parseStops(args)
        guard !stops.isEmpty else { return nil }
        return LinearGradient(stops: stops, startPoint: startPoint, endPoint: endPoint)
    }

    private static func parseRadialGradient(_ raw: String) -> RadialGradient? {
        guard let open = raw.firstIndex(of: "("), raw.hasSuffix(")") else { return nil }
        let inner = String(raw[raw.index(after: open)..<raw.index(before: raw.endIndex)])
        var args = splitTopLevelCommas(inner)
        if !args.isEmpty, parseSingleColor(args[0].split(separator: " ").first.map(String.init) ?? "") == nil {
            args.removeFirst()
        }
        let stops = parseStops(args)
        guard !stops.isEmpty else { return nil }
        return RadialGradient(stops: stops, center: .center, startRadius: 0, endRadius: 90)
    }

    private static func parseConicGradient(_ raw: String) -> AngularGradient? {
        guard let open = raw.firstIndex(of: "("), raw.hasSuffix(")") else { return nil }
        let inner = String(raw[raw.index(after: open)..<raw.index(before: raw.endIndex)])
        var args = splitTopLevelCommas(inner)
        if !args.isEmpty, args[0].lowercased().hasPrefix("from ") || args[0].lowercased().hasPrefix("at ") {
            args.removeFirst()
        }
        let stops = parseStops(args)
        guard !stops.isEmpty else { return nil }
        return AngularGradient(stops: stops, center: .center)
    }
}
