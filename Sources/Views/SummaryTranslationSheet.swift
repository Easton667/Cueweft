import SwiftUI
import Translation
import UIKit

/// 历史摘要的全文阅读页。固定使用生成该会话时的语言对。
struct SummaryTranslationSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        let text: String
        let source: LanguageOption
        let target: LanguageOption
    }

    private enum Mode: String, CaseIterable {
        case translation = "译文"
        case bilingual = "双语"
        case original = "原文"
    }

    private enum Phase {
        case loading
        case ready([String])
        case failed
    }

    let request: Request
    private let paragraphs: [String]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mode: Mode = .translation
    @State private var phase: Phase = .loading
    @State private var configuration: TranslationSession.Configuration?
    @State private var position: Int?
    @State private var copied = false
    @State private var detent: PresentationDetent

    init(request: Request) {
        self.request = request
        let parts = request.text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        paragraphs = parts
        let compact = parts.count <= 3 && request.text.count <= 160
        _detent = State(initialValue: compact ? .medium : .large)
        if parts.isEmpty {
            _phase = State(initialValue: .failed)
        } else if request.source == request.target {
            _mode = State(initialValue: .original)
            _phase = State(initialValue: .ready(parts))
        } else {
            _configuration = State(initialValue: TranslationSession.Configuration(
                source: Locale.Language(identifier: request.source.identifier),
                target: Locale.Language(identifier: request.target.identifier)
            ))
        }
    }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaBar(edge: .bottom) {
                    if configuration != nil {
                        modePicker
                    }
                }
                .navigationTitle("摘要翻译")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .translationTask(configuration) { session in
            await translate(using: session)
        }
        .onChange(of: mode) { _, _ in copied = false }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    @ViewBuilder
    private var content: some View {
        if paragraphs.isEmpty {
            ContentUnavailableView("暂无摘要内容", systemImage: "text.alignleft")
        } else if let lines = visibleLines {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(lines.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 8) {
                            SelectableTextArea(text: lines[index], inline: true)
                            if mode == .bilingual {
                                SelectableTextArea(text: paragraphs[index], inline: true, secondary: true)
                            }
                        }
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: 660, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
            }
            .scrollPosition(id: $position, anchor: .top)
            .softVerticalScrollEdges()
        } else if case .failed = phase {
            VStack(spacing: 12) {
                Text("暂时无法翻译，请检查语言包。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    phase = .loading
                    configuration?.invalidate()
                }
                .buttonStyle(.bordered)
            }
            .padding()
        } else {
            ProgressView("正在翻译摘要…")
                .font(.subheadline)
                .tint(Color.accentColor)
        }
    }

    private var modePicker: some View {
        Picker("阅读模式", selection: $mode) {
            ForEach(Mode.allCases, id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 340)
        .padding(.horizontal, 22)
        .padding(.vertical, 10)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("关闭", systemImage: "xmark") { dismiss() }
                .labelStyle(.iconOnly)
        }
        ToolbarItem(placement: .principal) {
            VStack(spacing: 2) {
                Text("摘要翻译").font(.headline)
                if request.source != request.target {
                    Text("\(request.source.displayName) → \(request.target.displayName)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                copyVisibleText()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? Color.accentColor : Color.primary)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .disabled(visibleLines == nil)
            .accessibilityLabel(copied ? "已拷贝" : "拷贝\(mode.rawValue)")
        }
    }

    private var visibleLines: [String]? {
        guard !paragraphs.isEmpty else { return nil }
        if mode == .original { return paragraphs }
        guard case let .ready(lines) = phase else { return nil }
        return lines
    }

    private func copyVisibleText() {
        guard let lines = visibleLines else { return }
        switch mode {
        case .original:
            UIPasteboard.general.string = request.text
        case .translation:
            UIPasteboard.general.string = lines.joined(separator: "\n\n")
        case .bilingual:
            UIPasteboard.general.string = zip(lines, paragraphs)
                .map { "\($0.0)\n\($0.1)" }.joined(separator: "\n\n")
        }
        copied = true
    }

    private func translate(using session: TranslationSession) async {
        guard case .loading = phase, !Task.isCancelled else { return }
        let requests = paragraphs.map { TranslationSession.Request(sourceText: $0, clientIdentifier: nil) }
        do {
            // 批量接口按请求顺序返回，换行或分句变化不会让对照文本错位。
            let responses = try await session.translations(from: requests)
            guard !Task.isCancelled else { return }
            let lines = responses.map { $0.targetText.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard !lines.isEmpty, lines.count == paragraphs.count, !lines.contains(where: \.isEmpty) else {
                phase = .failed
                return
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
                phase = .ready(lines)
            }
        } catch {
            if !Task.isCancelled { phase = .failed }
        }
    }
}
