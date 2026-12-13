import Darwin
import Foundation

struct LaunchSession {
    enum Role {
        case host
        case receiver(LinkMode)
    }

    let role: Role
    let directory: URL

    init?(arguments: [String]) {
        guard arguments.count == 3, arguments[2].hasPrefix("/") else { return nil }
        switch arguments[1] {
        case "--connect-session": role = .host
        case "--receive-auto": role = .receiver(.automatic)
        case "--receive-wifi": role = .receiver(.wifi)
        case "--receive-lan": role = .receiver(.localNetwork)
        case "--receive-thunderbolt": role = .receiver(.thunderbolt)
        default: return nil
        }
        directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue,
              permissions & 0o077 == 0 else { return nil }
    }

    func readCode() throws -> String {
        try String(contentsOf: directory.appendingPathComponent("connection-code"), encoding: .utf8)
    }

    func publishCode(_ code: String) throws {
        try code.write(to: directory.appendingPathComponent("connection-code"),
                       atomically: true, encoding: .utf8)
    }

    func publishState(_ state: String) {
        try? state.write(to: directory.appendingPathComponent("state"),
                         atomically: true, encoding: .utf8)
    }

    func publishPointerMode(_ separate: Bool) {
        try? (separate ? "separate" : "video").write(
            to: directory.appendingPathComponent("pointer-mode"), atomically: true, encoding: .utf8)
    }

    func publishLocalCursor(_ hidden: Bool) {
        let time = ProcessInfo.processInfo.systemUptime
        let line = "\(time) \(hidden ? "hidden" : "visible")\n"
        try? line.write(to: directory.appendingPathComponent("local-cursor"),
                        atomically: true, encoding: .utf8)
    }

    func publishCaptureCounts(_ counts: CaptureCounts) {
        let time = ProcessInfo.processInfo.systemUptime
        let line = "\(time) \(counts.captured) \(counts.encoded) \(counts.waitingForEncoder) \(counts.waitingForReceiver)\n"
        try? line.write(to: directory.appendingPathComponent("sender-frame-counts"),
                        atomically: true, encoding: .utf8)
    }
}

final class ReceivedFrameMeter {
    private let destination: URL
    private var started: TimeInterval = 0
    private var lastFrame: TimeInterval = 0
    private var frames = 0

    init(directory: URL, name: String = "receiver-frame-rate") {
        destination = directory.appendingPathComponent(name)
    }

    func record() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastFrame > 0.35 {
            started = now
            frames = 0
        } else {
            frames += 1
        }
        lastFrame = now
        let elapsed = now - started
        guard elapsed >= 1 else { return }
        let result = String(format: "%.1f fps %.2f s\n", Double(frames) / elapsed, elapsed)
        try? result.write(to: destination, atomically: true, encoding: .utf8)
        started = now
        frames = 0
    }
}
