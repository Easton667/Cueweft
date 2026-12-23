import SwiftUI

/// 每批新文字有独立的出现时间，已经显示的前缀保持清晰。
struct LiveCaptionReveal {
    struct Batch {
        let range: Range<Int>
        let start: ContinuousClock.Instant
    }

    static let fadeDuration = Duration.milliseconds(240)
    private static let staggerDuration = Duration.milliseconds(130)
    static let maximumDuration = fadeDuration + staggerDuration
    private(set) var text = ""
    private(set) var batches: [Batch] = []

    init(
        visibleText: String = "",
        startedAt: ContinuousClock.Instant? = nil,
        now: ContinuousClock.Instant = ContinuousClock().now
    ) {
        guard let startedAt, startedAt.duration(to: now) < Self.maximumDuration else {
            text = visibleText
            return
        }
        update(visibleText, at: startedAt)
        if let deadline, deadline <= now { finish() }
    }

    var deadline: ContinuousClock.Instant? {
        batches.last?.start.advanced(by: Self.fadeDuration)
    }

    mutating func showImmediately(_ value: String) {
        text = value
        finish()
    }

    mutating func finish() {
        batches.removeAll()
    }

    /// 逐词布局只为仍在显现的文字创建绘制任务，已完成的词保持静态。
    func portion(_ word: String, startingAt offset: Int) -> LiveCaptionReveal? {
        guard !batches.isEmpty else { return nil }
        let span = offset..<(offset + word.count)
        var local = LiveCaptionReveal(visibleText: word)
        for batch in batches where span.overlaps(batch.range) {
            let start = max(span.lowerBound, batch.range.lowerBound) - offset
            let end = min(span.upperBound, batch.range.upperBound) - offset
            local.batches.append(Batch(range: start..<end, start: batch.start))
        }
        return local.batches.isEmpty ? nil : local
    }

    mutating func update(_ value: String, at now: ContinuousClock.Instant) {
        guard value != text else { return }
        let common = zip(text, value).prefix { $0.0 == $0.1 }.count
        let unchangedEnd = zip(text.dropFirst(common).reversed(), value.dropFirst(common).reversed())
            .prefix { $0.0 == $0.1 }.count
        text = value
        // 校正旧文字时只渐显改动区域，前后未变的文字保持原状。
        batches = batches.compactMap { batch in
            guard batch.range.lowerBound < common,
                  batch.start.advanced(by: Self.fadeDuration) > now else { return nil }
            let range = batch.range.lowerBound..<min(batch.range.upperBound, common)
            return Batch(range: range, start: batch.start)
        }

        let end = value.count - unchangedEnd
        let appended = end - common
        guard appended > 0 else { return }
        // 突发的批量识别最多分六组，避免长句长期积压。
        let batchSize = max(1, (appended + 5) / 6)
        let batchCount = (appended + batchSize - 1) / batchSize
        let start = max(now, batches.last?.start ?? now)
        let budget = max(.zero, start.duration(to: now.advanced(by: Self.staggerDuration)))
        let spacing = min(.milliseconds(26), budget / max(1, batchCount - 1))
        for (index, lower) in stride(from: common, to: end, by: batchSize).enumerated() {
            batches.append(Batch(
                range: lower..<min(lower + batchSize, end),
                start: start.advanced(by: spacing * index)
            ))
        }
    }
}

extension View {
    /// 由稳定的行或页面驱动，滚回已有字幕时直接显示完整内容。
    func driveCaptionReveal(
        _ reveal: Binding<LiveCaptionReveal>, text: String, reduceMotion: Bool,
        startedAt: ContinuousClock.Instant? = nil, animateEdits: Bool = true
    ) -> some View {
        let deadline = reveal.wrappedValue.deadline
        return self
            .onAppear {
                // 首帧已有译文时沿用回填进度，避免先显示完整译文再开始渐显。
                if reduceMotion {
                    reveal.wrappedValue.showImmediately(text)
                } else if reveal.wrappedValue.text != text {
                    reveal.wrappedValue = LiveCaptionReveal(visibleText: text, startedAt: startedAt)
                }
            }
            .onChange(of: text) { _, value in
                if reduceMotion || !animateEdits {
                    reveal.wrappedValue.showImmediately(value)
                } else {
                    reveal.wrappedValue.update(value, at: startedAt ?? ContinuousClock().now)
                }
            }
            .onChange(of: reduceMotion) { _, enabled in
                if enabled { reveal.wrappedValue.showImmediately(text) }
            }
            .task(id: deadline) {
                guard let deadline else { return }
                let remaining = ContinuousClock().now.duration(to: deadline)
                if remaining > .zero { try? await Task.sleep(for: remaining) }
                guard !Task.isCancelled, reveal.wrappedValue.deadline == deadline else { return }
                reveal.wrappedValue.finish()
            }
            .onDisappear { reveal.wrappedValue.finish() }
    }
}

struct LiveCaptionText: View {
    let text: String
    let reveal: LiveCaptionReveal
    var startedAt: ContinuousClock.Instant? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let frame = currentFrame
        // 同一棵视图完成占位、渐显和静态显示，不在动画结束时替换整段 Text。
        let paused = frame.batches.isEmpty
        let styled = paused ? Text(verbatim: frame.text.isEmpty ? " " : frame.text) : styledText(for: frame)
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused)) { _ in
            styled.textRenderer(CaptionTailRenderer(now: ContinuousClock().now))
        }
        .contentTransition(.identity)
        .transition(.identity)
    }

    /// 数据到达的同一帧就按新文本排版，避免先画旧预览，再被 onChange 纠正高度。
    private var currentFrame: LiveCaptionReveal {
        if reduceMotion { return LiveCaptionReveal(visibleText: text) }
        var frame = reveal
        frame.update(text, at: startedAt ?? ContinuousClock().now)
        return frame
    }

    private func styledText(for reveal: LiveCaptionReveal) -> Text {
        let characters = Array(reveal.text)
        var result = Text(verbatim: "")
        var cursor = 0
        for batch in reveal.batches {
            if cursor < batch.range.lowerBound {
                let clear = Text(verbatim: String(characters[cursor..<batch.range.lowerBound]))
                result = Text("\(result)\(clear)")
            }
            let tail = Text(verbatim: String(characters[batch.range]))
                .customAttribute(CaptionRevealStart(time: batch.start))
            result = Text("\(result)\(tail)")
            cursor = batch.range.upperBound
        }
        let rest = Text(verbatim: String(characters[cursor...]))
        return Text("\(result)\(rest)")
    }
}

private struct CaptionRevealStart: TextAttribute {
    let time: ContinuousClock.Instant
}

private struct CaptionTailRenderer: TextRenderer {
    let now: ContinuousClock.Instant

    var displayPadding: EdgeInsets {
        EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            for run in line {
                draw(run, in: context)
            }
        }
    }

    private func draw(_ run: Text.Layout.Run, in context: GraphicsContext) {
        guard let attribute = run[CaptionRevealStart.self] else {
            context.draw(run)
            return
        }

        let elapsed = attribute.time.duration(to: now)
        guard elapsed > .zero else { return }
        if elapsed >= LiveCaptionReveal.fadeDuration {
            context.draw(run)
            return
        }

        let linear = elapsed / LiveCaptionReveal.fadeDuration
        let eased = linear * linear * (3 - 2 * linear)
        var tail = context
        tail.opacity *= eased
        tail.addFilter(.blur(radius: CGFloat(2.6 * (1 - eased))))
        tail.draw(run)
    }
}
