import AVFoundation
import CoreAudio
import AudioToolbox
import OSLog

private let audioLog = Logger(subsystem: "local.macextend.MacExtend", category: "SpeakerSync")
private func nowSeconds() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

enum SpeakerMode: String, CaseIterable {
    case local = "仅主机"
    case remote = "仅扩展屏"
    case both = "双机同步播放"
}

// The render callback reads a time-indexed stereo buffer. Missing and late
// samples become silence instead of shifting the remainder of the song.
final class SpeakerOutput {
    private let engine = AVAudioEngine()
    private let ring: UnsafeMutablePointer<MXSpeakerBuffer>
    private var late = 0
    private var packets = 0

    init() throws {
        guard let buffer = MXCreateSpeakerBuffer() else { throw ConnectionProblem("音频缓冲区不足。") }
        ring = buffer
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let node = AVAudioSourceNode(format: format) { [weak self] _, time, count, buffers in
            let output = UnsafeMutableAudioBufferListPointer(buffers)
            guard let self, output.count == 2, let left = output[0].mData, let right = output[1].mData else {
                for buffer in output { memset(buffer.mData!, 0, Int(buffer.mDataByteSize)) }
                return noErr
            }
            let start = Int64((AVAudioTime.seconds(forHostTime: time.pointee.mHostTime) * 48000).rounded())
            MXRender(self.ring, start, Int32(count), left.assumingMemoryBound(to: Float.self),
                     right.assumingMemoryBound(to: Float.self))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    func enqueue(_ data: Data, at time: Double, volume: Float) {
        let lead = time - nowSeconds()
        guard lead.isFinite, abs(lead) < 0.4, engine.isRunning else { return }
        packets += 1
        if lead < 0 { late += 1 }
        if packets % 300 == 1 {
            let rendered = MXRendered(ring)
            let missing = MXMissing(ring)
            let jumps = MXJumps(ring)
            audioLog.notice("packets=\(self.packets) late=\(self.late) rendered=\(rendered) missing=\(missing) jumps=\(jumps)")
        }
        let target = Int64((time * 48000).rounded())
        data.withUnsafeBytes { bytes in
            MXEnqueue(ring, bytes.baseAddress, Int32(bytes.count / 8), target, volume)
        }
    }

    deinit { free(ring) }

    var running: Bool { engine.isRunning }
    func stop() { engine.stop() }
}

@available(macOS 14.2, *)
private final class SystemSound {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var proc: AudioDeviceIOProcID?

    func start(_ receive: @escaping (Data, Double) -> Void) throws {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var pid = getpid()
        var own: AudioObjectID = 0
        var size: UInt32 = 4
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 4, &pid, &size, &own))
        guard own != 0 else { throw ConnectionProblem("无法隔离本机播放声音。") }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
        description.name = "Mac 扩展屏"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tap))
        var output: AudioObjectID = 0
        address.mSelector = kAudioHardwarePropertyDefaultOutputDevice
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &output))
        var deviceUID: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<CFString>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        try check(AudioObjectGetPropertyData(output, &address, 0, nil, &size, &deviceUID))
        guard let uid = deviceUID?.takeRetainedValue() else { throw ConnectionProblem("未找到音频输出。") }
        let config: [String: Any] = [
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceNameKey: "MacExtend Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]]
        ]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device))
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout.size(ofValue: format))
        address.mSelector = kAudioTapPropertyFormat
        try check(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format))
        guard format.mSampleRate == 48000, format.mChannelsPerFrame == 2,
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
            throw ConnectionProblem("请将主机音频输出设为 48 kHz 立体声。")
        }
        let queue = DispatchQueue(label: "MacExtend.systemSound", qos: .userInteractive)
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, timestamp, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let left = buffers.first, let bytes = left.mData, left.mDataByteSize > 0 else { return }
            let data: Data
            if buffers.count == 1 && left.mNumberChannels == 2 {
                data = Data(bytes: bytes, count: Int(left.mDataByteSize))
            } else if buffers.count == 2, let right = buffers[1].mData, buffers[1].mDataByteSize == left.mDataByteSize {
                let frames = Int(left.mDataByteSize) / 4
                var interleaved = Data(count: frames * 8)
                interleaved.withUnsafeMutableBytes { raw in
                    let stereo = raw.bindMemory(to: Float.self)
                    for i in 0..<frames {
                        stereo[2*i] = bytes.assumingMemoryBound(to: Float.self)[i]
                        stereo[2*i+1] = right.assumingMemoryBound(to: Float.self)[i]
                    }
                }
                data = interleaved
            } else { return }
            let time = AVAudioTime.seconds(forHostTime: timestamp.pointee.mHostTime)
            receive(data, time)
        })
        try check(AudioDeviceStart(device, proc))
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw ConnectionProblem("无法捕获系统音频（\(status)），请检查系统音频录制权限。") }
    }

    deinit {
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
    }
}

