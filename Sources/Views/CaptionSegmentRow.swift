import SwiftUI
import UIKit

/// 单条字幕行：原文 + 译文（长按可拷贝 / AI 润色）
struct CaptionSegmentRow: View {
    let segment: CaptionSegment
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

    @State private var translationReveal: LiveCaptionReveal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        segment: CaptionSegment,
        showsTranslation: Bool = true,
        isTranslationPending: Bool = false,
        showTranslationFailure: Bool = false,
        onRetryTranslation: (() -> Void)? = nil,
        onPolishRequest: (() -> Void)? = nil,
        onWordTap: ((_ word: String, _ sentence: String) -> Void)? = nil,
        speaker: CaptionSpeaker? = nil
    ) {
        self.segment = segment
        _translationReveal = State(initialValue: LiveCaptionReveal(visibleText: segment.displayTranslatedText ?? ""))
        self.showsTranslation = showsTranslation
        self.isTranslationPending = isTranslationPending
        self.showTranslationFailure = showTranslationFailure
        self.onRetryTranslation = onRetryTranslation
        self.onPolishRequest = onPolishRequest
        self.onWordTap = onWordTap
        self.speaker = speaker
    }

    var body: some View {
        bubble
            .driveCaptionReveal($translationReveal, text: segment.displayTranslatedText ?? "", reduceMotion: reduceMotion)
    }

    private var accentLineColor: Color {
        CaptionSpeakerStyle.lineColor(for: speaker)
    }

    /// 气泡本体：原文保持清晰，只有译文区域负责异步过渡。
    private var bubble: some View {
        VStack(alignment: .leading, spacing: 6) {
            WordFlowText(
                text: segment.originalText,
                font: .body,
                onWordTap: { word in
                    onWordTap?(word, segment.originalText)
                }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .captionAccentLine(accentLineColor, isVisible: !showsTranslation)

            if showsTranslation {
                translationContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .captionBubbleStyle()
        .contextMenu {
            Button {
                UIPasteboard.general.string = segment.originalText
            } label: {
                Label("拷贝原文", systemImage: "doc.on.doc")
            }
            if showsTranslation, let translated = segment.displayTranslatedText {
                Button {
                    UIPasteboard.general.string = translated
                } label: {
                    Label("拷贝译文", systemImage: "character.bubble")
                }
                if let onPolishRequest {
                    Button {
                        onPolishRequest()
                    } label: {
                        Label(
                            segment.polishedText == nil ? "AI 润色译文" : "重新润色",
                            systemImage: "sparkles"
                        )
                    }
                }
            } else if showsTranslation, showTranslationFailure, let onRetryTranslation {
                Button {
                    onRetryTranslation()
                } label: {
                    Label("重试翻译", systemImage: "arrow.clockwise")
                }
            }
        }
    }

    @ViewBuilder
    private var translationContent: some View {
        if let translated = segment.displayTranslatedText {
            if segment.polishedText != nil {
                polishedCard(translated)
            } else {
                LiveCaptionText(text: translated, reveal: translationReveal)
                    .font(.subheadline)
                    .foregroundStyle(segment.polishedText == nil ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .captionAccentLine(accentLineColor)
            }
        } else if isTranslationPending {
            // 为异步译文预留一行，常见的短译文出现时卡片无需再增高。
            Text("译文")
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hidden()
                .accessibilityHidden(true)
                .transition(.identity)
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

    /// 润色稿沿用译文竖线，标题与正文共用同一左边缘。
    private func polishedCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("AI 润色", systemImage: "pencil")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LiveCaptionText(text: text, reveal: translationReveal)
                .font(.subheadline)
                .lineSpacing(2)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .captionAccentLine(accentLineColor)
    }
}
