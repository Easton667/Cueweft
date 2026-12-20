import SwiftUI

/// 只在进度卡片进出时播放弹簧动画，分段进度变化不影响会话的滚动位置。
struct SummaryProgressBanner: View {
    let progress: TranscriptSummaryProgress?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            if let progress {
                card(for: progress)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(transition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .animation(motion, value: progress != nil)
    }

    private var motion: Animation {
        if reduceMotion { return .easeInOut(duration: 0.15) }
        return progress == nil
            ? .easeInOut(duration: 0.22)
            : .spring(duration: 0.55, bounce: 0.22)
    }

    private var transition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .move(edge: .top)
                .combined(with: .scale(scale: 0.93, anchor: .top))
                .combined(with: .opacity),
            removal: .offset(y: -14).combined(with: .opacity)
        )
    }

    private func card(for progress: TranscriptSummaryProgress) -> some View {
        HStack(spacing: 11) {
            SummaryActivityIcon()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("正在 AI 总结中…")
                    .font(.subheadline.weight(.semibold))
                if let detail = detail(for: progress) {
                    Text(detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(.easeInOut(duration: 0.18), value: detail)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 12)
        .padding(.trailing, 18)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.07), radius: 10, y: 4)
        .accessibilityElement(children: .combine)
    }

    private func detail(for progress: TranscriptSummaryProgress) -> String? {
        switch progress {
        case .summarizing: return nil
        case let .organizing(current, total): return "整理字幕 \(current)/\(total)"
        case let .merging(current, total): return "合并分组 \(current)/\(total)"
        case .finishing: return "正在合并完整摘要"
        }
    }
}

private struct SummaryActivityIcon: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false

    var body: some View {
        ZStack {
            Circle().stroke(Color.accentColor.opacity(0.14), lineWidth: 2)
            if !reduceMotion {
                Circle()
                    .trim(from: 0, to: 0.32)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .animation(
                        .timingCurve(0.42, 0.16, 0.58, 0.84, duration: 1.45)
                            .repeatForever(autoreverses: false),
                        value: spinning
                    )
                    .onAppear { spinning = true }
                    .onDisappear { spinning = false }
            }
            Image(systemName: "sparkles")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
        }
        .frame(width: 32, height: 32)
    }
}