enum SpeakerPacket {
    static let ping: UInt8 = 31
    static let pcm: UInt8 = 32
    static let stop: UInt8 = 33
    static let pong: UInt8 = 34

    static func audio(_ data: Data, time: Double, gain: UInt8) -> Data {
        var packet = Data(capacity: 10 + data.count)
        packet.append(pcm)
        packet.append(gain)
        var bits = time.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { packet.append(contentsOf: $0) }
        if gain == 0 {
            // Keep timestamps continuous without forwarding muted content.
            packet.count += data.count
        } else {
            packet.append(data)
        }
        return packet
    }

    static func number(_ value: Double) -> Data {
        withUnsafeBytes(of: value.bitPattern.littleEndian) { Data($0) }
    }

    static func read(_ data: Data, _ index: Int) -> Double {
        let bits = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index, as: UInt64.self) }
        return Double(bitPattern: UInt64(littleEndian: bits))
    }
}

// The tap only hands off owned PCM. Keep the local timeline independent of
// AppKit and serialize all writes to this output's single-producer ring.
final class SpeakerDelivery {
    private let queue = DispatchQueue(label: "MacExtend.speaker.delivery", qos: .userInitiated)
    private var enabled = false

    func enable(_ value: Bool) {
        queue.async { self.enabled = value }
    }

    func submit(_ data: Data, target: Double, play: @escaping (Data, Double) -> Void) {
        queue.async {
            if self.enabled && target > nowSeconds() { play(data, target) }
        }
    }
}

// The process tap delivers pre-fader PCM. Observe the actual default output
// on the main queue, never query Core Audio from a render or capture callback.
@available(macOS 14.2, *)
final class HostOutputLevel {
    private typealias Address = AudioObjectPropertyAddress
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var device: AudioObjectID = 0
    private var listeners: [(AudioObjectID, Address, AudioObjectPropertyListenerBlock)] = []
    private(set) var gain: Float = 0

