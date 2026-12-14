import SwiftUI
import AppKit
import Network

struct SMBShare: Equatable {
    let host: String
    let name: String

    init?(_ address: IPv4Address, _ input: String) {
        let ip = address.debugDescription
        let bytes = Array(address.rawValue)
        guard bytes[0] == 10 || bytes.starts(with: [192,168]) || bytes.starts(with: [169,254])
            || (bytes[0] == 172 && (16...31).contains(bytes[1])) else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != ".", trimmed != "..", !trimmed.contains("/"), !trimmed.contains("\\"),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        host = ip
        name = trimmed
    }

    var url: URL {
        var parts = URLComponents()
        parts.scheme = "smb"
        parts.host = host
        parts.path = "/" + name
        return parts.url!
    }

    func volumeName(_ source: String) -> String? {
        guard source.hasPrefix("//") else { return nil }
        let fields = source.dropFirst(2).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2, fields[0].split(separator: "@").last == Substring(host),
              let ip = IPv4Address(host) else { return nil }
        let raw = String(fields[1])
        let folder = raw.removingPercentEncoding ?? raw
        guard !folder.isEmpty, SMBShare(ip, folder)?.name == folder else { return nil }
        return folder
    }

    // Query the kernel mount table without touching an unreachable network volume.
    func volumes() -> [String: URL] {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { return [:] }
        var result = [String: URL]()
        defer { free(entries) }
        func read<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        for entry in UnsafeBufferPointer(start: entries, count: Int(count)) {
            if read(entry.f_fstypename) == "smbfs", let folder = volumeName(read(entry.f_mntfromname)) {
                result[folder] = URL(fileURLWithPath: read(entry.f_mntonname), isDirectory: true)
            }
        }
        return result
    }
}

final class FileSharing: ObservableObject {
    @Published var notice = ""
    @Published private(set) var revision = 0
    private let prefs: UserDefaults
    private var events: [NSObjectProtocol] = []
    private let center = NSWorkspace.shared.notificationCenter
    private struct Selection {
        let device: NearbyReceiver
        let existing: Set<URL>
        let deadline: TimeInterval
    }
    private var selection: Selection?

    init(prefs: UserDefaults = .standard) {
        self.prefs = prefs
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            events.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                guard let self else { return }
                self.revision += 1
                self.notice = ""
                guard note.name == NSWorkspace.didMountNotification,
                      let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                      let pending = self.selection, let server = SMBShare(pending.device.address, "") else { return }
                self.record(url, volumes: server.volumes())
            })
        }
    }
    deinit { for event in events { center.removeObserver(event) } }

    private func key(_ id: UUID) -> String { "MacExtend.smb." + id.uuidString }
    func folders(_ id: UUID) -> [String] { prefs.stringArray(forKey: key(id)) ?? [] }
    func automatic(_ id: UUID) -> Bool {
        !folders(id).isEmpty && prefs.bool(forKey: key(id) + ".automatic")
    }
    func setAutomatic(_ enabled: Bool, id: UUID) {
        prefs.set(enabled, forKey: key(id) + ".automatic")
        revision += 1
    }
    func forget(_ id: UUID) {
        selection = nil
        prefs.removeObject(forKey: key(id))
        setAutomatic(false, id: id)
    }

    func begin(_ device: NearbyReceiver, existing: Set<URL>) {
        selection = Selection(device: device, existing: existing,
                              deadline: ProcessInfo.processInfo.systemUptime + 120)
    }

    func record(_ url: URL, volumes: [String: URL]) {
        guard let pending = selection, let id = pending.device.wiredID,
              ProcessInfo.processInfo.systemUptime < pending.deadline,
              !pending.existing.contains(where: { $0.path == url.path }),
              let folder = volumes.first(where: { $0.value.path == url.path })?.key,
              !folder.isEmpty, SMBShare(pending.device.address, folder)?.name == folder else { return }
        var names = folders(id)
        guard !names.contains(folder) else { return }
        let first = names.isEmpty
        names.append(folder)
        prefs.set(names, forKey: key(id))
        if first { setAutomatic(true, id: id) }
        revision += 1
    }

    func autoTargets(_ device: NearbyReceiver, authenticated: UUID?, mounted: Set<String>) -> [SMBShare] {
        guard let id = device.wiredID, authenticated == id, automatic(id),
              device.mode == .thunderbolt || device.mode == .wifi else { return [] }
        return folders(id).filter { !$0.isEmpty && !mounted.contains($0) }
            .compactMap { SMBShare(device.address, $0) }
    }

    func connected(_ device: NearbyReceiver, authenticated: UUID?) {
        selection = nil
        guard let server = SMBShare(device.address, "") else { return }
        for share in autoTargets(device, authenticated: authenticated, mounted: Set(server.volumes().keys)) {
            open(share.url)
        }
    }

    func choose(_ device: NearbyReceiver) {
        guard let server = SMBShare(device.address, "") else { return }
        begin(device, existing: Set(server.volumes().values))
        open(server.url)
    }

    func open(_ target: URL) {
        if NSWorkspace.shared.open(target) { notice = "" }
        else { selection = nil; notice = "请检查另一台 Mac 的文件共享设置。" }
    }
}

