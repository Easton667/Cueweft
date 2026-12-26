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
        let drafts = viewModel.preview.drafts
        let count = segments.count + drafts.count
        let showPlaceholder = !viewModel.hasLivePreview && (viewModel.state == .listening
            || (viewModel.audioSourceMode == .systemAudio && viewModel.isWaitingForBroadcast))
        return VStack(spacing: 0) {
            if let previous = viewModel.continuation {
                LazyVStack(spacing: 0) {
                    ForEach(previous.segments.enumerated(), id: \.element.id) { index, segment in
                        let previousSpeaker = index > 0 ? previous.segments[index - 1].speaker : nil
                        CaptionSegmentRow(
                            source: .history(segment),
                            showsTranslation: settings.realtimeTranslationEnabled,
                            suppressChineseTranslation: segment.isChineseSpeech == true && segment.displayTranslatedText == nil,
                            onWordTap: { word, sentence in
                                wordLookupRequest = WordLookupRequest(word: word, sentence: sentence)
                            },
                            speaker: segment.speaker
                        )
                        .captionRow(
                            speaker: segment.speaker,
                            name: settings.speakerNameRecognitionEnabled
                                ? segment.speaker.flatMap { previous.speakerNames?[$0.number] } : nil,
                            after: previousSpeaker, hasPrevious: index > 0
                        )
                    }
                }
                if viewModel.state == .listening {
                    RecordingDivider(date: viewModel.sessionStart)
                }
            }
            // 字幕按时间顺序追加。预览转定稿时沿用同一位置，清空或换场才重置行身份。
            LazyVStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { index in
                    captionRow(at: index, segments: segments, drafts: drafts)
                }
            }
            .id(viewModel.captionListID)

            if showPlaceholder {
                Text(viewModel.livePlaceholderText)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .captionBubbleStyle()
                    .captionRow(speaker: nil, name: nil,
                                after: segments.last.flatMap { transcriptSpeaker(for: $0) },
                                hasPrevious: !segments.isEmpty)
                    .transition(.identity)
            }

            Color.clear.frame(height: count == 0 && !showPlaceholder ? 13 : 23)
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

    private func transcriptSpeaker(for segment: LiveCaptionSegment) -> CaptionSpeaker? {
        guard settings.speakerDiarizationExperiment else { return nil }
        return segment.speaker ?? speakerDiarization.speaker(
            for: segment.startTime, duration: segment.duration ?? 0
        )
    }

    private func inferredName(for speaker: CaptionSpeaker?) -> String? {
        guard settings.speakerNameRecognitionEnabled, let speaker else { return nil }
        return viewModel.speakerNames[speaker.number]
    }

    private func captionRow(at index: Int, segments: [LiveCaptionSegment], drafts: [CaptionDraft]) -> some View {
        let segment = index < segments.count ? segments[index] : nil
        let currentSpeaker = settings.speakerDiarizationExperiment ? speakerDiarization.currentSpeaker : nil
        let speaker = segment.map { transcriptSpeaker(for: $0) } ?? currentSpeaker
        let previousSpeaker: CaptionSpeaker?
        if index == 0 {
            previousSpeaker = nil
        } else if index <= segments.count {
            previousSpeaker = transcriptSpeaker(for: segments[index - 1])
        } else {
            previousSpeaker = currentSpeaker
        }
        let source: CaptionSegmentRow.Source
        if let segment {
            source = .live(segment)
        } else {
            let draftIndex = index - segments.count
            let showHint = draftIndex == drafts.count - 1 && viewModel.state == .listening && !viewModel.isRecognitionPaused
            source = .preview(drafts[draftIndex], showHint: showHint)
        }
        return CaptionSegmentRow(
            source: source,
            showsTranslation: settings.realtimeTranslationEnabled,
            suppressChineseTranslation: viewModel.languagePolicy.mode == .original,
            onRetryTranslation: { if let segment { viewModel.retryTranslation(for: segment) } },
            onPolishRequest: { if let segment { polish(segment.snapshot) } },
            onWordTap: { word, sentence in
                guard segment != nil else { return }
                wordLookupRequest = WordLookupRequest(word: word, sentence: sentence)
            },
            speaker: speaker
        )
        .captionRow(speaker: speaker, name: inferredName(for: speaker), after: previousSpeaker, hasPrevious: index > 0)
        .padding(.top, segment?.startsTopic == true ? 14 : 0)
        .transition(.identity)
    }

    private func polish(_ segment: CaptionSegment) {
        let recordingID = viewModel.sessionID
        let target = segment.isChineseSpeech == true ? viewModel.sourceIdentifier : viewModel.targetIdentifier
        Task {
            guard let polished = await aiService.polish(segment: segment, targetLanguage: target) else { return }
            viewModel.applyPolishedText(polished, to: segment.id, original: segment.originalText, in: recordingID)
        }
    }
}
