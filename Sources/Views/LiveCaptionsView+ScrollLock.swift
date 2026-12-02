import SwiftUI
import UIKit

enum CaptionScrollLock: Equatable {
    case off
    case fixed
    case timed(ContinuousClock.Instant)
}

struct ScrollLockAdjustment {
    let startingSeconds: Int
    let startedAt = ContinuousClock().now
    var previewSeconds: Int

    init(startingSeconds: Int) {
        self.startingSeconds = startingSeconds
        previewSeconds = startingSeconds
    }

    func seconds(for translation: CGFloat) -> Int {
        guard abs(translation) > 4 else { return startingSeconds }
        let change = Int((translation / 3).rounded())
        return min(30, max(0, startingSeconds - change))
    }

    func committedSeconds(for translation: CGFloat, now: ContinuousClock.Instant) -> Int {
        if abs(translation) <= 4, startedAt.duration(to: now) < .milliseconds(250) {
            return 0
        }
        return seconds(for: translation)
    }
}

extension LiveCaptionsView {
    var canFollowLatestCaption: Bool {
        scrollLock == .off && !isTranscriptUserScrolling
            && !isScrollLockHandleVisible && lockTimeAdjustment == nil
    }

    func updateScrollLockVisibility(for phase: ScrollPhase) {
        guard viewModel.state == .listening else { return }
        switch phase {
        case .tracking:
            isTranscriptUserScrolling = true
        case .interacting, .decelerating:
            isTranscriptUserScrolling = true
            scrollLockHideTask?.cancel()
            scrollLockHideTask = nil
            withAnimation(.easeOut(duration: 0.16)) {
                isScrollLockHandleVisible = true
            }
        case .idle, .animating:
            isTranscriptUserScrolling = false
            scheduleScrollLockHandleHide()
        @unknown default:
            isTranscriptUserScrolling = false
            scheduleScrollLockHandleHide()
        }
    }

