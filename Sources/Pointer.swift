import AppKit
import CoreGraphics
import ImageIO

struct PointerPosition: Equatable {
    let x: UInt16
    let y: UInt16

    init(x: UInt16, y: UInt16) {
        self.x = x
        self.y = y
    }

    init?(point: CGPoint, bounds: CGRect) {
        guard !bounds.isEmpty, bounds.contains(point) else { return nil }
        x = UInt16(((point.x - bounds.minX) / bounds.width * CGFloat(UInt16.max)).rounded())
        y = UInt16(((point.y - bounds.minY) / bounds.height * CGFloat(UInt16.max)).rounded())
    }
}

struct PointerImage {
    let png: Data
    let size: CGSize
    let hotSpot: CGPoint

    func decode() -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...512).contains(width), (1...512).contains(height) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

enum PointerUpdate {
    case hide
    case move(PointerPosition)
    case image(PointerImage)

    var message: Data {
        func bytes(_ value: UInt16) -> [UInt8] {
            [UInt8(value >> 8), UInt8(value & 255)]
        }
        switch self {
        case .hide:
            return Data([0])
        case .move(let position):
            return Data([1] + bytes(position.x) + bytes(position.y))
        case .image(let appearance):
            var message = Data([2])
            for value in [appearance.size.width, appearance.size.height, appearance.hotSpot.x, appearance.hotSpot.y] {
                message.append(contentsOf: bytes(UInt16((value * 64).rounded())))
            }
            message.append(appearance.png)
            return message
        }
    }

    init?(message: Data) {
        guard let tag = message.first else { return nil }
        func word(_ index: Int) -> UInt16 {
            let start = message.startIndex + index
            return (UInt16(message[start]) << 8) | UInt16(message[start + 1])
        }
        switch (tag, message.count) {
        case (0, 1):
            self = .hide
        case (1, 5):
            self = .move(PointerPosition(x: word(1), y: word(3)))
        case (2, 10...131_081):
            let size = CGSize(width: CGFloat(word(1)) / 64, height: CGFloat(word(3)) / 64)
            let hotSpot = CGPoint(x: CGFloat(word(5)) / 64, y: CGFloat(word(7)) / 64)
            guard size.width > 0, size.height > 0, size.width <= 256, size.height <= 256,
                  hotSpot.x <= size.width, hotSpot.y <= size.height else { return nil }
            self = .image(PointerImage(png: Data(message.dropFirst(9)), size: size, hotSpot: hotSpot))
        default:
            return nil
        }
    }
}

// Reads only the pointer for the virtual display being streamed.
final class PointerPublisher {
    private let displayID: CGDirectDisplayID
    private let send: (PointerUpdate, @escaping () -> Void) -> Void
    private var timer: Timer?
    private var busy = false
    var checkBoundary: (() -> Void)?
    private var boundaryOnly = false

    func setBoundaryOnly(_ enabled: Bool) {
        guard boundaryOnly != enabled else { return }
        boundaryOnly = enabled
        if enabled {
            if lastPosition != nil { send(.hide) {} }
            lastPosition = nil
        } else {
            nextShapeCheck = 0
            lastShapePixels = nil
            refresh()
        }
    }
    private var lastPosition: PointerPosition?
    private var lastShapePixels: Data?
    private var lastShapeSize: CGSize = .zero
    private var lastHotSpot: CGPoint = .zero
    private var nextShapeCheck: TimeInterval = 0
    private var isVisible = true

    static var supported: Bool { NSCursor.currentSystem != nil }

    init(displayID: CGDirectDisplayID, send: @escaping (PointerUpdate, @escaping () -> Void) -> Void) {
        self.displayID = displayID
        self.send = send
    }

    func start() {
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        // The native desktop has its own cursor. Keep watching for exits
        // without sampling its shape or rendering the hidden video cursor.
        if boundaryOnly {
            checkBoundary?()
            return
        }
        guard !busy, let location = CGEvent(source: nil)?.location,
              let position = PointerPosition(point: location, bounds: CGDisplayBounds(displayID)) else {
            if !busy, lastPosition != nil {
                lastPosition = nil
                publish(.hide)
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextShapeCheck {
            nextShapeCheck = now + 1.0 / 30.0
            let cursor = NSCursor.currentSystem
            isVisible = cursor != nil
            if let cursor, let image = newImage(for: cursor) {
                // The transport preserves order. Send a changed location in
                // the same turn instead of waiting another cursor timer tick.
                if position != lastPosition {
                    send(.image(image)) {}
                } else {
                    publish(.image(image))
                    return
                }
            }
        }
        if !isVisible {
            if lastPosition != nil {
                lastPosition = nil
                publish(.hide)
            }
        } else if position != lastPosition {
            lastPosition = position
            publish(.move(position))
        }
    }

    private func publish(_ update: PointerUpdate) {
        busy = true
        send(update) { [weak self] in self?.busy = false }
    }

    private func newImage(for cursor: NSCursor) -> PointerImage? {
        let size = cursor.image.size
        let hotSpot = cursor.hotSpot
        var rect = CGRect(origin: .zero, size: size)
        guard size.width > 0, size.height > 0, size.width <= 256, size.height <= 256,
              hotSpot.x >= 0, hotSpot.y >= 0, hotSpot.x <= size.width, hotSpot.y <= size.height,
              let image = cursor.image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              image.width <= 512, image.height <= 512,
              let pixels = image.dataProvider?.data as Data? else { return nil }
        guard pixels != lastShapePixels || size != lastShapeSize || hotSpot != lastHotSpot else { return nil }
        let representation = NSBitmapImageRep(cgImage: image)
        guard let png = representation.representation(using: .png, properties: [:]),
              png.count <= 131_072 else { return nil }
        lastShapePixels = pixels
        lastShapeSize = size
        lastHotSpot = hotSpot
        return PointerImage(png: png, size: size, hotSpot: hotSpot)
    }
}
