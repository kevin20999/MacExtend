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
        prefs.set(["文稿": share.name + "/Documents", "错误": share.name + "/../Other",
                   "其他": "旧目录", "外接": "移动硬盘"], forKey: "MacExtend.smb." + id.uuidString + ".shortcuts")
        let quick = files.mountedShortcuts(id, volumes: volumes)
        precondition(quick.count == 2 && quick["文稿"]?.path == "/Volumes/One/Documents")
        precondition(files.mountedShortcuts(id, volumes: [share.name: one])["外接"] == nil)
        precondition(files.mountedShortcuts(UUID(), volumes: volumes).isEmpty)
        print("PASS mounted shortcuts, path validation, removed drives and device isolation")
        precondition(files.autoTargets(receiver(.wifi), authenticated: nil, mounted: []).isEmpty)
        precondition(files.autoTargets(receiver(.wifi), authenticated: UUID(), mounted: []).isEmpty)
        precondition(files.autoTargets(receiver(.usb), authenticated: id, mounted: []).isEmpty)
        for mode in [LinkMode.thunderbolt, .wifi] {
            precondition(files.autoTargets(receiver(mode), authenticated: id, mounted: ["移动硬盘"]) == [share])
        }
        let json = Data(#"{"disk":{"path":"/Volumes/Disk","smb_name":"移动硬盘","smb_guest_access":0,"smb_shared":1},"home":{"path":"/Users/example","smb_name":"home","smb_shared":1,"smb_guest_access":0}}"#.utf8)
        let requested: Set<String> = ["移动硬盘","home"]
        for online in [false,true,false,true] {
            let snapshot = DiskWatch.snapshot(json, names: requested, local: online ? ["/Volumes/Disk"] : [])
            precondition(snapshot == ["移动硬盘": online])
        }
        precondition(DiskWatch.snapshot(json, names: ["other"], local: ["/Volumes/Disk"]) == [:])
        precondition(DiskWatch.snapshot(Data(), names: requested, local: []) == nil)
        let link = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        func sync(_ path: String?) { FileSharing.syncLink(link, target: path, prefs: prefs, key: "test.link") }
        sync("/Volumes/Disk")
        sync(nil)
        precondition((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == nil)
        sync("/Volumes/Disk-1")
        precondition((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == "/Volumes/Disk-1")
        sync(nil)
        try! Data([42]).write(to: link, options: .withoutOverwriting)
        sync("/Volumes/Disk")
        sync(nil)
        precondition((try? Data(contentsOf: link)) == Data([42]))
        try! FileManager.default.removeItem(at: link)
        let capable = NearbyReceiver(name: "Test", address: ip, port: 1234, mode: .thunderbolt, wiredID: id, supportsDiskSync: true)
        var subscription = [String]()
        files.connected(capable, authenticated: nil) { subscription = $0 }
        precondition(subscription.isEmpty)
        files.connected(capable, authenticated: id) { subscription = $0 }
        precondition(subscription == files.folders(id))
        files.setAutomatic(false, id: id)
        precondition(subscription.isEmpty)
        files.disconnected()
        print("PASS disk snapshots, subscription, shortcut removal, reconnect and collision protection")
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
