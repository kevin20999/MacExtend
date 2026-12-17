import Foundation
import CoreGraphics
import IOKit
import Network

// Only coarse, optional presentation hints go in Bonjour. Never use them for trust.
enum MacFamily: String, CaseIterable {
    case air, pro, book, imac, mini, studio, tower, unknown

    init(model: String) {
        let s = model.lowercased().replacingOccurrences(of: " ", with: "")
        if s.hasPrefix("macbookair") { self = .air }
        else if s.hasPrefix("macbookpro") { self = .pro }
        else if s.hasPrefix("macbook") { self = .book }
        else if s.hasPrefix("imac") { self = .imac }
        else if s.hasPrefix("macmini") { self = .mini }
        else if s.hasPrefix("macstudio") { self = .studio }
        else if s.hasPrefix("macpro") { self = .tower }
        else { self = .unknown }
    }

    static let local: MacFamily = {
        // Apple silicon identifiers such as Mac17,9 no longer encode a product family.
        let node = IORegistryEntryFromPath(0, "IODeviceTree:/product")
        if node != 0 {
            defer { IOObjectRelease(node) }
            if let data = IORegistryEntryCreateCFProperty(node, "product-name" as CFString, nil, 0)?.takeRetainedValue() as? Data {
                let value = MacFamily(model: String(decoding: data.prefix { $0 != 0 }, as: UTF8.self))
                if value != .unknown { return value }
            }
        }
        var bytes = [CChar](repeating: 0, count: 128)
        var count = bytes.count
        guard sysctlbyname("hw.model", &bytes, &count, nil, 0) == 0 else { return .unknown }
        return MacFamily(model: String(cString: bytes))
    }()
}

struct MacProfile: Equatable {
    enum Display: String { case attached, absent, unknown }
    let family: MacFamily
    let display: Display
    static let unknown = MacProfile(family: .unknown, display: .unknown)

    init(family: MacFamily, display: Display) {
        self.family = family
        self.display = display
    }

    init(record: NWTXTRecord) {
        func text(_ key: String) -> String {
            if case .string(let value)? = record.getEntry(for: key) { return value }
            return ""
        }
        self.init(family: MacFamily(rawValue: text("mac-family")) ?? .unknown,
                  display: Display(rawValue: text("mac-display")) ?? .unknown)
    }

    var prefersWindow: Bool {
        display == .absent || (display == .unknown && [.mini, .studio, .tower].contains(family))
    }

    static var local: MacProfile {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        let result = CGGetOnlineDisplayList(UInt32(ids.count), &ids, &n)
        let state: Display
        if result != .success { state = .unknown }
        else if n == 0 { state = .absent }
        else if ids.prefix(Int(n)).contains(where: { id in
            if CGDisplayIsBuiltin(id) != 0 { return true }
            // A headless session can expose a synthetic fallback framebuffer.
            let vendor = CGDisplayVendorNumber(id)
            return vendor != 0 && vendor != 0x756e6b6e && vendor != 0xffff_ffff && CGDisplayModelNumber(id) != 0
        }) { state = .attached }
        else { state = .unknown }
        return MacProfile(family: .local, display: state)
    }
}

extension NearbyReceiver {
    // Only construct numeric URLs for known network routes. Screen Sharing owns authentication.
    var desktopURL: URL? {
        guard [.thunderbolt, .wifi, .localNetwork].contains(mode) else { return nil }
        let bytes = address.rawValue
        guard bytes.count == 4, bytes[0] != 0, bytes[0] != 127, bytes[0] < 224 else { return nil }
        return URL(string: "vnc://" + bytes.map { String($0) }.joined(separator: "."))
    }
}
