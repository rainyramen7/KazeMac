import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

public struct QRCodeView: View {
    public let content: String

    @State private var cachedImage: NSImage?

    public init(content: String) {
        self.content = content
    }

    public var body: some View {
        Group {
            if let image = cachedImage {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Text("QR unavailable")
                    .font(.caption)
                    .foregroundStyle(SuzuriColors.mist)
            }
        }
        .onAppear {
            if cachedImage == nil {
                cachedImage = Self.generateQRImage(from: content)
            }
        }
        .onChange(of: content) { _, newValue in
            cachedImage = Self.generateQRImage(from: newValue)
        }
    }

    private static func generateQRImage(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let output = filter.outputImage else { return nil }
        // High-contrast Suzuri Ink modules on Warm Ivory quiet-zone for instant camera scanning
        let colorFilter = CIFilter.falseColor()
        colorFilter.inputImage = output
        colorFilter.color0 = CIColor(red: 0.078, green: 0.078, blue: 0.075) // #141413
        colorFilter.color1 = CIColor(red: 0.949, green: 0.937, blue: 0.914) // #F2EFE9

        let finalImage = colorFilter.outputImage ?? output
        let scaled = finalImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        // Ephemeral software CIContext with caching disabled releases buffers immediately after render.
        let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
