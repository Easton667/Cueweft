import CoreMedia
import Foundation
import Speech

/// 每种语言先独立处理系统修订，再根据音频时间合并竞争结果。所有出口共用同一个已提交位置。
struct SpeechResultTimeline {
    typealias Fragment = SpeechPreviewBuffer.Fragment
    struct Update {
        var committed: [Fragment] = []
        var preview = ""
        var deadline: ContinuousClock.Instant?
    }

    private struct Candidate {
        let fragment: Fragment
        let secondary: Bool
        let readyAt: ContinuousClock.Instant?
        var start: CMTime { fragment.range.start }
        var end: CMTime { fragment.range.end }
        var timed: Bool { start.isNumeric && end.isNumeric && end > start }

        func part(from lower: CMTime, to upper: CMTime) -> Candidate? {
            guard upper > lower else { return nil }
            let range = CMTimeRange(start: lower, end: upper)
            guard let piece = fragment.clipped(to: range, replacing: nil) else { return nil }
            return Candidate(fragment: piece, secondary: secondary, readyAt: readyAt)
        }

        /// 另一轨可能把两句话合成一段。只在有完整词界时沿时间切开，保留所有标点。
        func split(at cut: CMTime) -> (Candidate, Candidate)? {
            guard timed, cut.seconds - start.seconds > 0.22, end.seconds - cut.seconds > 0.22 else { return nil }
            let text = fragment.transcription
            var before = false
            for run in text.runs {
                guard let interval = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self],
                      interval.start.isNumeric, interval.end.isNumeric,
                      text[run.range].characters.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
                if (interval.start.seconds + interval.end.seconds) / 2 < cut.seconds {
                    before = true
                    continue
                }
                guard before else { return nil }
                let boundary = run.range.lowerBound
                func piece(_ part: AttributedSubstring, _ from: CMTime, _ to: CMTime) -> Candidate {
                    let value = String(part.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let fragment = Fragment(transcription: AttributedString(part),
                                            range: CMTimeRange(start: from, end: to), text: value)
                    return Candidate(fragment: fragment, secondary: secondary, readyAt: readyAt)
                }
                return (piece(text[text.startIndex..<boundary], start, cut),
                        piece(text[boundary..<text.endIndex], cut, end))
            }
            return nil
        }

        func remaining(after time: CMTime) -> Candidate? {
            guard timed, start < time else { return self }
            guard end > time else { return nil }
            if let tail = part(from: time, to: end) { return tail }
            // 不让分句端点的微小偏差重新发布另一种语言的整句话。
            guard time.seconds - start.seconds < 0.08, end.seconds - time.seconds > 0.20 else { return nil }
            let tail = Fragment(transcription: fragment.transcription,
                                range: CMTimeRange(start: time, end: end), text: fragment.text)
            return Candidate(fragment: tail, secondary: secondary, readyAt: readyAt)
        }
    }

    private(set) var primary = SpeechPreviewBuffer()
    private(set) var secondary = SpeechPreviewBuffer()
    private var hasUsedSecondary = false
    var bilingual = false {
        didSet { if bilingual { hasUsedSecondary = true } }
    }
    private var pending: [Candidate] = []
    private var through = CMTime.zero
    private var lastChoice: (start: Double, chinese: Bool)?

    mutating func accept(_ text: AttributedString, range: CMTimeRange, boundary: CMTime, final: Bool,
                         secondary isChinese: Bool, now: ContinuousClock.Instant = ContinuousClock().now) -> Update {
        let ready: [Fragment]
        if isChinese {
            guard bilingual else { return resolve(now: now) }
            ready = secondary.apply(text, range: range, finalizedTo: boundary, isFinal: final)
        } else {
            ready = primary.apply(text, range: range, finalizedTo: boundary, isFinal: final)
        }
        // 非双语会话沿用原有的直接发布路径，不创建另一套候选列表。
        if !hasUsedSecondary && !bilingual {
            through = max(through, ready.map(\.range.end).filter(\.isNumeric).max() ?? through)
            return Update(committed: ready, preview: CaptionText.join(primary.fragments.map(\.text)))
        }
        pending.append(contentsOf: ready.map { Candidate(fragment: $0, secondary: isChinese, readyAt: now) })
        return resolve(now: now)
    }

    mutating func disableSecondary() -> Update {
        bilingual = false
        secondary = SpeechPreviewBuffer()
        lastChoice = nil
        return resolve()
    }

    mutating func discardPreview() {
        for candidate in candidates() where candidate.timed { through = max(through, candidate.end) }
        primary.discardPreview()
        secondary.discardPreview()
        pending.removeAll()
        lastChoice = nil
    }

    private func candidates() -> [Candidate] {
        var all = pending
        all += primary.fragments.map { Candidate(fragment: $0, secondary: false, readyAt: nil) }
        if bilingual {
            all += secondary.fragments.map { Candidate(fragment: $0, secondary: true, readyAt: nil) }
        }
        return all.compactMap { $0.remaining(after: through) }
    }

