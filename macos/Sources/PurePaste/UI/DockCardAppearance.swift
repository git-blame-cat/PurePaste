import SwiftUI

/// 卡片的轮廓、投影和光晕使用同一份状态，选中优先于悬停。
@MainActor
struct DockCardAppearance {
    static let toolbarHeight: CGFloat = 52
    static let stripMargin: CGFloat = 22
    static let stripSpacing: CGFloat = 12
    static let bottomPadding: CGFloat = 10

    static func cardSize(stripHeight: CGFloat) -> CGSize {
        let height = max(182, stripHeight - bottomPadding - 2 * shell)
        return CGSize(width: height - 2, height: height)
    }

    static let headerHeight: CGFloat = 46
    static let iconSize: CGFloat = 38
    static let shell: CGFloat = 2
    static let lift: CGFloat = 12
    static let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    let accent: Color
    let isDark: Bool
    let isSelected: Bool
    let isHovered: Bool

    var surface: Color { isDark ? Color(hex: "#262626") : Color.white }
    var borderWidth: CGFloat { isSelected ? 1.5 : 0.5 }
    var borderColor: Color {
        if isSelected {
            return isDark ? Color.white.opacity(0.28) : accent.opacity(0.32)
        }
        return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
    }

    var shadowColor: Color {
        if isSelected {
            return isDark ? Color.black.opacity(0.56) : Color(hex: "#0F172A").opacity(0.20)
        }
        if isHovered {
            return Color.black.opacity(isDark ? 0.30 : 0.10)
        }
        return Color.black.opacity(isDark ? 0.18 : 0.05)
    }
    var shadowRadius: CGFloat { isSelected ? 18 : (isHovered ? 6 : 3) }
    var shadowOffset: CGFloat { isSelected ? 13 : (isHovered ? 2 : 1) }

    @ViewBuilder var glow: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(accent.opacity(isDark ? 0.50 : 0.34))
                .padding(.horizontal, 6)
                .padding(.top, 14)
                .padding(.bottom, 1)
                .blur(radius: 18)
                .offset(y: 11)
                .allowsHitTesting(false)
        }
    }
}
