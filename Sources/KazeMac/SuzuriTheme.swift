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

/// Subtle Suzuri architectural 20pt hairline grid background.
public struct SuzuriGridBackground: View {
    public init() {}

    public var body: some View {
        ZStack {
            SuzuriColors.base
            Canvas { context, size in
                let step: CGFloat = 20
                var path = Path()
                var x: CGFloat = 0
                while x <= size.width {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    x += step
                }
                var y: CGFloat = 0
                while y <= size.height {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                context.stroke(path, with: .color(SuzuriColors.ivory.opacity(0.032)), lineWidth: 1)
            }
        }
        .ignoresSafeArea()
    }
}

/// Minimalist geometric Persimmon (柿) motif — Persimmon #E05A3A oblate fruit + Celadon #7FA88E 4-lobed calyx.
public struct KakiMotif: View {
    public var size: CGFloat = 16

    public init(size: CGFloat = 16) {
        self.size = size
    }

    public var body: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let sx = w / 24.0
            let sy = h / 24.0

            // Stem
            var stem = Path()
            stem.move(to: CGPoint(x: 12 * sx, y: 3.2 * sy))
            stem.addLine(to: CGPoint(x: 12 * sx, y: 6.4 * sy))
            context.stroke(
                stem,
                with: .color(SuzuriColors.celadon),
                style: StrokeStyle(lineWidth: max(1.1, 1.3 * sx), lineCap: .round)
            )

            // Calyx (heta)
            var calyx = Path()
            calyx.move(to: CGPoint(x: 7.8 * sx, y: 7.3 * sy))
            calyx.addQuadCurve(
                to: CGPoint(x: 16.2 * sx, y: 7.3 * sy),
                control: CGPoint(x: 12 * sx, y: 5.3 * sy)
            )
            calyx.addLine(to: CGPoint(x: 14.0 * sx, y: 8.8 * sy))
            calyx.addLine(to: CGPoint(x: 10.0 * sx, y: 8.8 * sy))
            calyx.closeSubpath()
            context.fill(calyx, with: .color(SuzuriColors.celadon))

            // Oblate Persimmon Body
            var fruit = Path()
            fruit.move(to: CGPoint(x: 12 * sx, y: 7.6 * sy))
            fruit.addCurve(
                to: CGPoint(x: 5.4 * sx, y: 14.5 * sy),
                control1: CGPoint(x: 7.0 * sx, y: 7.6 * sy),
                control2: CGPoint(x: 5.0 * sx, y: 10.6 * sy)
            )
            fruit.addCurve(
                to: CGPoint(x: 12 * sx, y: 20.8 * sy),
                control1: CGPoint(x: 5.7 * sx, y: 18.4 * sy),
                control2: CGPoint(x: 8.8 * sx, y: 20.8 * sy)
            )
            fruit.addCurve(
                to: CGPoint(x: 18.6 * sx, y: 14.5 * sy),
                control1: CGPoint(x: 15.2 * sx, y: 20.8 * sy),
                control2: CGPoint(x: 18.3 * sx, y: 18.4 * sy)
            )
            fruit.addCurve(
                to: CGPoint(x: 12 * sx, y: 7.6 * sy),
                control1: CGPoint(x: 19.0 * sx, y: 10.6 * sy),
                control2: CGPoint(x: 17.0 * sx, y: 7.6 * sy)
            )
            fruit.closeSubpath()
            context.fill(fruit, with: .color(SuzuriColors.persimmon))

            // Subtle crescent highlight
            var gloss = Path()
            gloss.move(to: CGPoint(x: 8.5 * sx, y: 11.4 * sy))
            gloss.addCurve(
                to: CGPoint(x: 8.6 * sx, y: 15.6 * sy),
                control1: CGPoint(x: 7.9 * sx, y: 12.6 * sy),
                control2: CGPoint(x: 7.9 * sx, y: 14.4 * sy)
            )
            context.stroke(
                gloss,
                with: .color(SuzuriColors.persimmonHighlight.opacity(0.65)),
                style: StrokeStyle(lineWidth: max(0.9, 1.2 * sx), lineCap: .round)
            )
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Persimmon motif")
    }
}
