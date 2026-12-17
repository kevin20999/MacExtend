import AppKit
import CoreVideo

// AppKit reports which Space won, but not the progress of a reversible swipe.
// Measure the visible edge of our own full-screen surface in the virtual
// display's existing capture. No gestures or Intel screen pixels are recorded.
final class DesktopSlideSurface: NSView {
    private static let levels: [CGFloat] = [0.12, 0.34, 0.12, 0.34, 0.34, 0.12, 0.34, 0.12]

    // Returning from a host window must not consume the first press of
    // a double-click just to activate the control surface.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for (index, level) in Self.levels.enumerated() {
            NSColor(srgbRed: level, green: level, blue: level, alpha: 1).setFill()
            let height = bounds.height / CGFloat(Self.levels.count)
            NSRect(x: 0, y: CGFloat(index) * height, width: bounds.width, height: height).fill()
        }
    }

    // Positive when the Intel Space enters from the right, negative from the left.
    static func fraction(in image: CVPixelBuffer, previous: CGFloat) -> CGFloat {
        let pixelFormat = CVPixelBufferGetPixelFormatType(image)
        let ten = pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        guard ten || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return previous }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return previous
        }
        let width = CVPixelBufferGetWidthOfPlane(image, 0)
        let height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard width >= 32, height >= 32 else { return 0 }

        func matches(_ x: Int) -> Bool {
            for (row, level) in levels.enumerated() {
                let y = height * (2 * row + 1) / (levels.count * 2)
                // x420 holds the 10-bit value in the high bits of each 16-bit word.
                let luma = ten ? Int(UnsafeRawPointer(bytes).load(fromByteOffset: y * stride + x * 2, as: UInt16.self) >> 8)
                               : Int(bytes[y * stride + x])
                if abs(luma - Int(16 + 219 * level)) > 17 { return false }
            }
            return true
        }

        let left = matches(3)
        let right = matches(width - 4)
        guard left || right else { return 0 }
        let sign: CGFloat = left && !right ? -1 : right && !left ? 1 : (previous < 0 ? -1 : 1)
        if left && right { return matches(width / 2) ? sign : 0 }
        var low = 0
        var high = width
        while high - low > 1 {
            let mid = (low + high) / 2
            if matches(right ? width - mid : mid - 1) { low = mid }
            else { high = mid }
        }
        return sign * CGFloat(low) / CGFloat(width)
    }
}
