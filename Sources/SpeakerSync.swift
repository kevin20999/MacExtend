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

    init(device: AudioDeviceID? = nil) throws {
        if var id = device {
            guard let unit = engine.outputNode.audioUnit,
                  AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                       kAudioUnitScope_Global, 0, &id, 4) == noErr else {
                throw ConnectionProblem("无法选择扬声器。")
            }
        }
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

enum SpeakerPCM {
    // Preserve L/R at unity. Fold centre, LFE and paired surrounds only when
    // present. Bound both channels together to preserve the stereo image.
    static func stereo(_ buffers: UnsafeMutableAudioBufferListPointer, channels: Int) -> Data? {
        guard channels == 2 || channels == 8, let first = buffers.first,
              let bytes = first.mData, first.mDataByteSize > 0 else { return nil }
        let packed = buffers.count == 1 && first.mNumberChannels == channels
        let stride = packed ? channels : 1
        guard Int(first.mDataByteSize) % (4 * stride) == 0 else { return nil }
        let count = Int(first.mDataByteSize) / (4 * stride)
        if packed && channels == 2 { return Data(bytes: bytes, count: count * 8) }
        guard packed || (buffers.count == channels && buffers.allSatisfy({
            $0.mNumberChannels == 1 && $0.mData != nil && $0.mDataByteSize == first.mDataByteSize
        })) else { return nil }
        return withUnsafeTemporaryAllocation(of: UnsafePointer<Float>.self, capacity: channels) { source in
            for i in 0..<channels {
                source[i] = UnsafePointer(buffers[packed ? 0 : i].mData!.assumingMemoryBound(to: Float.self) + (packed ? i : 0))
            }
            var data = Data(count: count * 8)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Float.self)
                for i in 0..<count {
                    let j = i * stride
                    var l = source[0][j], r = source[1][j]
                    if channels == 8 {
                        let middle = source[2][j] * 0.70710678 + source[3][j] * 0.5
                        l += middle + (source[4][j] + source[6][j]) * 0.70710678
                        r += middle + (source[5][j] + source[7][j]) * 0.70710678
                        let peak = max(1, abs(l), abs(r))
                        l /= peak
                        r /= peak
                    }
                    dst[i*2] = l
                    dst[i*2+1] = r
                }
            }
            return data
        }
    }
}

@available(macOS 14.2, *)
final class SystemSound {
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
        var output: AudioObjectID = 0
        address.mSelector = kAudioHardwarePropertyDefaultOutputDevice
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &output))
        var deviceUID: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<CFString>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        try check(AudioObjectGetPropertyData(output, &address, 0, nil, &size, &deviceUID))
        guard let uid = deviceUID?.takeRetainedValue() else { throw ConnectionProblem("未找到音频输出。") }
        // Global stereo mixdown attenuates ordinary stereo on the eight-channel
        // Studio Display. Capture its output stream before that mixdown.
        var stream = AudioStreamBasicDescription()
        var streamKey = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeOutput, mElement: 0)
        var bytes = UInt32(MemoryLayout.size(ofValue: stream))
        let direct = AudioObjectGetPropertyData(output, &streamKey, 0, nil, &bytes, &stream) == noErr
            && stream.mChannelsPerFrame == 8 && (uid as String).contains("Studio Display")
        let description = direct
            ? CATapDescription(excludingProcesses: [own], deviceUID: uid as String, stream: 0)
            : CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
        description.name = "Mac 扩展屏"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tap))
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
        guard format.mSampleRate == 48000, (format.mChannelsPerFrame == 2 || (direct && format.mChannelsPerFrame == 8)),
              format.mBitsPerChannel == 32, format.mFormatFlags & kAudioFormatFlagIsFloat != 0 else {
            throw ConnectionProblem("请将主机音频输出设为 48 kHz 立体声。")
        }
        let channels = Int(format.mChannelsPerFrame)
        let queue = DispatchQueue(label: "MacExtend.systemSound", qos: .userInteractive)
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, timestamp, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let data = SpeakerPCM.stereo(buffers, channels: channels) else { return }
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
    private let queue: DispatchQueue
    init(queue: DispatchQueue = DispatchQueue(label: "MacExtend.speaker.delivery", qos: .userInitiated)) {
        self.queue = queue
    }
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
    var changed: ((Float) -> Void)?
    private(set) var gain: Float = 0 {
        didSet { if gain != oldValue { changed?(gain) } }
    }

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
    // Apply the host level once. Muting still gates PCM, including audio in
    // flight while a hardware volume change is being applied.
    static func local(trim: Float, host: Float, hardwareFollowsHost: Bool) -> Float {
        guard host > 0, trim > 0 else { return 0 }
        return min(1, trim) * (hardwareFollowsHost ? 1 : min(1, host))
    }

    static func percent(mode: SpeakerMode, trim: Float, host: Float) -> UInt8 {
        let gain = mode == .both ? host * trim : trim
        return UInt8((min(1, max(0, gain)) * 100).rounded())
    }
}

// Main queue only. Track the level before the first write per physical device.
// Never restore over a later manual adjustment, or onto a new default output.
struct SecondarySpeakerLevels {
    private struct Adjustment {
        let original: Float
        var applied: Float
    }
    private var changes = [String: Adjustment]()

    mutating func follow(_ uid: String, current: Float, target: Float,
                         write: (Float) -> Bool) -> Bool {
        guard target > 0, target <= 1, (0...1).contains(current) else { return false }
        if let previous = changes[uid], abs(previous.applied - current) > 0.01 {
            changes.removeValue(forKey: uid)
        }
        if abs(current - target) < 0.001 { return true }
        if let previous = changes[uid], previous.applied == target { return true }
        guard write(target) else { return false }
        changes[uid] = Adjustment(original: changes[uid]?.original ?? current, applied: target)
        return true
    }

    mutating func release(except active: Set<String>, current: (String) -> Float?,
                          restore: (String, Float) -> Void) {
        for uid in Array(changes.keys) where !active.contains(uid) {
            guard let change = changes.removeValue(forKey: uid),
                  let actual = current(uid), abs(actual - change.applied) <= 0.01 else { continue }
            restore(uid, change.original)
        }
    }
}

final class SpeakerSender {
    private let remoteTrim: Double
    init(receiver: UUID?) {
        let milliseconds = receiver.map {
            UserDefaults.standard.double(forKey: "SpeakerTrimMs." + $0.uuidString)
        } ?? 0
        remoteTrim = max(-10, min(10, milliseconds)) / 1000
    }

    private var timer: Timer?
    private var lastReply = nowSeconds()
    private var offset: Double?
    private var clockSamples: [(rtt: Double, offset: Double)] = []
    private var replies = 0
    private var ready = false
    var onReady: (() -> Void)?
    func forward(_ data: Data, target: Double, gain: UInt8) {
        guard ready, let offset, target + remoteTrim > nowSeconds() else { return }
        send?(SpeakerPacket.audio(data, time: target + offset + remoteTrim, gain: gain))
    }
    var send: ((Data) -> Void)?
    var failure: ((String) -> Void)?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.ping() }
        ping()
    }

    private func ping() {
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
        if let previous = offset, ready {
            offset = previous + min(0.00005, max(-0.00005, best.offset - previous))
        } else {
            offset = best.offset
        }
        replies += 1
        if replies < 4 { ping(); return }
        guard !ready else { return }
        ready = true
        onReady?()
    }

    func stop() {
        timer?.invalidate()
        ready = false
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
