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
                self.refreshLinks()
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
        updateWatch(id)
        revision += 1
    }
    func forget(_ id: UUID) {
        selection = nil
        prefs.removeObject(forKey: key(id))
        prefs.removeObject(forKey: key(id) + ".external")
        prefs.removeObject(forKey: key(id) + ".pendingDisks")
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
        if first { setAutomatic(true, id: id) } else { updateWatch(id) }
        revision += 1
    }

    func autoTargets(_ device: NearbyReceiver, authenticated: UUID?, mounted: Set<String>) -> [SMBShare] {
        guard let id = device.wiredID, authenticated == id, automatic(id),
              device.mode == .thunderbolt || device.mode == .wifi else { return [] }
        return folders(id).filter { !$0.isEmpty && !mounted.contains($0) }
            .compactMap { SMBShare(device.address, $0) }
    }

    private var active: NearbyReceiver?
    private var subscribe: (([String]) -> Void)?
    private var previous: [String: Bool]?
    private var ejecting = Set<String>()

    func disconnected() {
        active = nil
        subscribe = nil
        previous = nil
        selection = nil
    }

    func connected(_ device: NearbyReceiver, authenticated: UUID?, watch: @escaping ([String]) -> Void = { _ in }) {
        disconnected()
        guard let id = device.wiredID, id == authenticated,
              device.mode == .wifi || device.mode == .thunderbolt,
              let server = SMBShare(device.address, "") else { return }
        active = device
        if device.supportsDiskSync, let pending = prefs.stringArray(forKey: key(id) + ".pendingDisks"), automatic(id) {
            let valid = pending.filter { !$0.isEmpty && SMBShare(device.address, $0)?.name == $0 }
            prefs.set(folders(id) + valid.filter { !folders(id).contains($0) }, forKey: key(id))
            prefs.set(Array(Set(external(id)).union(valid)), forKey: key(id) + ".external")
            prefs.removeObject(forKey: key(id) + ".pendingDisks")
        }
        refreshLinks()
        if device.supportsDiskSync {
            subscribe = watch
            updateWatch(id)
        } else {
            openFolders(device, server: server, id: id)
        }
    }

    private func external(_ id: UUID) -> [String] {
        prefs.stringArray(forKey: key(id) + ".external") ?? []
    }

    private func updateWatch(_ id: UUID) {
        guard active?.wiredID == id else { return }
        previous = nil
        guard automatic(id) else { subscribe?([]); return }
        subscribe?(folders(id))
        guard subscribe != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.active?.wiredID == id, self.previous == nil, self.automatic(id),
                  let device = self.active, let server = SMBShare(device.address, "") else { return }
            self.openFolders(device, server: server, id: id)
        }
    }

    private func openFolders(_ device: NearbyReceiver, server: SMBShare, id: UUID) {
        for share in autoTargets(device, authenticated: id, mounted: Set(server.volumes().keys))
        where !external(id).contains(share.name) { open(share.url) }
    }

    func receiveDisks(_ state: [String: Bool]) {
        guard let device = active, let id = device.wiredID, automatic(id),
              let server = SMBShare(device.address, "") else { return }
        let mounted = server.volumes()
        let old = previous
        let known = Set(external(id)).union(state.keys.filter { folders(id).contains($0) })
        if known != Set(external(id)) { prefs.set(Array(known), forKey: key(id) + ".external") }
        let state = Dictionary(uniqueKeysWithValues: known.map { ($0, state[$0] ?? false) })
        previous = state
        refreshLinks()
        for name in folders(id) {
            guard !name.isEmpty, let share = SMBShare(device.address, name) else { continue }
            if state[name] == false {
                if let url = mounted[name] { eject(share, url, id: id) }
            } else if mounted[name] == nil && (old == nil || (old?[name] == false && state[name] == true)) {
                open(share.url)
            }
        }
        revision += 1
    }

    private func eject(_ share: SMBShare, _ url: URL, id: UUID) {
        guard url.deletingLastPathComponent().path == "/Volumes",
              ejecting.insert(url.path).inserted else { return }
        DispatchQueue.global(qos: .utility).async {
            // No force flag. Recheck host, share and path immediately before unmounting.
            let ok = share.volumes()[share.name]?.path == url.path && Darwin.unmount(url.path, 0) == 0
            DispatchQueue.main.async {
                self.ejecting.remove(url.path)
                guard let device = self.active, device.wiredID == id, self.automatic(id),
                      device.address.debugDescription == share.host else { return }
                if self.previous?[share.name] == true && share.volumes()[share.name] == nil {
                    self.open(share.url)
                } else if !ok && share.volumes()[share.name] != nil {
                    self.notice = "未能推出 " + share.name + "，请关闭占用文件后在访达推出。"
                }
                self.refreshLinks()
            }
        }
    }

    func unavailable(_ name: String, id: UUID) -> Bool {
        active?.wiredID == id && previous?[name] == false
    }

    // Resolve only saved shortcuts against the current mount table. No network I/O in the view.
    private func shortcutPaths(_ id: UUID) -> [String: [String]] {
        let links = prefs.dictionary(forKey: key(id) + ".shortcuts") as? [String: String] ?? [:]
        let shares = Set(folders(id))
        return links.mapValues { $0.components(separatedBy: "/") }.filter { label, parts in
            guard let name = parts.first, shares.contains(name) else { return false }
            return ([label] + parts).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }
        }
    }

    func mountedShortcuts(_ id: UUID, volumes: [String: URL]) -> [String: URL] {
        shortcutPaths(id).compactMapValues { parts in
            guard let name = parts.first, !unavailable(name, id: id), let root = volumes[name] else { return nil }
            return parts.dropFirst().reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        }
    }

    private func refreshLinks() {
        guard let device = active, let id = device.wiredID,
              let server = SMBShare(device.address, ""),
              let root = prefs.string(forKey: key(id) + ".shortcutFolder") else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(root, isDirectory: true)
        guard !root.isEmpty, root != ".", root != "..", !root.contains("/"),
              (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return }
        let targets = mountedShortcuts(id, volumes: server.volumes())
        for label in shortcutPaths(id).keys {
            let link = folder.appendingPathComponent(label, isDirectory: false)
            Self.syncLink(link, target: targets[label]?.path, prefs: prefs, key: key(id) + ".link." + label)
        }
    }

    static func syncLink(_ link: URL, target: String?, prefs: UserDefaults, key: String) {
        let fm = FileManager.default
        if let current = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            guard current == prefs.string(forKey: key), current != target else { return }
            guard unlink(link.path) == 0 else { return }
            prefs.removeObject(forKey: key)
        }
        if let target, symlink(target, link.path) == 0 { prefs.set(target, forKey: key) }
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
            let shortcuts = authenticated ? files.mountedShortcuts(id, volumes: volumes) : [:]
            VStack(alignment: .leading, spacing: 14) {
                Label(device.name + " 的文件", systemImage: "externaldrive")
                    .font(.system(size: 18, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text(files.notice.isEmpty ? (volumes.isEmpty ?
                    (saved.isEmpty ? "在访达中登录并选择磁盘，下次可自动挂载。" : "已记住 " + saved.joined(separator: "、")) :
                    "已挂载 " + volumes.keys.sorted().joined(separator: "、")) : files.notice)
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(shortcuts.keys.sorted(), id: \.self) { label in
                    Button {
                        let current = files.mountedShortcuts(id, volumes: server.volumes())
                        guard let target = current[label], target == shortcuts[label] else {
                            files.notice = "该目录已断开，请重新挂载。"
                            return
                        }
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: target.path)
                    } label: {
                        HStack {
                            Label(label, systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundColor(.secondary)
                        }.frame(height: 26).contentShape(Rectangle())
                    }.buttonStyle(PlainButtonStyle())
                }
                Divider()
                HStack(spacing: 12) {
                    if !saved.isEmpty {
                        Toggle("自动挂载", isOn: Binding(get: { files.automatic(id) },
                            set: { files.setAutomatic($0, id: id) }))
                    }
                    Spacer()
                    if volumes.isEmpty && saved.isEmpty {
                        Button("在访达中打开") { choose() }
                    } else {
                        Menu("在访达中打开") {
                            ForEach(Set(saved).union(volumes.keys).filter { !files.unavailable($0, id: id) }.sorted(), id: \.self) { folder in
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

// Only disclose the state of requested, non-guest SMB shares rooted on local disks.
final class DiskWatch {
    private var observers = [NSObjectProtocol]()
    private let center = NSWorkspace.shared.notificationCenter
    private let queue = DispatchQueue(label: "MacExtend.diskWatch", qos: .utility)
    private var generation = 0
    private let names: Set<String>
    private let report: ([String: Bool]) -> Void
    init(names: Set<String>, report: @escaping ([String: Bool]) -> Void) {
        self.names = names
        self.report = report
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        }
        refresh()
    }
    deinit { for observer in observers { center.removeObserver(observer) } }

    static func snapshot(_ data: Data, names: Set<String>, local: Set<String>) -> [String: Bool]? {
        guard let records = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return nil }
        var state = [String: Bool]()
        for row in records.values {
            guard let name = row["smb_name"] as? String, names.contains(name),
                  let path = row["path"] as? String, path.hasPrefix("/Volumes/"),
                  let root = path.dropFirst(9).split(separator: "/").first, root != ".", root != ".." else { continue }
            state[name] = row["smb_guest_access"] as? Int == 0 && row["smb_shared"] as? Int == 1 && local.contains("/Volumes/" + root)
        }
        return state
    }

    private func refresh() {
        generation += 1
        let token = generation
        queue.async { [weak self, names] in
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/sharing")
            process.arguments = ["-l", "-f", "json"]
            process.standardOutput = pipe
            do { try process.run() } catch { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) else { return }
            let local = Set(volumes.filter { $0.path.hasPrefix("/Volumes/") && (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true }.map(\.path))
            guard let state = Self.snapshot(data, names: names, local: local) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.report(state)
            }
        }
    }
}
