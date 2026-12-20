// swiftc Broadcast/BroadcastAudioTimeline.swift Tests/BroadcastAudioRegression.swift -o /tmp/audio && /tmp/audio
@main
struct BroadcastAudioRegression {
    private struct Stream {
        var timeline = BroadcastAudioTimeline()
        var output: [Int16] = []

        mutating func push(_ track: BroadcastAudioTimeline.Track, _ start: Int64?, _ samples: [Int16]) {
            let block = samples.withUnsafeBufferPointer { timeline.push($0, at: start, track: track) }
            output += block
        }

        mutating func finish() -> [Int16] {
            output += timeline.finish()
            precondition(timeline.finish().isEmpty)
            return output
        }
    }

    static func main() {
        silentTrack()
        overlappingTracks()
        lateAndRepeatedPackets()
        missingTimestamps()
        discontinuities()
        staggeredPacketSizes()
        print("共享音频回归检查通过")
    }

    private static func silentTrack() {
        for first in [true, false] {
            var stream = Stream()
            let speech = [Int16](repeating: 127, count: 1024)
            let silent = [Int16](repeating: 0, count: 1024)
            for index in 0..<100 {
                let position = Int64(index * speech.count)
                if first { stream.push(.microphone, position, silent) }
                stream.push(.app, position, speech)
                if !first { stream.push(.microphone, position, silent) }
            }
            precondition(stream.finish() == [Int16](repeating: 127, count: 102400))
        }
    }

    private static func overlappingTracks() {
        var stream = Stream()
        stream.push(.app, 120, [100, 0, 31000, -31000, 400])
        stream.push(.microphone, 121, [150, 5000, -5000, 400, 600])
        precondition(stream.finish() == [100, 150, 32767, -32768, 400, 600])
    }

    private static func lateAndRepeatedPackets() {
        var stream = Stream()
        stream.push(.app, 0, [100, 200, 300])
        stream.push(.app, 0, [100, 200, 300])
        stream.push(.app, 2, [300, 400])
        stream.push(.microphone, 0, [0, 0, 0, 0])
        stream.push(.microphone, 0, [0, 0, 0, 0])
        stream.push(.app, 4, [100, 200, 300])
        precondition(stream.finish() == [100, 200, 300, 400, 100, 200, 300])
    }

    private static func missingTimestamps() {
        var stream = Stream()
        stream.push(.microphone, nil, [3, 2])
        stream.push(.app, nil, [0, 0])
        stream.push(.microphone, nil, [1, 0])
        precondition(stream.finish() == [3, 2, 1, 0])
    }

    private static func discontinuities() {
        var stream = Stream()
        stream.push(.app, 0, [1, 2])
        stream.push(.app, 1_000_000_000, [3, 4])
        stream.push(.microphone, 0, [7, 8])
        precondition(stream.finish() == [1, 2, 3, 4])
    }

    private static func staggeredPacketSizes() {
        var stream = Stream()
        var left = 0
        var right = 0
        let total = 44100 * 5
        while left < total || right < total {
            if left <= right {
                let count = min(1024, total - left)
                stream.push(.app, Int64(left), [Int16](repeating: 30, count: count))
                left += count
            } else {
                let count = min(441, total - right)
                stream.push(.microphone, Int64(right), [Int16](repeating: 20, count: count))
                right += count
            }
        }
        precondition(stream.finish() == [Int16](repeating: 50, count: total))
    }
}