    private func read(_ id: AudioObjectID, _ address: Address, _ initial: UInt32) -> UInt32? {
        var key = address, result = initial
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &key, 0, nil, &size, &result) == noErr,
              size == MemoryLayout<UInt32>.size else { return nil }
        return result
    }

    private func observe(_ id: AudioObjectID, _ address: Address) {
        var key = address
        let callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
        if AudioObjectHasProperty(id, &key),
           AudioObjectAddPropertyListenerBlock(id, &key, .main, callback) == noErr {
            listeners.append((id, key, callback))
        }
    }

    private func clear() {
        for (id, address, callback) in listeners {
            var key = address
            AudioObjectRemovePropertyListenerBlock(id, &key, .main, callback)
        }
        listeners.removeAll()
    }

    func refresh() {
        let route = Address(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                            mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let current = read(system, route, UInt32(0)) ?? 0
        func output(_ selector: AudioObjectPropertySelector, _ channel: UInt32 = 0) -> Address {
            Address(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput, mElement: channel)
        }
        let mute = (0...2).map { output(kAudioDevicePropertyMute, UInt32($0)) }
        let volumes = [output(kAudioDevicePropertyVolumeScalar),
                       output(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
                       output(kAudioDevicePropertyVolumeScalar, 1),
                       output(kAudioDevicePropertyVolumeScalar, 2)]
        if current != device || listeners.isEmpty {
            clear()
            device = current
            observe(system, route)
            if device != 0 {
                for address in mute + volumes { observe(device, address) }
            }
        }
        guard current != 0 else { gain = 0; return }
        let flags = mute.map { read(current, $0, UInt32(0)) }
        if flags[0] == 1 || (flags[1] == 1 && flags[2] == 1) { gain = 0; return }
        func scalar(_ key: Address) -> Float? {
            guard let bits = read(current, key, UInt32(0)) else { return nil }
            let value = Float(bitPattern: bits)
            return value.isFinite ? min(1, max(0, value)) : nil
        }
        // Fixed-level outputs such as HDMI have no software volume control.
        gain = scalar(volumes[0]) ?? scalar(volumes[1]) ?? volumes.suffix(2).compactMap(scalar).max() ?? 1
    }

    deinit { clear() }
}

enum SpeakerGain {
    static func percent(mode: SpeakerMode, trim: Float, host: Float) -> UInt8 {
        let gain = mode == .both ? host * trim : trim
        return UInt8((min(1, max(0, gain)) * 100).rounded())
    }
}

final class SpeakerSender {
    private let delay: Double = 0.085
    private let remoteTrim: Double
    private var lastBlock: Double?
    private var capture: AnyObject?

    init(receiver: UUID?) {
        // Optional acoustic calibration in milliseconds for this speaker pair.
        let milliseconds = receiver.map {
            UserDefaults.standard.double(forKey: "SpeakerTrimMs." + $0.uuidString)
        } ?? 0
        remoteTrim = max(-10, min(10, milliseconds)) / 1000
    }

    private var local: SpeakerOutput?
    private var timer: Timer?
    private var lastReply = nowSeconds()
    private var offset: Double?
    private var clockSamples: [(rtt: Double, offset: Double)] = []
    private var replies = 0
    private let delivery = SpeakerDelivery()
    var mode: SpeakerMode = .both {
        didSet { delivery.enable(mode == .both) }
    }
    var volume: Float = 0.75
    var send: ((Data) -> Void)?
    var failure: ((String) -> Void)?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.ping() }
        ping()
    }

    private func ping() {
        if let lastBlock, (nowSeconds() - lastBlock > 2 || local?.running != true) {
            failure?("音频设备已停止，已恢复主机播放。")
            return
        }
        if nowSeconds() - lastReply > 3 {
            failure?("声音同步超时，已恢复主机播放。")
            return
        }
        send?(Data([SpeakerPacket.ping]) + SpeakerPacket.number(nowSeconds()))
    }

    func reply(_ data: Data) {
        guard data.count == 17 else { failure?("扩展屏音频输出不可用。"); return }
        let now = nowSeconds()
        let rtt = now - SpeakerPacket.read(data, 1)
        let estimate = SpeakerPacket.read(data, 9) + rtt / 2 - now
        guard estimate.isFinite, rtt >= 0, rtt < 0.15 else { return }
        lastReply = now
        // Keep the quickest recent round trip. A congested video frame must
        // not shift the speaker clock abruptly at a sampling boundary.
        clockSamples.append((rtt, estimate))
        if clockSamples.count > 12 { clockSamples.removeFirst() }
        guard let best = clockSamples.min(by: { $0.rtt < $1.rtt }) else { return }
        if let previous = offset, capture != nil {
            offset = previous + min(0.00005, max(-0.00005, best.offset - previous))
        } else {
            offset = best.offset
        }
        replies += 1
        if replies < 4 { ping(); return }
        guard capture == nil, #available(macOS 14.2, *) else { return }
        do {
            let level = HostOutputLevel()
            level.refresh()
            let output = try SpeakerOutput()
            local = output
            delivery.enable(mode == .both)
            let tap = SystemSound()
            capture = tap
            let consume: (Data, Double) -> Void = { [weak self, weak output, delivery, delay] data, timestamp in
                guard data.count <= 65536 else { return }
                let target = timestamp + delay
                delivery.submit(data, target: target) { [weak output] pcm, time in
                    output?.enqueue(pcm, at: time, volume: 1)
                }
                // Cipher sequence and network backpressure belong to the main queue.
                DispatchQueue.main.async { [weak self] in
                    guard let self, let offset = self.offset, self.capture != nil else { return }
                    let now = nowSeconds()
                    self.lastBlock = now
                    let remoteTime = target + offset + self.remoteTrim
                    guard target + self.remoteTrim > now else { return }
                    let gain = SpeakerGain.percent(mode: self.mode, trim: self.volume, host: level.gain)
                    self.send?(SpeakerPacket.audio(data, time: remoteTime, gain: gain))
                }
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    try tap.start(consume)
                    DispatchQueue.main.async { [weak self] in self?.lastBlock = nowSeconds() }
                } catch {
                    DispatchQueue.main.async { [weak self] in self?.failure?(error.localizedDescription) }
                }
            }
            audioLog.notice("clock RTT ms=\(best.rtt * 1000)")
        } catch { failure?(error.localizedDescription) }
    }

    func stop() {
        timer?.invalidate()
        let old = capture
        capture = nil
        DispatchQueue.global().async { withExtendedLifetime(old) {} }
        delivery.enable(false)
        local?.stop()
        local = nil
        send?(Data([SpeakerPacket.stop]))
    }
}

final class SpeakerReceiver {
    private var output: SpeakerOutput?

    func receive(_ data: Data) -> Data? {
        switch data.first {
        case SpeakerPacket.ping where data.count == 9:
            if output?.running != true {
                output?.stop()
                output = try? SpeakerOutput()
            }
            guard output != nil else { return Data([SpeakerPacket.pong]) }
            return Data([SpeakerPacket.pong]) + data.dropFirst() + SpeakerPacket.number(nowSeconds())
        case SpeakerPacket.pcm where data.count > 10 && data.count <= 65546 && (data.count - 10) % 8 == 0:
            output?.enqueue(data.dropFirst(10), at: SpeakerPacket.read(data, 2), volume: Float(min(data[1], 100)) / 100)
        case SpeakerPacket.stop:
            stop()
        default: break
        }
        return nil
    }

    func stop() {
        output?.stop()
        output = nil
    }
}
