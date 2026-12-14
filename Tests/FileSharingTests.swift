import AppKit
import Network
import SwiftUI

@main enum FileSharingTests {
    static func main() {
        let ip = IPv4Address("169.254.12.5")!
        let id = UUID()
        func receiver(_ mode: LinkMode) -> NearbyReceiver {
            NearbyReceiver(name: "测试电脑", address: ip, port: 1234, mode: mode,
                           wiredID: id, supportsSharedInput: true)
        }
        let suite = "test.macextend." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let files = FileSharing(prefs: prefs)
        let share = SMBShare(ip,"项目 #1?")!
        precondition(share.url.path == "/项目 #1?" && share.url.query == nil && share.url.fragment == nil)
        precondition(share.volumeName("//user@169.254.12.5/项目 #1?") == share.name)
        precondition(share.volumeName("//user@169.254.12.51/项目 #1?") == nil)
        precondition(share.volumeName("//user@169.254.12.5/A%2FB") == nil)
        precondition(SMBShare(.loopback,"test") == nil && SMBShare(ip,"../x") == nil)
        let one = URL(fileURLWithPath: "/Volumes/One")
        let two = URL(fileURLWithPath: "/Volumes/Two")
        let existing = URL(fileURLWithPath: "/Volumes/Existing")
        let volumes = [share.name: one, "移动硬盘": two, "旧目录": existing]
        files.begin(receiver(.thunderbolt), existing: [existing])
        files.record(existing, volumes: volumes)
        files.record(one, volumes: [:])
        precondition(!files.automatic(id))
        for url in [one, two, one] { files.record(url, volumes: volumes) }
        precondition(files.folders(id) == [share.name, "移动硬盘"])
        precondition(files.autoTargets(receiver(.wifi), authenticated: nil, mounted: []).isEmpty)
        precondition(files.autoTargets(receiver(.wifi), authenticated: UUID(), mounted: []).isEmpty)
        precondition(files.autoTargets(receiver(.usb), authenticated: id, mounted: []).isEmpty)
        for mode in [LinkMode.thunderbolt, .wifi] {
            precondition(files.autoTargets(receiver(mode), authenticated: id, mounted: ["移动硬盘"]) == [share])
        }
        files.setAutomatic(false, id: id)
        precondition(files.autoTargets(receiver(.wifi), authenticated: id, mounted: []).isEmpty)
        print("PASS share matching, escaping, pairing, link policy and opt-in")
        _ = NSApplication.shared
        let row = FileSharingRow(files: files, device: receiver(.thunderbolt), authenticated: true)
        let view = NSHostingView(rootView: VStack { row; ShareSetup() }.frame(width: 630))
        let size = view.fittingSize
        precondition(size.width == 630 && size.height > 60 && size.height < 200)
        files.forget(id)
        precondition(files.folders(id).isEmpty)
        print("PASS AppKit host and receiver rows", size)
    }
}
