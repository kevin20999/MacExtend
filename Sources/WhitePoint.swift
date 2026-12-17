import CoreGraphics
import CoreImage
import CoreVideo
import Metal

struct WhitePointGains: Equatable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    static let neutral = WhitePointGains(red: 1, green: 1, blue: 1)

    init(red: CGFloat, green: CGFloat, blue: CGFloat) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init(chromaticity: CGPoint) {
        let (x, y) = (chromaticity.x, chromaticity.y)
        guard (0.25...0.5).contains(x), (0.25...0.45).contains(y), x + y < 1,
              abs(x - 0.3127) >= 0.002 || abs(y - 0.3290) >= 0.002 else {
            self = .neutral
            return
        }
        // XYZ with Y=1, converted to extended linear sRGB. Normalize so the
        // brightest channel stays in range without clipping content.
        let X = x / y
        let Z = (1 - x - y) / y
        let r = 3.24097 * X - 1.53738 - 0.49861 * Z
        let g = -0.96924 * X + 1.87597 + 0.04156 * Z
        let b = 0.05563 * X - 0.20398 + 1.05697 * Z
        let peak = max(r, g, b)
        self.init(red: max(0, r / peak), green: max(0, g / peak), blue: max(0, b / peak))
    }
}

// Render only the captured extension. ColorSync's display-wide calibration
// and the receiver's video presentation remain independent of this transform.
final class WhitePointRenderer {
    private let context: CIContext
    private let colorSpace: CGColorSpace
    private let pool: CVPixelBufferPool

    init?(size: VideoSize, main10: Bool = false) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let output = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        // Keep capture, color correction and the hardware encoder at matching precision on
        // Apple silicon. Intel hosts retain the original BGRA render path.
        #if arch(arm64)
        let pixelFormat = main10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                 : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        #else
        let pixelFormat = kCVPixelFormatType_32BGRA
        #endif
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess,
              let pool else { return nil }
        self.pool = pool
        colorSpace = output
        context = CIContext(mtlDevice: device, options: [.workingColorSpace: linear, .cacheIntermediates: false])
    }

    func render(_ buffer: CVPixelBuffer, gains: WhitePointGains) -> CVPixelBuffer {
        guard gains != .neutral else { return buffer }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
              let destination else { return buffer }
        let image = CIImage(cvPixelBuffer: buffer).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: gains.red, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: gains.green, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: gains.blue, w: 0),
        ])
        #if arch(arm64)
        CVBufferSetAttachment(destination, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        #endif
        CVBufferSetAttachment(destination, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        CVBufferSetAttachment(destination, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(destination, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        context.render(image, to: destination, bounds: image.extent, colorSpace: colorSpace)
        return destination
    }
}
