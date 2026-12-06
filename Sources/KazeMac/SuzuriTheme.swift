import AppKit
import SwiftUI

public enum SuzuriColors {
    public static let base = Color(hex: 0x141413)
    public static let surface = Color(hex: 0x1D1C1A)
    public static let surfaceAlt = Color(hex: 0x262522)
    public static let ivory = Color(hex: 0xF2EFE9)
    public static let mist = Color(hex: 0x9A958B)
    public static let faint = Color(hex: 0x6A665E)
    public static let hairline = Color(hex: 0x2E2C28)
    public static let persimmon = Color(hex: 0xE05A3A)
    public static let persimmonSoft = Color(hex: 0xE05A3A).opacity(0.14)
    public static let persimmonHighlight = Color(hex: 0xF8B49E)
    public static let celadon = Color(hex: 0x7FA88E)
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

/// Subtle Suzuri architectural 20pt hairline grid background rendered from a single
/// cached 20x20pt tile (avoids SwiftUI Canvas / Metal shader compilation & per-frame redraws).
public struct SuzuriGridBackground: View {
    private static let tileImage: NSImage = {
        let size = NSSize(width: 20, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor(srgbRed: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x13 / 255.0, alpha: 1.0).setFill()
            rect.fill()

            NSColor(srgbRed: 0xF2 / 255.0, green: 0xEF / 255.0, blue: 0xE9 / 255.0, alpha: 0.032).setFill()
            NSRect(x: 0, y: 0, width: 1, height: rect.height).fill()
            NSRect(x: 0, y: rect.height - 1, width: rect.width, height: 1).fill()
            return true
        }
        return image
    }()

    public init() {}

    public var body: some View {
        Image(nsImage: Self.tileImage)
            .resizable(resizingMode: .tile)
            .ignoresSafeArea()
    }
}

/// Minimalist geometric Persimmon (柿) motif — rendered once into a high-DPI cached image
/// instead of a live SwiftUI Canvas pass.
public struct KakiMotif: View {
    private static let cachedImage: NSImage = {
        let logical = NSSize(width: 24, height: 24)
        let image = NSImage(size: logical, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            let celadon = NSColor(srgbRed: 0x7F / 255.0, green: 0xA8 / 255.0, blue: 0x8E / 255.0, alpha: 1.0).cgColor
            let persimmon = NSColor(srgbRed: 0xE0 / 255.0, green: 0x5A / 255.0, blue: 0x3A / 255.0, alpha: 1.0).cgColor
            let highlight = NSColor(srgbRed: 0xF8 / 255.0, green: 0xB4 / 255.0, blue: 0x9E / 255.0, alpha: 0.65).cgColor

            // Stem
            ctx.setStrokeColor(celadon)
            ctx.setLineWidth(1.3)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: 12, y: 3.2))
            ctx.addLine(to: CGPoint(x: 12, y: 6.4))
            ctx.strokePath()

            // Calyx (heta)
            ctx.setFillColor(celadon)
            ctx.move(to: CGPoint(x: 7.8, y: 7.3))
            ctx.addQuadCurve(to: CGPoint(x: 16.2, y: 7.3), control: CGPoint(x: 12, y: 5.3))
            ctx.addLine(to: CGPoint(x: 14.0, y: 8.8))
            ctx.addLine(to: CGPoint(x: 10.0, y: 8.8))
            ctx.closePath()
            ctx.fillPath()

            // Oblate Persimmon Body
            ctx.setFillColor(persimmon)
            ctx.move(to: CGPoint(x: 12, y: 7.6))
            ctx.addCurve(to: CGPoint(x: 5.4, y: 14.5), control1: CGPoint(x: 7.0, y: 7.6), control2: CGPoint(x: 5.0, y: 10.6))
            ctx.addCurve(to: CGPoint(x: 12, y: 20.8), control1: CGPoint(x: 5.7, y: 18.4), control2: CGPoint(x: 8.8, y: 20.8))
            ctx.addCurve(to: CGPoint(x: 18.6, y: 14.5), control1: CGPoint(x: 15.2, y: 20.8), control2: CGPoint(x: 18.3, y: 18.4))
            ctx.addCurve(to: CGPoint(x: 12, y: 7.6), control1: CGPoint(x: 19.0, y: 10.6), control2: CGPoint(x: 17.0, y: 7.6))
            ctx.closePath()
            ctx.fillPath()

            // Subtle crescent highlight
            ctx.setStrokeColor(highlight)
            ctx.setLineWidth(1.2)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: 8.5, y: 11.4))
            ctx.addCurve(to: CGPoint(x: 8.6, y: 15.6), control1: CGPoint(x: 7.9, y: 12.6), control2: CGPoint(x: 7.9, y: 14.4))
            ctx.strokePath()
            return true
        }
        return image
    }()

    public var size: CGFloat = 16

    public init(size: CGFloat = 16) {
        self.size = size
    }

    public var body: some View {
        Image(nsImage: Self.cachedImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityLabel("Persimmon motif")
    }
}
