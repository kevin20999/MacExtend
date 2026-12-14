import AVFoundation

@main
enum SpeakerDeliveryTests {
    static func main() {
        precondition(SpeakerGain.percent(mode: .both, trim: 0.34, host: 0) == 0)
        precondition(SpeakerGain.percent(mode: .both, trim: 0.34, host: 0.5) == 17)
        precondition(SpeakerGain.percent(mode: .both, trim: 0.34, host: 1) == 34)
        precondition(SpeakerGain.percent(mode: .remote, trim: 0.34, host: 0) == 34)
        precondition(SpeakerGain.percent(mode: .both, trim: 0, host: 1) == 0)
        print("PASS host mute, relative level and independent remote mode")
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
