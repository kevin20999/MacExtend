import CryptoKit
import Foundation
import Network

enum NumericMessage: UInt8 {
    case hostCommitment = 10
    case receiverCommitment = 11
    case hostReveal = 12
    case receiverReveal = 13
    case receiverApproved = 14
    case trustedHello = 15

    func packet(_ body: Data) -> Data { Data([rawValue]) + body }
}

// The two sides commit before revealing their keys. The displayed digits
// authenticate this one exchange and are never sent on the network.
struct NumericExchange {
    private enum Role: UInt8 { case host = 1, receiver = 2 }
    private let role: Role
    private let privateKey = Curve25519.KeyAgreement.PrivateKey()
    private let nonce = randomBytes(count: 32)

    init(isHost: Bool) {
        role = isHost ? .host : .receiver
    }

    var reveal: Data { privateKey.publicKey.rawRepresentation + nonce }
    var commitment: Data { Self.commit(reveal, role: role) }

    func finish(peerReveal: Data, commitment: Data) throws -> (code: String, cipher: SessionCipher, trustKey: Data) {
        let peerRole: Role = role == .host ? .receiver : .host
        guard peerReveal.count == 64, commitment == Self.commit(peerReveal, role: peerRole) else {
            throw ConnectionProblem("配对校验失败。请重新发起连接。")
        }
        let peerKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerReveal.prefix(32))
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peerKey)
        let hostReveal = role == .host ? reveal : peerReveal
        let receiverReveal = role == .receiver ? reveal : peerReveal
        let transcript = Data(SHA256.hash(data: hostReveal + receiverReveal))
        let material = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
            sharedInfo: Data("MacExtend numeric pairing v1".utf8), outputByteCount: 36)
            .withUnsafeBytes { Data($0) }
        let value = material.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let digits = String(format: "%06u", value % 1_000_000)
        let cipher = SessionCipher(secret: Data(material.prefix(32)),
                                   clientNonce: Data(hostReveal.suffix(32)),
                                   serverNonce: Data(receiverReveal.suffix(32)), isHost: role == .host)
        let trustKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
            sharedInfo: Data("MacExtend Thunderbolt reconnect v1".utf8), outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
        return (digits, cipher, trustKey)
    }

    private static func commit(_ reveal: Data, role: Role) -> Data {
        Data(SHA256.hash(data: Data("MacExtend numeric commitment v1".utf8) + Data([role.rawValue]) + reveal))
    }
}

#if os(macOS)
struct NearbyReceiver: Equatable {
    static let serviceType = "_macextend._tcp"
    let profile: MacProfile
    let name: String
    let address: IPv4Address
    let port: NWEndpoint.Port
    let mode: LinkMode

    let wiredID: UUID?
    let supportsSharedInput: Bool
    let supportsPersistentVideo: Bool
    let supportsDesktopSlide: Bool
    let supportsCompactMove: Bool
    let supportsScreenControl: Bool
    let supportsDiskSync: Bool
    let supportsMain10: Bool
    let supportsBrightness: Bool
    let supportsAudio: Bool
    let supportsResumeFrame: Bool

    static func service(address: LocalAddress, port: NWEndpoint.Port, mode: LinkMode, main10: Bool = false) -> NWListener.Service {
        let label = (Host.current().localizedName ?? "Mac") + (mode == .thunderbolt ? " TB" : "")
        var fields = record(address: address, port: port, mode: mode)
        if mode == .thunderbolt && main10 { fields["hevc-main10"] = "1" }
        return NWListener.Service(name: label, type: serviceType, txtRecord: NWTXTRecord(fields))
    }

    static func record(address: LocalAddress, port: NWEndpoint.Port, mode: LinkMode) -> [String: String] {
        let profile = MacProfile.local
        var record = ["mac-family": profile.family.rawValue, "mac-display": profile.display.rawValue, "ip": address.ip.debugDescription, "port": String(port.rawValue), "link": mode.rawValue]
        if mode.supportsTrustedInput {
            record["wired-id"] = WiredTrust.receiverID.uuidString
            record["shared-input"] = "1"
            record["persistent-video"] = "1"
            record["desktop-slide"] = "1"
            record["compact-move"] = "1"
            if mode.allowsSpeakerSync { record["speaker-v1"] = "1" }
            if PanelBacklight.read() != nil { record["backlight-v1"] = "1" }
            record["screen-v1"] = "1"
            record["disk-sync-v1"] = "1"
            record["resume-frame"] = "1"
        }
        return record
    }

