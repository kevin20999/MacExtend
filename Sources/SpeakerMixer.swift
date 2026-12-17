import AVFoundation
import AudioToolbox
import Combine

struct SpeakerRoute: Identifiable {
    let id: String
    let name: String
    let symbol: String
    let device: AudioDeviceID?
    var enabled: Bool
    var limit: Float
    var delay: Double
    var remote: Bool { device == nil }
}

private enum Hardware {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    }
    static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var key = address(selector), size: UInt32 = 4, result: UInt32 = 0
        return AudioObjectGetPropertyData(id, &key, 0, nil, &size, &result) == noErr ? result : 0
    }
    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var key = address(selector), size = UInt32(MemoryLayout<CFString>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(id, &key, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
    static var current: AudioObjectID { number(system, kAudioHardwarePropertyDefaultOutputDevice) }
    static func secondaryVolume(_ id: AudioDeviceID, uid: String) -> Float? {
        guard id != current, string(id, kAudioDevicePropertyDeviceUID) == uid else { return nil }
        var key = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
        var size: UInt32 = 4, value: Float = 0
        guard AudioObjectGetPropertyData(id, &key, 0, nil, &size, &value) == noErr,
              size == 4, (0...1).contains(value) else { return nil }
        return value
    }
    static func setSecondaryVolume(_ value: Float, id: AudioDeviceID, uid: String) -> Bool {
        var key = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
        var writable = DarwinBoolean(false), level = value
        guard (0...1).contains(value),
              AudioObjectIsPropertySettable(id, &key, &writable) == noErr, writable.boolValue,
              string(id, kAudioDevicePropertyDeviceUID) == uid, id != current else { return false }
        return AudioObjectSetPropertyData(id, &key, 0, nil, 4, &level) == noErr
    }
    static func outputs() -> [SpeakerRoute] {
        var key = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &key, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size)/4)
        guard AudioObjectGetPropertyData(system, &key, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.prefix(Int(size)/4).compactMap { id -> SpeakerRoute? in
            var streams = address(kAudioDevicePropertyStreams)
            streams.mScope = kAudioDevicePropertyScopeOutput
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &bytes) == noErr, bytes > 0,
                  let name = string(id, kAudioObjectPropertyName),
                  let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let builtIn = number(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
            guard (builtIn && (uid == "BuiltInSpeakerDevice" || name.contains("扬声器") || name.localizedCaseInsensitiveContains("speaker"))) || name.contains("Studio Display") else { return nil }
            return SpeakerRoute(id: uid, name: builtIn ? name.replacingOccurrences(of: "扬声器", with: "")
                .replacingOccurrences(of: " Speakers", with: "") : "Studio Display",
                symbol: builtIn ? "laptopcomputer" : "display", device: id,
                enabled: id == current, limit: 1, delay: 0)
        }.sorted { $0.symbol > $1.symbol }
    }
}

// Only this serial queue writes local rings. Neither UI work nor the network
// cipher can block the output callbacks.
private final class MixerFeed {
    struct Sink {
        let id: String
        let output: SpeakerOutput
        let gain: Float
        let delay: Double
    }
    private let queue = DispatchQueue(label: "MacExtend.localOutputs", qos: .userInitiated)
    private lazy var delivery = SpeakerDelivery(queue: queue)
    private var sinks = [Sink]()
    private var probe: SpeakerProbe?
    func calibrate(_ value: SpeakerProbe?) { queue.async { self.probe = value } }
    func update(_ values: [Sink]) {
        queue.async { self.sinks = values }
        delivery.enable(!values.isEmpty)
    }
    func submit(_ pcm: Data, time: Double) {
        delivery.submit(pcm, target: time) { pcm, time in
            for sink in self.sinks {
                let data = self.probe?.block(id: sink.id, time: time, bytes: pcm.count) ?? pcm
                sink.output.enqueue(data, at: time + sink.delay, volume: sink.gain)
            }
        }
    }
}

