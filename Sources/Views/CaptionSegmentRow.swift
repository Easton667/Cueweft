import SwiftUI

/// 单条字幕行：原文 + 译文（长按可拷贝 / AI 润色）
struct CaptionSegmentRow: View {
    enum Source {
        case preview(CaptionDraft, showHint: Bool)
        case live(LiveCaptionSegment)
        case history(CaptionSegment)

        @MainActor var original: String {
            switch self {
            case let .preview(draft, _): return draft.text
            case let .live(segment): return segment.originalText
            case let .history(segment): return segment.originalText
            }
        }

        var draft: CaptionDraft? {
            if case let .preview(value, _) = self { return value }
            return nil
        }

        var revealsEdits: Bool {
            switch self {
            case .preview: return true
            case let .live(row): return row.fragments != nil
            case .history: return false
            }
        }

        @MainActor var translation: CaptionTranslationContent {
            switch self {
            case let .preview(_, showHint):
                return CaptionTranslationContent(status: showHint ? .pending : .idle)
            case let .live(segment):
                return segment.translation.content
            case let .history(segment):
                return CaptionTranslationContent(translated: segment.translatedText, polished: segment.polishedText)
            }
        }
    }

    let source: Source
    var showsTranslation = true
    var suppressChineseTranslation = false
    var onRetryTranslation: (() -> Void)?
    var onPolishRequest: (() -> Void)?
    var onWordTap: ((_ word: String, _ sentence: String) -> Void)?
    var speaker: CaptionSpeaker?

    @State private var textSelectionRequest: TextSelectionRequest?

    var body: some View {
        let original = source.original
        let accent = CaptionSpeakerStyle.lineColor(for: speaker)
        let translate = showsTranslation && !(suppressChineseTranslation && CaptionLanguagePolicy.containsHan(original))
        VStack(alignment: .leading, spacing: 6) {
            CaptionOriginalLine(
                text: original, source: source,
                onWordTap: source.draft == nil ? onWordTap : nil
            )
                .frame(maxWidth: .infinity, alignment: .leading)
                .captionAccentLine(accent, isVisible: !translate)
                .contentShape(Rectangle())
                .onLongPressGesture {
                    let title = source.draft != nil ? "选择实时字幕" : "选择原文"
                    textSelectionRequest = TextSelectionRequest(title: title, text: original)
                }
            if translate {
                CaptionTranslationSection(source: source, accent: accent, retry: onRetryTranslation) { translation in
                    textSelectionRequest = TextSelectionRequest(title: "选择译文", text: translation)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .captionBubbleStyle()
        .transaction { $0.animation = nil }
        .sheet(item: $textSelectionRequest) { request in
            let translation = source.translation
            TextSelectionSheet(
                request: request,
                polishTitle: translation.polished == nil ? "AI 润色译文" : "重新润色",
                onPolish: translate && translation.translated != nil ? onPolishRequest : nil
            )
        }
    }
}

/// 原文从预览到定稿共用逐词排版，译文回填不改变它的内容或字形位置。
private struct CaptionOriginalLine: View {
    let text: String
    let live: Bool
    let onWordTap: ((String, String) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var reveal: LiveCaptionReveal

    init(text: String, source: CaptionSegmentRow.Source, onWordTap: ((String, String) -> Void)?) {
        self.text = text
        self.live = source.revealsEdits
        self.onWordTap = onWordTap
        _reveal = State(initialValue: LiveCaptionReveal(visibleText: text, startedAt: source.draft?.appearedAt))
    }

    var body: some View {
        var frame = reveal
        if live && !reduceMotion { frame.update(text, at: ContinuousClock().now) }
        let animated = !reduceMotion && text == frame.text && !frame.batches.isEmpty
        return WordFlowText(text: text, reveal: animated ? frame : nil, onWordTap: onWordTap)
            .driveCaptionReveal($reveal, text: text, reduceMotion: reduceMotion, animateEdits: live)
    }
}

/// SwiftUI 在这个子视图内跟踪译文，避免译文抵达时刷新整张气泡。
private struct CaptionTranslationSection: View {
    let source: CaptionSegmentRow.Source
    let accent: Color
    let retry: (() -> Void)?
    let select: (String) -> Void

    var body: some View {
        let value = source.translation
        if value.text != nil || value.status == .pending {
            CaptionTranslationLine(
                text: value.text ?? "",
                polished: value.polished != nil,
                startedAt: value.startedAt
            )
            .overlay(alignment: .leading) {
                if case let .preview(draft, true) = source {
                    Text(draft.awaitingSegmentation ? "AI 整理分段中…" : "断句后生成译文")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .transition(.identity)
                }
            }
            .captionAccentLine(accent)
            .accessibilityHidden(value.text == nil && source.draft == nil)
            .contentShape(Rectangle())
            .onLongPressGesture {
                if let text = value.text { select(text) }
            }
        } else if value.status == .failed {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                Text("译文未生成")
                Button("重试") { retry?() }
                    .fontWeight(.medium)
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .captionAccentLine(accent)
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
