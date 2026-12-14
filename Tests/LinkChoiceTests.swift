import Foundation
import Network

@main enum LinkChoiceTests {
    static func main() {
        let id = UUID()
        func device(_ link: LinkMode, _ key: UUID? = nil) -> NearbyReceiver {
            NearbyReceiver(name: "Mac", address: .loopback, port: 1234, mode: link,
                           wiredID: key ?? id, supportsSharedInput: true)
        }
        let address = LocalAddress(interface: "bridge0", ip: .loopback)
        for mode in LinkMode.priority + [.automatic, .localNetwork] {
            let record = NearbyReceiver.record(address: address, port: 1234, mode: mode)
            let legacy = NearbyReceiver(name: "Mac", address: .loopback, port: 1234,
                                        mode: mode, wiredID: id, supportsAudio: true)
            precondition((record["speaker-v1"] == "1") == (mode == .thunderbolt))
            precondition(legacy.supportsAudio == (mode == .thunderbolt))
            precondition(!device(mode).supportsAudio)
        }
        print("PASS Thunderbolt-only audio discovery and older receiver compatibility")
        let wifi = device(.wifi), usb = device(.usb), tb = device(.thunderbolt)
        let other = device(.thunderbolt, UUID()), lan = device(.localNetwork)
        let all = [wifi, other, usb, tb, lan]
        precondition(wifi.preferred(in: all, policy: .automatic) == tb)
        precondition(wifi.preferred(in: [other, wifi, usb], policy: .automatic) == usb)
        precondition(usb.preferred(in: [other, wifi], policy: .automatic) == wifi)
        precondition(usb.preferred(in: [other, wifi], policy: .usb) == nil)
        precondition(wifi.preferred(in: all, policy: .wifi) == wifi)
        precondition(wifi.preferred(in: all, policy: .automatic, excluding: [.thunderbolt, .usb]) == wifi)
        precondition(usb.preferred(in: [other, lan], policy: .automatic) == nil)
        var offers = CableOffers()
        func offer(_ interfaces: Set<LinkMode>, _ nearby: [NearbyReceiver], busy: Bool = false) -> NearbyReceiver? {
            offers.update(active: interfaces, candidates: nearby, trusted: [id], busy: busy)
        }
        precondition(offer([.wifi], [wifi]) == nil)
        precondition(offer([.usb], [other, wifi]) == nil)
        precondition(offer([.usb], [usb, wifi]) == usb)
        precondition(offer([.usb], []) == nil)
        precondition(offer([.usb], [usb, wifi]) == nil)
        precondition(offer([], [usb]) == nil)
        precondition(offer([.usb], [usb]) == usb)
        precondition(offer([], []) == nil)
        precondition(offer([.thunderbolt, .usb], all) == tb)
        precondition(offer([], []) == nil)
        precondition(offer([.thunderbolt], [tb], busy: true) == nil)
        precondition(offer([.thunderbolt], [tb]) == nil)
        print("PASS USB and Thunderbolt prompts, reinsert, no Wi-Fi prompt, no duplicate or unknown prompt")
        let key = Data(repeating: 77, count: 32)
        precondition(LinkMode.usb.pairedSecret(key) != nil && LinkMode.usb.pairedSecret(key) != key)
        precondition(LinkMode.usb.pairedSecret(key) != LinkMode.wifi.pairedSecret(key))
        precondition(!lan.supportsSharedInput && !LinkMode.automatic.supportsTrustedInput)
        for mode in [LinkMode.usb, .automatic] {
            let code = PairingCode(mode: mode, address: .loopback, port: 1234, secret: key.prefix(16))
            precondition((try? PairingCode(text: code.text)) == nil)
        }
        print("PASS cable priorities, unplug, fixed selection, identity isolation, key separation, no direct code")
    }
}
