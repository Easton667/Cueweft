import SwiftUI

// MARK: - 实时字幕气泡、逐字吐字与分段列表

private struct TranscriptScrollGeometry: Equatable {
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let nearBottom: Bool
    let needsScroll: Bool
}

extension LiveCaptionsView {
    private static let transcriptBottom = "transcript-bottom"

    // MARK: 分段记录

    func segmentList(isLandscape: Bool) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                transcriptContent
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .onChange(of: canFollowLatestCaption, initial: true) { _, follows in
                if follows {
                    followLatestCaption(with: proxy)
                } else {
                    followScrollTask?.cancel()
                    followScrollTask = nil
                }
            }
            .onScrollPhaseChange { _, phase in
                updateScrollLockVisibility(for: phase)
            }
            .onScrollGeometryChange(for: TranscriptScrollGeometry.self) { geometry in
                let bottom = geometry.contentSize.height + geometry.contentInsets.bottom
                let visibleBottom = geometry.contentOffset.y + geometry.containerSize.height
                let scrolls = bottom + geometry.contentInsets.top > geometry.containerSize.height
                // 只在跨过跟随阈值时通知视图，忽略滚动动画中的逐帧偏移。
                let distance = scrolls ? max(0, bottom - visibleBottom) : 0
                return TranscriptScrollGeometry(
                    contentHeight: bottom,
                    viewportHeight: geometry.containerSize.height,
                    nearBottom: distance < 16,
                    needsScroll: distance > 1
                )
            } action: { before, after in
                if !before.nearBottom, after.nearBottom {
                    unlockWhenUserReachesBottom()
                }
                guard after.needsScroll,
                      before.contentHeight != after.contentHeight || before.viewportHeight != after.viewportHeight else { return }
                followLatestCaption(with: proxy)
            }
            .onAppear {
                if viewModel.state != .listening { resetScrollLock() }
            }
            .onDisappear {
                followScrollTask?.cancel()
                followScrollTask = nil
            }
            .task(id: scrollLock) {
                await finishScrollLockAtDeadline()
            }
            .onChange(of: viewModel.sessionID) { _, _ in
                resetScrollLock()
            }
            .onChange(of: viewModel.state) { _, state in
                if state != .listening { resetScrollLock() }
            }
            .softVerticalScrollEdges()
            .overlay(alignment: .trailing) {
                if viewModel.state == .listening {
                    autoScrollLockControl
                        .padding(.trailing, 4)
                        .padding(.bottom, isLandscape ? 96 : 120)
                }
            }
        }
    }

    private var transcriptContent: some View {
        let segments = viewModel.segments
        let showsLiveBubble = viewModel.hasLivePreview
            || viewModel.state == .listening
            || (viewModel.audioSourceMode == .systemAudio && viewModel.isWaitingForBroadcast)
        return VStack(spacing: 0) {
            LazyVStack(spacing: 0) {
                ForEach(segments.enumerated(), id: \.element.id) { index, segment in
                    let previousSpeaker = index > 0 ? transcriptSpeaker(for: segments[index - 1]) : nil
                    committedCaptionRow(segment, after: previousSpeaker, hasPrevious: index > 0)
                }
            }

            // 实时气泡和底部锚点保持在惰性列表外，换行时立即参与布局。
            if showsLiveBubble {
                LivePreviewRows(
                    preview: viewModel.preview,
                    previousSpeaker: segments.last.flatMap { transcriptSpeaker(for: $0) },
                    hasPrevious: !segments.isEmpty,
                    speaker: settings.speakerDiarizationExperiment ? speakerDiarization.currentSpeaker : nil,
                    names: settings.speakerNameRecognitionEnabled ? viewModel.speakerNames : [:],
                    placeholder: viewModel.livePlaceholderText,
                    showsTranslation: settings.realtimeTranslationEnabled,
                    listening: viewModel.state == .listening && !viewModel.isRecognitionPaused,
                    liveTextSelection: $liveTextSelection
                )
                // 前文移入定稿列表后，剩余预览不能继承上一句同位置的出字状态。
                .id("live-preview-" + (segments.last?.id.uuidString ?? "initial"))
                .transition(.identity)
            }

            Color.clear.frame(height: segments.isEmpty && !showsLiveBubble ? 13 : 23)
                .id(Self.transcriptBottom)
        }
        .padding(.top, 12)
    }

    private func followLatestCaption(with proxy: ScrollViewProxy) {
        guard canFollowLatestCaption, followScrollTask == nil else { return }
        followScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            followScrollTask = nil
            guard canFollowLatestCaption else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
                proxy.scrollTo(Self.transcriptBottom, anchor: .bottom)
            }
        }
    }

    private func transcriptSpeaker(for segment: CaptionSegment) -> CaptionSpeaker? {
        guard settings.speakerDiarizationExperiment else { return nil }
        return segment.speaker ?? speakerDiarization.speaker(
            for: segment.startTime, duration: segment.duration ?? 0
        )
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
            translationStart: viewModel.translationStarts[segment.id],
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
        // 原文已在实时气泡中显示，定稿交接时保持不透明。ForEach 以字幕 ID 保持行身份。
        .transition(.identity)
    }

    private func polish(_ segment: CaptionSegment) {
        let recordingID = viewModel.sessionID
        Task {
            guard let polished = await aiService.polish(segment: segment) else { return }
            viewModel.applyPolishedText(polished, to: segment.id, in: recordingID)
        }
    }
}

