import SwiftUI

/// 单条字幕行：原文 + 译文（长按可拷贝 / AI 润色）
struct CaptionSegmentRow: View {
    let segment: CaptionSegment
    let translationStart: ContinuousClock.Instant?
    let showsTranslation: Bool
    let isTranslationPending: Bool
    /// 译文生成失败时展示提示与重试按钮
    var showTranslationFailure = false
    /// 重试翻译回调
    var onRetryTranslation: (() -> Void)? = nil
    /// 可选的 AI 润色回调；为 nil 时不显示润色按钮
    var onPolishRequest: (() -> Void)? = nil
    /// 单击原文单词时回调（单词, 所在句子）
    var onWordTap: ((_ word: String, _ sentence: String) -> Void)? = nil
    let speaker: CaptionSpeaker?

    @State private var textSelectionRequest: TextSelectionRequest?

    init(
        segment: CaptionSegment,
        translationStart: ContinuousClock.Instant? = nil,
        showsTranslation: Bool = true,
        isTranslationPending: Bool = false,
        showTranslationFailure: Bool = false,
        onRetryTranslation: (() -> Void)? = nil,
        onPolishRequest: (() -> Void)? = nil,
        onWordTap: ((_ word: String, _ sentence: String) -> Void)? = nil,
        speaker: CaptionSpeaker? = nil
    ) {
        self.segment = segment
        self.translationStart = translationStart
        self.showsTranslation = showsTranslation
        self.isTranslationPending = isTranslationPending
        self.showTranslationFailure = showTranslationFailure
        self.onRetryTranslation = onRetryTranslation
        self.onPolishRequest = onPolishRequest
        self.onWordTap = onWordTap
        self.speaker = speaker
    }

    var body: some View {
        // 原文保持清晰，只有译文区域负责异步过渡。
        VStack(alignment: .leading, spacing: 6) {
            WordFlowText(
                text: segment.originalText,
                onWordTap: { word in
                    onWordTap?(word, segment.originalText)
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .captionAccentLine(accentLineColor, isVisible: !showsTranslation)
            .contentShape(Rectangle())
            .onLongPressGesture {
                textSelectionRequest = TextSelectionRequest(title: "选择原文", text: segment.originalText)
            }

            if showsTranslation {
                translationContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .captionBubbleStyle()
        .transaction { $0.animation = nil }
        .sheet(item: $textSelectionRequest) { request in
            TextSelectionSheet(
                request: request,
                polishTitle: segment.polishedText == nil ? "AI 润色译文" : "重新润色",
                onPolish: showsTranslation && segment.displayTranslatedText != nil ? onPolishRequest : nil
            )
        }
    }

    private var accentLineColor: Color {
        CaptionSpeakerStyle.lineColor(for: speaker)
    }

    @ViewBuilder
    private var translationContent: some View {
        let translation = segment.displayTranslatedText
        if translation != nil || isTranslationPending {
            // 等待和回填始终占用同一行，原文和气泡不参与译文的动效。
            CaptionTranslationLine(
                text: translation ?? "",
                polished: segment.polishedText != nil,
                startedAt: translationStart
            )
            .captionAccentLine(accentLineColor)
            .accessibilityHidden(translation == nil)
            .contentShape(Rectangle())
            .onLongPressGesture {
                guard let translation else { return }
                textSelectionRequest = TextSelectionRequest(title: "选择译文", text: translation)
            }
        } else if showTranslationFailure {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                Text("译文未生成")
                Button {
                    onRetryTranslation?()
                } label: {
                    Text("重试")
                        .fontWeight(.medium)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .captionAccentLine(accentLineColor)
        }
    }
}

/// 译文的动画时钟和状态只更新这一行，不触发原文的分词、手势或卡片背景刷新。
private struct CaptionTranslationLine: View {
    let text: String
    let polished: Bool
    let startedAt: ContinuousClock.Instant?
    @State private var reveal: LiveCaptionReveal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(text: String, polished: Bool, startedAt: ContinuousClock.Instant?) {
        self.text = text
        self.polished = polished
        self.startedAt = startedAt
        _reveal = State(initialValue: LiveCaptionReveal(visibleText: text, startedAt: startedAt))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if polished {
                Label("AI 润色", systemImage: "pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            LiveCaptionText(text: text, reveal: reveal, startedAt: startedAt)
                .font(.subheadline)
                .lineSpacing(polished ? 2 : 0)
                .foregroundStyle(polished ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .driveCaptionReveal($reveal, text: text, reduceMotion: reduceMotion, startedAt: startedAt)
        .transition(.identity)
    }
}
