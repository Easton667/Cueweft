/// 两条 ReplayKit 音轨共享一条 44.1 kHz 时间线。只在广播串行队列上使用。
struct BroadcastAudioTimeline {
    enum Track { case app, microphone }

    private var appEnd: Int64?
    private var micEnd: Int64?
    private var sentThrough: Int64?
    private var begin: Int64?
    private var pending: [Int16] = []
    private static let lookahead: Int64 = 2_205  // 50 ms
    private static let maxGap: Int64 = 11_025   // 大于 250 ms 的断流不补长段静音

    var hasPending: Bool { !pending.isEmpty }

    mutating func push(_ samples: UnsafeBufferPointer<Int16>, at timestamp: Int64?, track: Track) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        let trackEnd = track == .app ? appEnd : micEnd
        // 无有效时间戳时沿用各自的采样进度。时间戳异常不能导致数组按绝对时间扩容。
        let stamp = timestamp.flatMap { (-Int64.max / 4...Int64.max / 4).contains($0) ? $0 : nil }
        let raw = stamp ?? max(trackEnd ?? begin ?? 0, sentThrough ?? Int64.min)
        let end = raw + Int64(samples.count)
        let start = max(raw, trackEnd ?? raw, sentThrough ?? raw)
        guard start < end else { return [] }

        var output: [Int16] = []
        if let begin {
            let tail = begin + Int64(pending.count)
            if start > tail + Self.maxGap {
                output = finish()
            } else if start < begin - Self.maxGap {
                return []
            }
        }
        if track == .app { appEnd = end } else { micEnd = end }
        let offset = prepare(start: start, end: end)
        let skip = Int(start - raw)
        for index in skip..<samples.count {
            let target = offset + index - skip
            let sample = samples[index]
            let existing = pending[target]
            if sample != 0, sample != existing {
                pending[target] = Int16(clamping: Int32(existing) + Int32(sample))
            }
        }

        // 两路都收到时立即送出。只有一路时等待另一轨最多约一个短音频块。
        let both = min(appEnd ?? Int64.min, micEnd ?? Int64.min)
        let latest = max(appEnd ?? end, micEnd ?? end)
        let cutoff = max(both, latest - max(Self.lookahead, Int64(samples.count)))
        output.append(contentsOf: drain(through: cutoff))
        return output
    }

    private mutating func prepare(start: Int64, end: Int64) -> Int {
        let origin = begin ?? start
        if start < origin {
            pending.insert(contentsOf: repeatElement(0, count: Int(origin - start)), at: 0)
        }
        let base = min(origin, start)
        begin = base
        let missing = Int(end - base) - pending.count
        if missing > 0 { pending.append(contentsOf: repeatElement(0, count: missing)) }
        return Int(start - base)
    }

    private mutating func drain(through limit: Int64) -> [Int16] {
        guard let begin, limit > begin else { return [] }
        let count = min(pending.count, Int(limit - begin))
        let result = Array(pending.prefix(count))
        pending.removeFirst(count)
        sentThrough = begin + Int64(count)
        self.begin = pending.isEmpty ? nil : sentThrough
        return result
    }

    mutating func finish() -> [Int16] {
        guard let begin else { return [] }
        return drain(through: begin + Int64(pending.count))
    }
}