final class SpeakerMixer: ObservableObject {
    @Published private(set) var routes = [SpeakerRoute]()
    @Published private(set) var gain: Float = 1
    @Published var notice = ""
    @Published private(set) var measuring = false
    @Published private(set) var result = ""
    private var probe: SpeakerProbe?
    private var input: CalibrationInput?
    private var request = UUID()
    private var monitor: AnyObject?
    private var listeners = [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)]()
    private var outputs = [AudioDeviceID: SpeakerOutput]()
    private var tap: AnyObject?
    private var feed = MixerFeed()
    private let lifecycle = DispatchQueue(label: "MacExtend.tap.lifecycle", qos: .userInitiated)
    private var watchdog: Timer?
    private var lastBlock: TimeInterval?
    private var primary: AudioDeviceID = 0
    private var secondaryLevels = SecondarySpeakerLevels()
    private weak var session: HostSession?
    private var peerID: UUID?
    private var peerName = ""
    private var ready = false
    private var running = false
    private var configured = false
    private let defaults = UserDefaults.standard
    private func key(_ id: String, _ field: String) -> String { "MacExtend.mix." + id + "." + field }

    func cancelCalibration() {
        guard measuring else { return }
        request = UUID()
        input?.stop()
        input = nil
        probe = nil
        feed.calibrate(nil)
        measuring = false
        result = ""
    }

    func calibrate() {
        guard !measuring else { return }
        let selected = routes.filter(\.enabled)
        guard selected.count >= 2, tap != nil, lastBlock != nil, gain > 0,
              selected.allSatisfy({ $0.limit > 0 && (!$0.remote || ready) }) else {
            result = "请开启至少两台扬声器，取消静音并等待播放就绪。"
            return
        }
        measuring = true
        result = "等待麦克风授权…"
        let token = UUID()
        request = token
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.request == token else { return }
                guard granted else {
                    self.cancelCalibration()
                    self.result = "未获得麦克风权限，可手动微调。"
                    return
                }
                let input = CalibrationInput()
                do { try input.begin() } catch {
                    self.cancelCalibration()
                    self.result = "麦克风不可用，请检查系统输入设备。"
                    return
                }
                self.input = input
                let start = AVAudioTime.seconds(forHostTime: mach_absolute_time()) + 0.6
                let probe = SpeakerProbe(ids: selected.map(\.id), start: start)
                self.probe = probe
                self.feed.calibrate(probe)
                self.result = "正在依次播放测试音…"
                DispatchQueue.main.asyncAfter(deadline: .now() + probe.duration + 0.8) { [weak self] in
                    guard let self, self.request == token else { return }
                    let corrections = input.finish(probe)
                    self.cancelCalibration()
                    guard let corrections, self.routes.filter(\.enabled).map(\.id) == probe.ids,
                          zip(selected, corrections).allSatisfy({ abs($0.delay + $1) <= 25 }) else {
                        self.result = "信号不清晰或偏差过大，已保留原设置。"
                        return
                    }
                    for (row, delta) in zip(selected, corrections) {
                        self.adjust(row.id, delay: ((row.delay + delta) * 2).rounded() / 2)
                    }
                    self.result = "校准完成，已保存各扬声器的延迟。"
                }
            }
        }
    }

    func start() {
        guard #available(macOS 14.2, *), !running else { return }
        running = true
        configured = defaults.bool(forKey: "MacExtend.mix.configured")
        let volume = HostOutputLevel()
        volume.changed = { [weak self] level in self?.gain = level; self?.updateFeed() }
        volume.refresh()
        gain = volume.gain
        monitor = volume
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = Hardware.address(selector)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
            if AudioObjectAddPropertyListenerBlock(Hardware.system, &address, .main, block) == noErr {
                listeners.append((address, block))
            }
        }
        refresh()
    }

    private func refresh() {
        guard running else { return }
        let current = Hardware.current
        var rows = Hardware.outputs()
        let old = routes.filter { !$0.remote }
        guard current != primary || old.map(\.device) != rows.map(\.device) || old.map(\.id) != rows.map(\.id) else { return }
        cancelCalibration()
        if current != primary {
            releaseTap()
            // Both listeners receive the route change, in unspecified order.
            // Read the new master before touching the previous default device.
            if #available(macOS 14.2, *) { (monitor as? HostOutputLevel)?.refresh() }
        }
        primary = current
        if !rows.contains(where: { $0.device == current }) {
            // Never mirror a new headphone or private output into the room.
            session?.setAudio(false)
            ready = false
            configured = false
            routes = []
            releaseTap()
            return
        }
        for i in rows.indices {
            let id = rows[i].id
            if configured {
                rows[i].enabled = defaults.object(forKey: key(id,"on")) as? Bool ?? rows[i].enabled
                rows[i].limit = defaults.object(forKey: key(id,"limit")) as? Float ?? 1
            }
            rows[i].delay = defaults.double(forKey: key(id,"delay"))
        }
        routes = rows + routes.filter(\.remote)
        if let session, session.canPlayAudio, let peerID, !routes.contains(where: \.remote) {
            attach(session, id: peerID, name: peerName)
            return
        }
        ensureOutput()
        apply()
    }

    func attach(_ host: HostSession?, id: UUID? = nil, name: String = "") {
        cancelCalibration()
        if session !== host { session?.setAudio(false) }
        session = host
        peerID = id
        peerName = name
        ready = false
        routes.removeAll(where: \.remote)
        if let host, host.canPlayAudio, let id, !routes.isEmpty {
            let uid = "peer." + id.uuidString
            routes.append(SpeakerRoute(id: uid, name: name, symbol: "bolt.horizontal.circle", device: nil,
                enabled: defaults.bool(forKey: key(uid,"on")),
                limit: defaults.object(forKey: key(uid,"limit")) as? Float ?? 0.75,
                delay: defaults.double(forKey: key(uid,"delay"))))
            host.onAudioReady = { [weak self, weak host] in
                guard let self, let host, self.session === host else { return }
                self.ready = true
                self.apply()
            }
            host.onAudioFailure = { [weak self, weak host] message in
                guard let self, let host, self.session === host else { return }
                self.ready = false
                if let i = self.routes.firstIndex(where: \.remote) { self.routes[i].enabled = false }
                self.ensureOutput()
                self.apply()
                self.notice = message
            }
            if routes.last?.enabled == true { host.setAudio(true) }
        }
        ensureOutput()
        apply()
    }

    private func ensureOutput() {
        if !routes.contains(where: \.enabled), let i = routes.firstIndex(where: { $0.device == primary }) {
            routes[i].enabled = true
        }
    }

    func toggle(_ id: String) {
        cancelCalibration()
        guard let i = routes.firstIndex(where: { $0.id == id }) else { return }
        if routes[i].enabled && routes.filter(\.enabled).count == 1 {
            notice = "请先打开另一台扬声器，或按键盘静音键。"
            return
        }
        configured = true
        defaults.set(true, forKey: "MacExtend.mix.configured")
        notice = ""
        routes[i].enabled.toggle()
        for route in routes { defaults.set(route.enabled, forKey: key(route.id,"on")) }
        if routes[i].remote {
            ready = false
            session?.setAudio(routes[i].enabled)
        }
        apply()
    }

    func adjust(_ id: String, limit: Float? = nil, delay: Double? = nil) {
        cancelCalibration()
        guard let i = routes.firstIndex(where: { $0.id == id }) else { return }
        configured = true
        defaults.set(true, forKey: "MacExtend.mix.configured")
        if let limit {
            routes[i].limit = min(1, max(0, limit))
            defaults.set(routes[i].limit, forKey: key(id,"limit"))
        }
        if let delay {
            routes[i].delay = min(25, max(-25, delay))
            defaults.set(routes[i].delay, forKey: key(id,"delay"))
        }
        apply()
    }

    func toggleMute() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
        var size: UInt32 = 4, value: UInt32 = 0
        guard primary == Hardware.current,
              AudioObjectGetPropertyData(primary, &address, 0, nil, &size, &value) == noErr else {
            notice = "请使用键盘静音键。"; return
        }
        value = value == 0 ? 1 : 0
        if AudioObjectSetPropertyData(primary, &address, 0, nil, 4, &value) != noErr {
            notice = "请使用键盘静音键。"
        } else { notice = "" }
    }

    private func releaseLevels(except active: Set<String> = []) {
        let rows = routes
        secondaryLevels.release(except: active, current: { uid in
            guard let id = rows.first(where: { $0.id == uid })?.device else { return nil }
            return Hardware.secondaryVolume(id, uid: uid)
        }, restore: { uid, value in
            guard let id = rows.first(where: { $0.id == uid })?.device else { return }
            _ = Hardware.setSecondaryVolume(value, id: id, uid: uid)
        })
    }

    private func updateFeed() {
        guard primary == Hardware.current else { return }
        releaseLevels(except: Set(routes.filter { $0.enabled && !$0.remote && $0.device != primary }.map(\.id)))
        feed.update(routes.compactMap { row in
            guard row.enabled, let id = row.device, let output = outputs[id] else { return nil }
            var follows = id == primary
            if !follows, gain > 0, row.limit > 0, let level = Hardware.secondaryVolume(id, uid: row.id) {
                follows = secondaryLevels.follow(row.id, current: level, target: gain) {
                    Hardware.setSecondaryVolume($0, id: id, uid: row.id)
                }
            }
            let level = SpeakerGain.local(trim: row.limit, host: gain, hardwareFollowsHost: follows)
            return MixerFeed.Sink(id: row.id, output: output, gain: level, delay: row.delay / 1000)
        })
    }

    private func apply() {
        guard #available(macOS 14.2, *), running, !routes.isEmpty else { return }
        let local = routes.filter { !$0.remote && $0.enabled }
        if !ready && (local.isEmpty || (local.count == 1 && local[0].device == primary && local[0].limit == 1)) {
            releaseTap()
            return
        }
        do {
            let ids = local.compactMap(\.device)
            for id in ids where outputs[id] == nil { outputs[id] = try SpeakerOutput(device: id) }
            for id in Array(outputs.keys) where !ids.contains(id) { outputs.removeValue(forKey: id)?.stop() }
            updateFeed()
            guard tap == nil else { return }
            let capture = SystemSound()
            tap = capture
            lifecycle.async { [weak self, feed] in
                do {
                    try capture.start { [weak self, weak capture] data, timestamp in
                        guard capture != nil, data.count <= 65536 else { return }
                        let target = timestamp + 0.085
                        feed.submit(data, time: target)
                        DispatchQueue.main.async { [weak self, weak capture] in
                            guard let self, let capture, self.tap === capture else { return }
                            self.lastBlock = ProcessInfo.processInfo.systemUptime
                            guard self.ready, let row = self.routes.last, row.remote, row.enabled else { return }
                            let gain = SpeakerGain.percent(mode: .both, trim: row.limit, host: self.gain)
                            let pcm = self.probe?.block(id: row.id, time: target, bytes: data.count) ?? data
                            self.session?.forwardAudio(pcm, target: target + row.delay / 1000, gain: gain)
                        }
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.tap === capture else { return }
                        self.lastBlock = ProcessInfo.processInfo.systemUptime
                        self.watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                            guard let self, let last = self.lastBlock else { return }
                            if ProcessInfo.processInfo.systemUptime - last > 2 || self.outputs.values.contains(where: { !$0.running }) {
                                self.fail("声音设备已停止，已恢复系统播放。")
                            }
                        }
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.tap === capture else { return }
                        self.fail(error.localizedDescription)
                    }
                }
            }
        } catch { fail(error.localizedDescription) }
    }

    private func fail(_ reason: String) {
        session?.setAudio(false)
        ready = false
        releaseTap()
        for i in routes.indices { routes[i].enabled = routes[i].device == primary; routes[i].limit = 1 }
        notice = reason
    }
    private func releaseTap() {
        cancelCalibration()
        lastBlock = nil
        watchdog?.invalidate()
        watchdog = nil
        feed.update([])
        feed = MixerFeed()
        outputs.values.forEach { $0.stop() }
        outputs.removeAll()
        releaseLevels()
        let old = tap
        tap = nil
        if let old { lifecycle.async { withExtendedLifetime(old) {} } }
    }
    func stop() {
        running = false
        session?.setAudio(false)
        session = nil
        peerID = nil
        ready = false
        releaseTap()
        monitor = nil
        for (address, block) in listeners {
            var key = address
            AudioObjectRemovePropertyListenerBlock(Hardware.system, &key, .main, block)
        }
        listeners.removeAll()
        primary = 0
        routes = []
    }
}
