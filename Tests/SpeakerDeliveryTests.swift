import AVFoundation

@main
enum SpeakerDeliveryTests {
    static func main() {
        func converted(_ samples: [Float], channels: Int, planar: Bool) -> [Float] {
            let buffers = AudioBufferList.allocate(maximumBuffers: planar ? channels : 1)
            defer { free(buffers.unsafeMutablePointer) }
            var values = samples
            return values.withUnsafeMutableBytes { raw in
                let n = planar ? channels : 1
                buffers.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(n)
                for i in 0..<n {
                    buffers[i] = AudioBuffer(mNumberChannels: UInt32(channels/n),
                        mDataByteSize: UInt32(raw.count/n), mData: raw.baseAddress! + i * (raw.count/n))
                }
                return SpeakerPCM.stereo(buffers, channels: channels)!.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
        }
        let stereo: [Float] = [0.25,-0.5,0.75,-1]
        let silent = [Float](repeating: 0, count: 12)
        precondition(converted(stereo, channels: 2, planar: false) == stereo)
        precondition(converted([0.25,0.75,-0.5,-1]+silent, channels: 8, planar: true) == stereo)
        precondition(converted([0.25,-0.5,0,0,0,0,0,0,0.75,-1,0,0,0,0,0,0], channels: 8, planar: false) == stereo)
        precondition(converted([Float](repeating: 1, count: 8), channels: 8, planar: true) == [1,1])
        let center = converted([0,0,1,0,0,0,0,0], channels: 8, planar: false)
        precondition(center[0] == center[1] && center[0] > 0.7)
        print("PASS packed and planar stereo unity, surround peak and centre")
        precondition(SpeakerGain.percent(mode: .both, trim: 0.34, host: 0) == 0)
        precondition(SpeakerGain.percent(mode: .both, trim: 0.34, host: 0.5) == 17)
        precondition(SpeakerGain.percent(mode: .both, trim: 0.34, host: 1) == 34)
        precondition(SpeakerGain.percent(mode: .remote, trim: 0.34, host: 0) == 34)
        precondition(SpeakerGain.percent(mode: .both, trim: 0, host: 1) == 0)
        print("PASS host mute, relative level and independent remote mode")
        let sender = SpeakerSender(receiver: nil)
        var pending = Data()
        sender.send = { pending = $0 }
        sender.start()
        for _ in 0..<4 {
            precondition(pending.first == SpeakerPacket.ping)
            let clock = AVAudioTime.seconds(forHostTime: mach_absolute_time())
            sender.reply(Data([SpeakerPacket.pong]) + pending.dropFirst() + SpeakerPacket.number(clock))
        }
        sender.forward(Data(repeating: 3, count: 512), target: AVAudioTime.seconds(forHostTime: mach_absolute_time()) + 1, gain: 19)
        precondition(pending.first == SpeakerPacket.pcm && pending[1] == 19 && pending.count == 522)
        sender.stop()
        sender.forward(Data([1]), target: AVAudioTime.seconds(forHostTime: mach_absolute_time()) + 1, gain: 100)
        precondition(pending == Data([SpeakerPacket.stop]))
        print("PASS clock handshake, remote delivery and stop")
        let delivery = SpeakerDelivery()
        let done = DispatchSemaphore(value: 0)
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let rejected: (Data, Double) -> Void = { _, _ in fatalError("Unexpected local audio") }
        let block = Data(repeating: 1, count: 4096)
        let muted = SpeakerPacket.audio(block, time: now, gain: 0)
        precondition(muted.count == block.count + 10 && muted[1] == 0)
        precondition(muted.dropFirst(10).allSatisfy { $0 == 0 })
        precondition(SpeakerPacket.read(muted, 2) == now)
        let restored = SpeakerPacket.audio(block, time: now + 1, gain: 17)
        precondition(restored[1] == 17 && restored.dropFirst(10) == block)
        print("PASS silence payload, timestamp and restored PCM")
        delivery.submit(block, target: now + 1, play: rejected)
        delivery.enable(true)
        delivery.submit(block, target: now - 1, play: rejected)
        delivery.enable(false)
        delivery.submit(block, target: now + 1, play: rejected)
        delivery.enable(true)
        delivery.submit(block, target: now + 1) { pcm, time in
            precondition(pcm == block && time == now + 1)
            done.signal()
        }
        // A blocked UI thread must not block the local speaker.
        precondition(done.wait(timeout: .now() + 1) == .success)
        print("PASS local audio isolation, expiry, disable and resume")
    }
}
