import AVFoundation
import Accelerate

// All probe slots share the host-time playback timeline. The receiver's
// existing clock mapping and each speaker's current trim are applied afterwards.
struct SpeakerProbe {
    let ids: [String]
    let start: Double
    let interval = 0.38
    var duration: Double { Double(ids.count * 3) * interval }

    static func chirp(rate: Double) -> [Float] {
        (0..<Int(rate * 0.035)).map { i in
            let t = Double(i) / rate
            let envelope = 0.045 * sin(Double.pi * t / 0.035)
            return Float(envelope * sin(2 * Double.pi * t * (900 + 85000 * t)))
        }
    }
    private static let tone = chirp(rate: 48000)

    func block(id: String, time: Double, bytes: Int) -> Data {
        var data = Data(count: bytes)
        guard let index = ids.firstIndex(of: id) else { return data }
        for slot in stride(from: index, to: ids.count * 3, by: ids.count) {
            let offset = Int(((start + Double(slot) * interval - time) * 48000).rounded())
            let first = max(0, offset), last = min(bytes / 8, offset + Self.tone.count)
            guard first < last else { continue }
            data.withUnsafeMutableBytes { raw in
                let stereo = raw.bindMemory(to: Float.self)
                for frame in first..<last {
                    stereo[frame * 2] = Self.tone[frame - offset]
                    stereo[frame * 2 + 1] = stereo[frame * 2]
                }
            }
        }
        return data
    }

    func corrections(samples: [Float], first: Double, rate: Double) -> [Double]? {
        guard ids.count >= 2, rate >= 16000, rate <= 192000, first.isFinite else { return nil }
        let tone = Self.chirp(rate: rate)
        var arrivals = [[Double]](repeating: [], count: ids.count)
        for slot in 0..<(ids.count * 3) {
            let expected = (start + Double(slot) * interval - first) * rate
            let origin = Int(expected) - Int(0.05 * rate)
            let length = Int(0.20 * rate)
            guard origin >= 0, origin + length + tone.count <= samples.count else { return nil }
            var response = [Float](repeating: 0, count: length)
            samples.withUnsafeBufferPointer { buffer in
                vDSP_conv(buffer.baseAddress! + origin, 1, tone, 1, &response, 1,
                          vDSP_Length(length), vDSP_Length(tone.count))
            }
            guard let peak = response.indices.max(by: { abs(response[$0]) < abs(response[$1]) }) else { return nil }
            let rms = sqrt(response.reduce(Float(0)) { $0 + $1 * $1 } / Float(length))
            guard abs(response[peak]) > max(0.00001, 7 * rms) else { return nil }
            arrivals[slot % ids.count].append((Double(origin + peak) - expected) * 1000 / rate)
        }
        let times = arrivals.map { $0.sorted()[1] }
        guard zip(arrivals,times).allSatisfy({ group, middle in
            group.filter { abs($0 - middle) < 1.5 }.count >= 2
        }) else { return nil }
        let offsets = times.map { times[0] - $0 }
        return offsets.allSatisfy { abs($0) <= 25 } ? offsets : nil
    }
}

final class CalibrationInput {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples = [Float]()
    private var first: Double = 0
    private var rate: Double = 0
    private var installed = false

    func begin() throws {
        let mic = engine.inputNode
        let format = mic.outputFormat(forBus: 0)
        rate = format.sampleRate
        guard (16000...192000).contains(rate), format.channelCount > 0 else {
            throw ConnectionProblem("没有可用的麦克风。")
        }
        let capacity = Int(rate * 8)
        samples.reserveCapacity(capacity)
        mic.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, stamp in
            guard let self, stamp.isHostTimeValid, let channel = buffer.floatChannelData?[0] else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.samples.isEmpty { self.first = AVAudioTime.seconds(forHostTime: stamp.hostTime) }
            let length = min(Int(buffer.frameLength), capacity - self.samples.count)
            self.samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: length))
        }
        installed = true
        try engine.start()
    }

    func stop() {
        if installed {
            installed = false
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    func finish(_ probe: SpeakerProbe) -> [Double]? {
        stop()
        lock.lock()
        let data = samples, time = first
        samples = []
        lock.unlock()
        return probe.corrections(samples: data, first: time, rate: rate)
    }
    deinit { stop() }
}