    mutating func resolve(now: ContinuousClock.Instant = ContinuousClock().now, flush: Bool = false) -> Update {
        if !bilingual && !pending.contains(where: \.secondary) {
            let items = candidates()
            let ready = items.filter { flush || $0.readyAt != nil }
            through = max(through, ready.filter(\.timed).map(\.end).max() ?? through)
            pending.removeAll(keepingCapacity: true)
            let preview = flush ? "" : CaptionText.join(items.filter { $0.readyAt == nil }.map { $0.fragment.text })
            return Update(committed: ready.map(\.fragment), preview: preview)
        }
        var result = Update()
        var preview: [String] = []
        var waiting = false
        var outstanding: [Candidate] = []
        let all = candidates()
        let groups = Self.groups(Self.align(all))
        // 某一路偶尔只给出草稿就停更。另一轨已经推进到下一句时，不能让旧草稿一直挡住后文。
        let latestFinal = all.filter { $0.timed && $0.readyAt != nil }.max { $0.start < $1.start }
        for group in groups {
            let english = group.filter { !$0.secondary }
            let chinese = group.filter(\.secondary)
            let start = group[0].start.seconds
            let previous = lastChoice.flatMap { abs($0.start - start) < 0.15 ? $0.chinese : nil }
            let preferChinese = Self.preferChinese(english: english, chinese: chinese, previous: previous)
            let selected = preferChinese ? chinese : english
            let finals = group.filter { $0.readyAt != nil }
            let hasBoth = !english.isEmpty && !chinese.isEmpty
            var canCommit = flush || (!finals.isEmpty && (!bilingual || (hasBoth && finals.count == group.count)))
            if !waiting && !canCommit {
                let advanced = latestFinal.flatMap { later in
                    group.allSatisfy { $0.timed && $0.end <= later.start } ? later.readyAt : nil
                }
                if let first = finals.compactMap(\.readyAt).min() ?? advanced {
                    // 选中的一轨尚未定稿时多给一点时间，超时后仍按置信度选择，避免被先结束的误识别覆盖。
                    let needsFinal = selected.contains { $0.readyAt == nil }
                    let due = first.advanced(by: .milliseconds(needsFinal ? 750 : 260))
                    if now >= due {
                        canCommit = true
                    } else {
                        result.deadline = due
                    }
                }
            }
            if !waiting && canCommit {
                let commit = selected.compactMap { $0.remaining(after: through) }
                result.committed += commit.map(\.fragment)
                let end = commit.filter(\.timed).map(\.end).max() ?? through
                through = max(through, end)
                if hasBoth && (finals.count == group.count || flush) {
                    through = max(through, group.filter(\.timed).map(\.end).max() ?? through)
                }
                lastChoice = nil
            } else {
                if !waiting { lastChoice = (start, preferChinese) }
                waiting = true
                preview += selected.map { $0.fragment.text }
                outstanding += finals
            }
        }
        pending = outstanding
        result.preview = CaptionText.join(preview)
        return result
    }

    private static func align(_ candidates: [Candidate]) -> [Candidate] {
        guard candidates.contains(where: \.secondary), candidates.contains(where: { !$0.secondary }) else {
            return candidates
        }
        // 较短的那一轨可能只识别出长句的后半段，同时对齐起点和终点。
        func boundaries(secondary: Bool) -> [CMTime] {
            candidates.filter { $0.secondary == secondary && $0.timed && $0.readyAt != nil }
                .flatMap { [$0.start, $0.end] }.sorted()
        }
        let primaryCuts = boundaries(secondary: false)
        let secondaryCuts = boundaries(secondary: true)
        var result: [Candidate] = []
        for candidate in candidates {
            var remainder = candidate
            let cuts = candidate.secondary ? primaryCuts : secondaryCuts
            for cut in cuts where cut > remainder.start && cut < remainder.end {
                guard let (left, right) = remainder.split(at: cut) else { continue }
                result.append(left)
                remainder = right
            }
            result.append(remainder)
        }
        return result
    }

    private static func groups(_ candidates: [Candidate]) -> [[Candidate]] {
        let ordered = candidates.sorted { a, b in
            if a.timed != b.timed { return a.timed }
            if !a.timed || a.start == b.start { return !a.secondary && b.secondary }
            return a.start < b.start
        }
        var groups: [[Candidate]] = []
        for item in ordered {
            if let last = groups.last, last.contains(where: { overlaps($0, item) }) {
                groups[groups.count - 1].append(item)
            } else {
                groups.append([item])
            }
        }
        return groups
    }

    private static func overlaps(_ a: Candidate, _ b: Candidate) -> Bool {
        guard a.secondary != b.secondary else { return false }
        guard a.timed && b.timed else { return !a.timed && !b.timed }
        let intersection = min(a.end, b.end).seconds - max(a.start, b.start).seconds
        let shorter = min(a.fragment.range.duration.seconds, b.fragment.range.duration.seconds)
        return intersection >= min(0.14, shorter * 0.35)
    }

    private static func preferChinese(english: [Candidate], chinese: [Candidate], previous: Bool?) -> Bool {
        guard !chinese.isEmpty else { return false }
        guard !english.isEmpty else { return true }
        guard chinese.contains(where: { CaptionLanguagePolicy.containsHan($0.fragment.text) }) else { return false }
        let primary = confidence(english)
        let secondary = confidence(chinese)
        // 预览时小幅波动不切换；两边均已定稿时按最终证据判断。
        let settled = (english + chinese).allSatisfy { $0.readyAt != nil }
        let margin = settled ? 0.02 : (previous == true ? -0.07 : 0.07)
        return secondary - primary > margin
    }

    private static func confidence(_ items: [Candidate]) -> Double {
        var score = 0.0
        var weight = 0
        for item in items {
            let text = item.fragment.transcription
            for run in text.runs {
                guard let confidence = run[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self] else { continue }
                let count = text[run.range].characters.filter { $0.isLetter || $0.isNumber }.count
                guard count > 0, Double(confidence).isFinite else { continue }
                score += Double(confidence) * Double(count)
                weight += count
            }
        }
        return weight == 0 ? 0.35 : score / Double(weight)
    }
}
