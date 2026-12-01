import SwiftUI
import UIKit

// MARK: - 实时字幕气泡、逐字吐字与分段列表

private struct TranscriptGeometry: Equatable {
    let contentHeight: CGFloat
    let distanceToBottom: CGFloat
}

extension LiveCaptionsView {

    /// 实时字幕与已确认的字幕共用卡片和说话人样式。
    private func liveBubble(
        after previousSpeaker: CaptionSpeaker?,
        hasPrevious: Bool
    ) -> some View {
        let hasCaption = !viewModel.liveDisplayText.isEmpty
        let speaker = hasCaption && settings.speakerDiarizationExperiment ? speakerDiarization.currentSpeaker : nil
        let showsTranslation = settings.realtimeTranslationEnabled
        let lineColor = CaptionSpeakerStyle.lineColor(for: speaker)
        return VStack(alignment: .leading, spacing: 6) {
            if hasCaption {
                LiveCaptionText(text: viewModel.liveDisplayText, reveal: captionReveal)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .captionAccentLine(lineColor, isVisible: !showsTranslation)
            } else {
                Text(viewModel.livePlaceholderText)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if hasCaption, showsTranslation,
               !viewModel.isRecognitionPaused,
               viewModel.state == .listening {
                Text(viewModel.pendingText.isEmpty ? "断句后生成译文" : "AI 整理分段中…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .captionAccentLine(lineColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .captionBubbleStyle()
        .captionRow(speaker: speaker, name: inferredName(for: speaker), after: previousSpeaker, hasPrevious: hasPrevious)
    }

    // MARK: 分段记录

    func segmentList(isLandscape: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                let segments = viewModel.segments
                let showsLiveBubble = !viewModel.liveDisplayText.isEmpty
                    || viewModel.state == .listening
                    || (viewModel.audioSourceMode == .systemAudio && viewModel.isWaitingForBroadcast)
                LazyVStack(spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                        let previousSpeaker = index > 0 ? transcriptSpeaker(for: segments[index - 1]) : nil
                        committedCaptionRow(segment, after: previousSpeaker, hasPrevious: index > 0)
                    }

                    if showsLiveBubble {
                        liveBubble(
                            after: segments.last.flatMap { transcriptSpeaker(for: $0) },
                            hasPrevious: !segments.isEmpty
                        )
                    }

                    Color.clear
                        .frame(height: segments.isEmpty && !showsLiveBubble ? 1 : 11)
                        .id(bottomAnchorID)
                }
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, phase in
                updateScrollLockVisibility(for: phase)
            }
            .defaultScrollAnchor(.top, for: .alignment)
            .onScrollGeometryChange(for: TranscriptGeometry.self) { geometry in
                TranscriptGeometry(
                    contentHeight: geometry.contentSize.height,
                    distanceToBottom: geometry.contentSize.height > geometry.visibleRect.height
                        ? max(0, geometry.contentSize.height - geometry.visibleRect.maxY) : 0
                )
            } action: { before, after in
                unlockWhenUserReachesBottom(from: before.distanceToBottom, to: after.distanceToBottom)
                guard before.contentHeight != after.contentHeight else { return }
                automaticFollowTask?.cancel()
                guard after.distanceToBottom > 1, canFollowLatestCaption, viewModel.state == .listening else { return }
                automaticFollowTask = Task { @MainActor in
                    await Task.yield()
                    guard !Task.isCancelled, canFollowLatestCaption, viewModel.state == .listening else { return }
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { proxy.scrollTo(bottomAnchorID, anchor: .bottom) }
                }
            }
            .onAppear {
                if viewModel.state != .listening { resetScrollLock() }
            }
            .task(id: scrollLock) {
                await finishScrollLockAtDeadline(proxy)
            }
            .onChange(of: viewModel.sessionID) { _, _ in
                automaticFollowTask?.cancel()
                resetScrollLock()
            }
            .onChange(of: viewModel.state) { _, state in
                if state != .listening {
                    automaticFollowTask?.cancel()
                    resetScrollLock()
                }
            }
            // 让上下两条安全区栏共用系统的柔和滚动边缘。
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            .overlay(alignment: .trailing) {
                if viewModel.state == .listening {
                    autoScrollLockControl(proxy)
                        .padding(.trailing, 4)
                        .padding(.bottom, isLandscape ? 96 : 120)
                }
            }
        }
    }

    private func transcriptSpeaker(for segment: CaptionSegment) -> CaptionSpeaker? {
        guard settings.speakerDiarizationExperiment else { return nil }
        return segment.speaker ?? speakerDiarization.speaker(for: segment.startTime)
    }

    private func inferredName(for speaker: CaptionSpeaker?) -> String? {
        guard settings.speakerNameRecognitionEnabled, let speaker else { return nil }
        return viewModel.speakerNames[speaker.number]
    }

    private func committedCaptionRow(
        _ segment: CaptionSegment,
        after previousSpeaker: CaptionSpeaker?,
        hasPrevious: Bool
    ) -> some View {
        let speaker = transcriptSpeaker(for: segment)
        return CaptionSegmentRow(
            segment: segment,
            showsTranslation: settings.realtimeTranslationEnabled,
            isTranslationPending: viewModel.translationIDsInFlight.contains(segment.id),
            showTranslationFailure: viewModel.failedTranslationIDs.contains(segment.id),
            onRetryTranslation: { viewModel.retryTranslation(for: segment) },
            onPolishRequest: { polish(segment) },
            onWordTap: { word, sentence in
                wordLookupRequest = WordLookupRequest(word: word, sentence: sentence)
            },
            speaker: speaker
        )
        .captionRow(speaker: speaker, name: inferredName(for: speaker), after: previousSpeaker, hasPrevious: hasPrevious)
        .id(segment.id)
        .transition(.opacity)
    }

    func scrollToBottom(
        _ proxy: ScrollViewProxy,
        animated: Bool,
        force: Bool = false,
        animation: Animation = .spring(response: 0.42, dampingFraction: 0.86)
    ) {
        guard force || canFollowLatestCaption else { return }
        Task { @MainActor in
            // 等这一轮文字布局完成再滚，否则会滚到增长前的位置
            await Task.yield()
            guard force || canFollowLatestCaption else { return }
            if animated {
                withAnimation(animation) {
                    proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private func polish(_ segment: CaptionSegment) {
        let recordingID = viewModel.sessionID
        Task {
            guard let polished = await aiService.polish(segment: segment) else { return }
            viewModel.applyPolishedText(polished, to: segment.id, in: recordingID)
        }
    }
}