    init(name: String, address: IPv4Address, port: NWEndpoint.Port, mode: LinkMode,
         profile: MacProfile = .unknown, wiredID: UUID? = nil, supportsSharedInput: Bool = false,
         supportsPersistentVideo: Bool = false, supportsDesktopSlide: Bool = false,
         supportsCompactMove: Bool = false, supportsResumeFrame: Bool = false, supportsAudio: Bool = false, supportsBrightness: Bool = false, supportsDiskSync: Bool = false, supportsScreenControl: Bool = false,
         supportsMain10: Bool = false) {
        self.profile = profile
        self.name = name
        self.address = address
        self.port = port
        self.mode = mode
        self.wiredID = mode.supportsTrustedInput ? wiredID : nil
        self.supportsSharedInput = self.wiredID != nil && supportsSharedInput
        self.supportsCompactMove = self.supportsSharedInput && supportsCompactMove
        self.supportsPersistentVideo = self.supportsSharedInput && supportsPersistentVideo
        self.supportsScreenControl = self.wiredID != nil && supportsScreenControl
        self.supportsDiskSync = self.wiredID != nil && supportsDiskSync
        self.supportsMain10 = mode == .thunderbolt && supportsMain10
        self.supportsBrightness = self.wiredID != nil && supportsBrightness
        self.supportsAudio = mode.allowsSpeakerSync && self.wiredID != nil && supportsAudio
        self.supportsResumeFrame = self.supportsPersistentVideo && supportsResumeFrame
        self.supportsDesktopSlide = self.supportsPersistentVideo && supportsDesktopSlide
    }

    init?(result: NWBrowser.Result) {
        guard case .service(let name, _, _, _) = result.endpoint,
              case .bonjour(let record) = result.metadata,
              case .string(let ip)? = record.getEntry(for: "ip"),
              case .string(let portText)? = record.getEntry(for: "port"),
              case .string(let link)? = record.getEntry(for: "link"),
              let address = IPv4Address(ip), let number = UInt16(portText), number > 0,
              let port = NWEndpoint.Port(rawValue: number), let mode = LinkMode(rawValue: link), mode != .automatic
        else { return nil }
        var wiredID: UUID?
        if case .string(let id)? = record.getEntry(for: "wired-id") { wiredID = UUID(uuidString: id) }
        let supportsSharedInput = record.getEntry(for: "shared-input") == .string("1")
        let supportsPersistentVideo = record.getEntry(for: "persistent-video") == .string("1")
        let suffix = mode == .usb ? " USB-C" : mode == .thunderbolt ? " TB" : ""
        let displayName = !suffix.isEmpty && name.hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
        self.init(name: displayName, address: address, port: port, mode: mode, profile: MacProfile(record: record), wiredID: wiredID,
                  supportsSharedInput: supportsSharedInput,
                  supportsPersistentVideo: supportsPersistentVideo,
                  supportsDesktopSlide: record.getEntry(for: "desktop-slide") == .string("1"),
                  supportsCompactMove: record.getEntry(for: "compact-move") == .string("1"),
                  supportsResumeFrame: record.getEntry(for: "resume-frame") == .string("1"),
                  supportsAudio: record.getEntry(for: "speaker-v1") == .string("1"),
                  supportsBrightness: record.getEntry(for: "backlight-v1") == .string("1"),
                  supportsDiskSync: record.getEntry(for: "disk-sync-v1") == .string("1"),
                  supportsScreenControl: record.getEntry(for: "screen-v1") == .string("1"),
                  supportsMain10: record.getEntry(for: "hevc-main10") == .string("1"))
    }
}
#endif