private struct LivePreviewRows: View {
    @ObservedObject var preview: LivePreviewState
    let previousSpeaker: CaptionSpeaker?
    let hasPrevious: Bool
    let speaker: CaptionSpeaker?
    let names: [Int: String]
    let placeholder: String
    let showsTranslation: Bool
    let listening: Bool
    @Binding var liveTextSelection: TextSelectionRequest?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let parts = preview.content.sentences
        return VStack(spacing: 0) {
            if parts.isEmpty {
                liveBubble(text: nil, isLast: true, after: previousSpeaker, hasPrevious: hasPrevious)
            } else {
                ForEach(parts.enumerated(), id: \.offset) { index, text in
                    liveBubble(
                        text: text,
                        isLast: index == parts.count - 1,
                        after: index == 0 ? previousSpeaker : speaker,
                        hasPrevious: hasPrevious || index > 0
                    )
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.20), value: parts.count)
    }

    /// 一个预览段对应一个气泡；临时分段只改变展示，定稿前仍保留原文。
    private func liveBubble(
        text: String?,
        isLast: Bool,
        after previousSpeaker: CaptionSpeaker?,
        hasPrevious: Bool
    ) -> some View {
        let speaker = text == nil ? nil : self.speaker
        let lineColor = CaptionSpeakerStyle.lineColor(for: speaker)
        return VStack(alignment: .leading, spacing: 6) {
            if let text {
                LivePreviewCaption(text: text)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .captionAccentLine(lineColor, isVisible: !showsTranslation)
            } else {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            if text != nil, isLast, showsTranslation, listening {
                Text(preview.content.awaitingSegmentation ? "AI 整理分段中…" : "断句后生成译文")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .captionAccentLine(lineColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .captionBubbleStyle()
        .onLongPressGesture {
            guard let text else { return }
            liveTextSelection = TextSelectionRequest(title: "选择实时字幕", text: text)
        }
        .captionRow(speaker: speaker, name: speaker.flatMap { names[$0.number] }, after: previousSpeaker, hasPrevious: hasPrevious)
    }
}

private struct LivePreviewCaption: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reveal: LiveCaptionReveal

    init(text: String) {
        self.text = text
        // 前一句定稿后，后续已显示的预览保持清晰，新增部分才渐显。
        _reveal = State(initialValue: LiveCaptionReveal(visibleText: text))
    }

    var body: some View {
        LiveCaptionText(text: text, reveal: reveal)
            .frame(maxWidth: .infinity, alignment: .leading)
            .driveCaptionReveal($reveal, text: text, reduceMotion: reduceMotion)
    }
}
