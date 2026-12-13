import AppKit
import Darwin

struct TrackpadContact {
    let id: Int32
    let x: Float
    let y: Float
}

enum SwipeDirection { case left, right }

struct FourFingerSwipe {
    private var firstContacts: [TrackpadContact] = []
    private(set) var firstTime: TimeInterval = 0
    private var pending: SwipeDirection?
    private var invalid = false

    mutating func update(_ contacts: [TrackpadContact], at time: TimeInterval) -> SwipeDirection? {
        if contacts.isEmpty {
            defer { self = FourFingerSwipe() }
            return invalid || time - firstTime > 1.6 ? nil : pending
        }
        if contacts.count > 4 { invalid = true }
        guard contacts.count == 4, !invalid else { return nil }
        let ordered = contacts.sorted { $0.id < $1.id }
        if firstContacts.isEmpty {
            firstContacts = ordered
            firstTime = time
            return nil
        }
        pending = nil
        guard firstContacts.map(\.id) == ordered.map(\.id) else { invalid = true; return nil }
        let pairs = zip(ordered, firstContacts)
        let deltaX = pairs.reduce(Float(0)) { $0 + $1.0.x - $1.1.x } / 4
        let deltaY = pairs.reduce(Float(0)) { $0 + $1.0.y - $1.1.y } / 4
        guard abs(deltaX) >= 0.14, abs(deltaY) <= abs(deltaX) * 0.55 else { return nil }
        let sign: Float = deltaX > 0 ? 1 : -1
        guard pairs.allSatisfy({ ($0.x - $1.x) * sign >= 0.065 }) else { return nil }
        // Fingers carry the current Space with them. Left reveals the next Space.
        pending = deltaX < 0 ? .left : .right
        return nil
    }
}

// Optional host-only fallback. Resolve the private API at runtime and
// leave the native Space and button paths intact when unavailable.
// Contact frames are consumed locally and never sent to the receiver.
final class MacTrackpadSwipe {
    static let shared = MacTrackpadSwipe()
    private typealias CreateDevices = @convention(c) () -> Unmanaged<CFArray>?
    private typealias IsBuiltIn = @convention(c) (UnsafeRawPointer) -> Bool
    private typealias SurfaceSize = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias FrameCallback = @convention(c) (UnsafeRawPointer?, UnsafeRawPointer?, Int32, Double, Int32) -> Int32
    private typealias Register = @convention(c) (UnsafeRawPointer, FrameCallback) -> Void
    private typealias Start = @convention(c) (UnsafeRawPointer, Int32) -> Int32
    private typealias Stop = @convention(c) (UnsafeRawPointer) -> Int32
    private let library = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LAZY)
    private var devices: CFArray?
    private var activeDevices: [UnsafeRawPointer] = []
    private var activatedAt: TimeInterval = 0
    private var listener: ((SwipeDirection, TimeInterval) -> Void)?
    private var recognition: [UInt: FourFingerSwipe] = [:]

    @discardableResult
    func start(_ listener: @escaping (SwipeDirection, TimeInterval) -> Void) -> Bool {
        guard activeDevices.isEmpty,
              let create: CreateDevices = symbol("MTDeviceCreateList"),
              let builtIn: IsBuiltIn = symbol("MTDeviceIsBuiltIn"),
              let register: Register = symbol("MTRegisterContactFrameCallback"),
              let unregister: Register = symbol("MTUnregisterContactFrameCallback"),
              let start: Start = symbol("MTDeviceStart"),
              dlsym(library, "MTDeviceStop") != nil,
              let devices = create()?.takeRetainedValue() else { return false }
        let surfaceSize: SurfaceSize? = symbol("MTDeviceGetSensorSurfaceDimensions")
        let candidates = (0..<CFArrayGetCount(devices)).compactMap { CFArrayGetValueAtIndex(devices, $0) }
        for candidate in candidates {
            var width: Int32 = 0
            var height: Int32 = 0
            let externalTrackpad = surfaceSize?(candidate, &width, &height) == 0
                && width >= 10_000 && height >= 6_000
            guard builtIn(candidate) || externalTrackpad else { continue }
            register(candidate, Self.frame)
            if start(candidate, 0) == 0 {
                activeDevices.append(candidate)
                recognition[UInt(bitPattern: candidate)] = FourFingerSwipe()
            } else {
                unregister(candidate, Self.frame)
            }
        }
        guard !activeDevices.isEmpty else { return false }
        self.devices = devices
        self.listener = listener
        activatedAt = ProcessInfo.processInfo.systemUptime
        return true
    }

    func stop() {
        listener = nil
        let unregister: Register? = symbol("MTUnregisterContactFrameCallback")
        let stop: Stop? = symbol("MTDeviceStop")
        for device in activeDevices {
            unregister?(device, Self.frame)
            _ = stop?(device)
        }
        activeDevices.removeAll()
        recognition.removeAll()
        devices = nil
    }

    private func symbol<T>(_ name: String) -> T? {
        guard let library, let address = dlsym(library, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    private static let frame: FrameCallback = { device, raw, count, _, _ in
        guard let device, (0...16).contains(count) else { return 0 }
        var contacts = [TrackpadContact]()
        // Current 64-bit MTContact records are 96 bytes. The fields used
        // here are the identifier, contact state, and normalized position.
        if let raw {
            for index in 0..<Int(count) {
                let record = raw.advanced(by: index * 96)
                let state = record.load(fromByteOffset: 20, as: Int32.self)
                guard (3...5).contains(state) else { continue }
                let x = record.load(fromByteOffset: 32, as: Float.self)
                let y = record.load(fromByteOffset: 36, as: Float.self)
                let id = record.load(fromByteOffset: 16, as: Int32.self)
                guard (0...1).contains(x), (0...1).contains(y), id >= 0 else { return 0 }
                contacts.append(TrackpadContact(id: id, x: x, y: y))
            }
        }
        let time = ProcessInfo.processInfo.systemUptime
        let id = UInt(bitPattern: device)
        DispatchQueue.main.async {
            let trackpad = MacTrackpadSwipe.shared
            guard let listener = trackpad.listener, time >= trackpad.activatedAt,
                  trackpad.recognition[id] != nil else { return }
            let began = trackpad.recognition[id]?.firstTime ?? time
            if let direction = trackpad.recognition[id]?.update(contacts, at: time) {
                listener(direction, began)
            }
        }
        return 0
    }
}
