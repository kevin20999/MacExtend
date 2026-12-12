import AppKit
import CoreGraphics
import Foundation

// All geometry uses the same top-left coordinate system as CGDisplayBounds.
struct InputDisplay: Equatable {
    let id: String
    let name: String
    let frame: CGRect

    static func identifier(_ display: CGDirectDisplayID) -> String {
        let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue()
        return uuid.map { CFUUIDCreateString(nil, $0) as String } ?? String(display)
    }

    static func signature(_ displays: [InputDisplay]) -> String {
        displays.map { display in
            let r = display.frame
            return [display.id, String(Int(r.minX)), String(Int(r.minY)),
                    String(Int(r.width)), String(Int(r.height))].joined(separator: ":")
        }.sorted().joined(separator: ",")
    }
}
