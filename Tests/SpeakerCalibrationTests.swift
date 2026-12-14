import Foundation

@main enum SpeakerCalibrationTests {
    static func main() {
        let probe = SpeakerProbe(ids: ["a","b","c"], start: 0.3)
        let rate = 48000.0
        var input = [Float](repeating: 0, count: 4 * 48000)
        precondition(probe.corrections(samples: input, first: 0, rate: rate) == nil)
        for (i,id) in probe.ids.enumerated() {
            for f in stride(from: 0, to: 180000, by: 512) {
                let block = probe.block(id: id, time: Double(f) / rate, bytes: 4096)
                block.withUnsafeBytes { bytes in
                    let stereo = bytes.bindMemory(to: Float.self)
                    for n in 0..<512 {
                        input[f + n + [480,768,384][i]] += stereo[2*n]
                    }
                }
            }
        }
        let result = probe.corrections(samples: input, first: 0, rate: rate)!
        for (a,b) in zip(result,[0.0,-6.0,2.0]) { precondition(abs(a-b) < 0.05) }
        print("PASS three synthetic outputs, silence rejection, corrections", result)
    }
}