struct FileSharingRow: View {
    @ObservedObject var files: FileSharing
    let device: NearbyReceiver
    let authenticated: Bool
    @State private var confirm = false

    var body: some View {
        if let id = device.wiredID, let server = SMBShare(device.address, "") {
            let volumes = server.volumes()
            let saved = files.folders(id)
            VStack(spacing: 10) {
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive").frame(width: 30)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name + " 的文件").font(.headline).lineLimit(1)
                        Text(files.notice.isEmpty ? (volumes.isEmpty ?
                            (saved.isEmpty ? "在访达登录并选择磁盘，记住选择以便下次自动挂载" : "已记住 " + saved.joined(separator: "、")) :
                            "已挂载 " + volumes.keys.sorted().joined(separator: "、")) : files.notice)
                            .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if !saved.isEmpty {
                        Toggle("自动挂载", isOn: Binding(get: { files.automatic(id) },
                            set: { files.setAutomatic($0, id: id) }))
                    }
                    if volumes.isEmpty && saved.isEmpty {
                        Button("在访达中打开") { choose() }
                    } else {
                        Menu("在访达中打开") {
                            ForEach(Set(saved).union(volumes.keys).sorted(), id: \.self) { folder in
                                Button(folder) {
                                    if let url = volumes[folder] { files.open(url) }
                                    else if authenticated, let share = SMBShare(device.address, folder) { files.open(share.url) }
                                    else { confirm = true }
                                }
                            }
                            Divider()
                            Button("选择其他磁盘…") { choose() }
                            if !saved.isEmpty {
                                Button("忘记自动挂载列表") { files.forget(id) }
                            }
                        }.fixedSize()
                    }
                }
            }.alert(isPresented: $confirm) {
                Alert(title: Text("在访达连接" + device.name + "？"),
                      message: Text("当前未连接扩展屏。请确认另一台 Mac 的文件共享地址是 " + server.host + "。"),
                      primaryButton: .default(Text("打开访达")) { files.choose(device) },
                      secondaryButton: .cancel(Text("取消")))
            }
        }
    }

    private func choose() {
        if authenticated { files.choose(device) } else { confirm = true }
    }
}

struct ShareSetup: View {
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("文件共享").font(.headline)
                Text("开启「文件共享」，用这台 Mac 的账户在主机访达登录。可添加外接硬盘上的文件夹。")
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("打开共享设置") {
                if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension?FileSharing")!) {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preferences.sharing?Services_PersonalFileSharing")!)
                }
            }
        }.padding(.bottom, 14)
    }
}