    func unlockWhenUserReachesBottom(from previousDistance: CGFloat, to distance: CGFloat) {
        guard scrollLock != .off, isTranscriptUserScrolling, lockTimeAdjustment == nil,
              previousDistance >= 16, distance < 16 else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            scrollLock = .off
        }
    }

    func resetScrollLockPresentation() {
        isTranscriptUserScrolling = false
        hideScrollLockHandle()
        lockTimeAdjustment = nil
    }

    func resetScrollLock() {
        resetScrollLockPresentation()
        scrollLock = .off
    }

    func finishScrollLockAtDeadline(_ proxy: ScrollViewProxy) async {
        guard case let .timed(deadline) = scrollLock else { return }
        let remaining = ContinuousClock().now.duration(to: deadline)
        if remaining > .zero { try? await Task.sleep(for: remaining) }
        guard !Task.isCancelled, scrollLock == .timed(deadline) else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            scrollLock = .off
        }
        guard !isTranscriptUserScrolling, lockTimeAdjustment == nil else { return }
        resumeFollowingAfterLock(proxy)
    }

    func autoScrollLockControl(_ proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 4) {
            if isScrollLockHandleVisible || lockTimeAdjustment != nil {
                scrollLockWave
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
            }
            if scrollLock != .off {
                scrollLockIndicator(proxy)
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .trailing)))
            }
        }
    }

    private func scheduleScrollLockHandleHide() {
        guard isScrollLockHandleVisible, scrollLockHideTask == nil else { return }
        // 惯性滚动结束后短暂保留手柄，让手指有时间从列表移过去。
        scrollLockHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(850))
            guard !Task.isCancelled else { return }
            scrollLockHideTask = nil
            withAnimation(.easeOut(duration: 0.16)) {
                isScrollLockHandleVisible = false
            }
        }
    }

    private func hideScrollLockHandle() {
        scrollLockHideTask?.cancel()
        scrollLockHideTask = nil
        isScrollLockHandleVisible = false
    }

    private var scrollLockWave: some View {
        let isAdjusting = lockTimeAdjustment != nil
        return ScrollLockWave(isPressed: isAdjusting, isFixed: scrollLock != .off)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($isLockHandlePressed) { _, pressed, _ in
                        pressed = true
                    }
                    .onChanged { value in
                        adjustScrollLockTime(by: value.translation.height)
                    }
                    .onEnded { value in
                        guard let adjustment = lockTimeAdjustment else { return }
                        let seconds = adjustment.committedSeconds(
                            for: value.translation.height,
                            now: ContinuousClock().now
                        )
                        setScrollLock(seconds: seconds)
                    }
            )
            .onChange(of: isLockHandlePressed) { _, pressed in
                guard !pressed, let startedAt = lockTimeAdjustment?.startedAt else { return }
                Task { @MainActor in
                    // 让正常松手的提交先执行。系统打断手势只收起这次预览。
                    await Task.yield()
                    guard !isLockHandlePressed, lockTimeAdjustment?.startedAt == startedAt else { return }
                    withAnimation(.easeOut(duration: 0.16)) {
                        lockTimeAdjustment = nil
                    }
                }
            }
            .overlay(alignment: .leading) {
                if let adjustment = lockTimeAdjustment {
                    scrollLockPreview(seconds: adjustment.previewSeconds)
                        .alignmentGuide(.leading) { $0[HorizontalAlignment.trailing] + 16 }
                        .transition(.blurReplace)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("固定字幕滚动")
            .accessibilityHint("轻点可一直固定，按住上下拖动可设定时间")
            .accessibilityAction { setScrollLock(seconds: 0) }
    }

    private func adjustScrollLockTime(by translation: CGFloat) {
        guard viewModel.state == .listening else { return }
        if var adjustment = lockTimeAdjustment {
            let seconds = adjustment.seconds(for: translation)
            guard seconds != adjustment.previewSeconds else { return }
            adjustment.previewSeconds = seconds
            lockTimeAdjustment = adjustment
            UISelectionFeedbackGenerator().selectionChanged()
            return
        }

        let saved = autoScrollResumeSeconds.isFinite ? min(30, max(0, autoScrollResumeSeconds)) : 0
        var adjustment = ScrollLockAdjustment(startingSeconds: saved >= 1 ? Int(saved) : 10)
        adjustment.previewSeconds = adjustment.seconds(for: translation)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.76)) {
            lockTimeAdjustment = adjustment
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func setScrollLock(seconds: Int) {
        guard viewModel.state == .listening else { return }
        if seconds > 0 { autoScrollResumeSeconds = Double(seconds) }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.83)) {
            lockTimeAdjustment = nil
            hideScrollLockHandle()
            scrollLock = seconds > 0
                ? .timed(ContinuousClock().now.advanced(by: .seconds(seconds)))
                : .fixed
        }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
    }

    private func scrollLockPreview(seconds: Int) -> some View {
        Text(seconds == 0 ? "一直固定" : "\(seconds) 秒")
            .font(.footnote.weight(.semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
    }

    private func scrollLockIndicator(_ proxy: ScrollViewProxy) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                resetScrollLock()
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            resumeFollowingAfterLock(proxy)
        } label: {
            Group {
                switch scrollLock {
                case let .timed(deadline):
                    TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                        let parts = ContinuousClock().now.duration(to: deadline).components
                        let seconds = max(0, parts.seconds + (parts.attoseconds > 0 ? 1 : 0))
                        VStack(spacing: 2) {
                            Text("\(seconds)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .contentTransition(.numericText(countsDown: true))
                            Text("秒")
                                .font(.caption2.weight(.medium))
                        }
                        .animation(.easeInOut(duration: 0.16), value: seconds)
                        .accessibilityLabel("剩余 \(seconds) 秒，取消定时")
                    }
                case .fixed:
                    VStack(spacing: 2) {
                        Text("固")
                        Text("定")
                    }
                    .font(.caption2.weight(.medium))
                    .accessibilityLabel("取消固定")
                case .off:
                    EmptyView()
                }
            }
            .foregroundStyle(Color.accentColor)
            .frame(width: 30, height: 52)
            .background(.thinMaterial, in: Capsule())
            .frame(width: 44, height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("恢复跟随最新字幕")
    }

    private func resumeFollowingAfterLock(_ proxy: ScrollViewProxy) {
        // 等锁定状态更新完成，再用同一入口滚到底部。
        Task { @MainActor in
            await Task.yield()
            scrollToBottom(proxy, animation: .spring(response: 0.55, dampingFraction: 0.82))
        }
    }
}

/// 从中轴向两侧等距收短，横向和纵向都保持对称。
private struct ScrollLockWave: View {
    let isPressed: Bool
    let isFixed: Bool
    private static let heights: [CGFloat] = [5, 10, 18, 26, 18, 10, 5]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(Self.heights.enumerated()), id: \.offset) { _, height in
                Capsule()
                    .frame(width: 2, height: height)
            }
        }
        .foregroundStyle(isPressed || isFixed ? Color.accentColor : Color.primary.opacity(0.75))
        .frame(width: 36, height: 50)
        .background {
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay {
                    Capsule().fill(Color.accentColor.opacity(isPressed ? 0.20 : isFixed ? 0.10 : 0))
                }
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                }
        }
        .scaleEffect(isPressed ? 1.24 : 1, anchor: .trailing)
        .animation(.spring(response: 0.28, dampingFraction: 0.76), value: isPressed)
        .frame(width: 44, height: 54)
        .contentShape(Rectangle())
    }
}
