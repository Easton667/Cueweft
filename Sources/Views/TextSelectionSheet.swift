import SwiftUI
import Translation
import UIKit

struct TextSelectionRequest: Identifiable {
    let id = UUID()
    let title: String
    let text: String
    var languagePair: TranslationLanguagePair? = nil
}

struct TextSelectionSheet: View {
    let request: TextSelectionRequest
    let polishTitle: String
    let onPolish: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var translation: String?
    @State private var translationFailed = false
    @State private var attempt = 0

    init(request: TextSelectionRequest, polishTitle: String = "AI 润色译文", onPolish: (() -> Void)? = nil) {
        self.request = request
        self.polishTitle = polishTitle
        self.onPolish = onPolish
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                SelectableTextArea(text: request.text)
                if let pair = request.languagePair {
                    Divider()
                    fullTranslation(for: pair)
                        .frame(maxHeight: 220)
                }
            }
            .padding()
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("拷贝全文", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = request.text
                    }
                    if let onPolish {
                        Spacer()
                        Button(polishTitle, systemImage: "sparkles") {
                            dismiss()
                            onPolish()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    /// 仅供“查看翻译”使用，按会话记录的语言对翻译完整摘要。
    private func fullTranslation(for pair: TranslationLanguagePair) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("译文").font(.headline)
            if let translation {
                SelectableTextArea(text: translation)
            } else if translationFailed {
                Text("译文未生成，请检查语言包或语言对。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    translationFailed = false
                    attempt += 1
                }
            } else {
                ProgressView("正在翻译…")
            }
        }
        .translationTask(source: pair.source, target: pair.target) { session in
            do {
                let translated = try await session.translate(request.text).targetText
                guard !Task.isCancelled else { return }
                if translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    translationFailed = true
                } else {
                    translation = translated
                }
            } catch {
                if !Task.isCancelled { translationFailed = true }
            }
        }
        .id(attempt)
    }
}

private struct SelectableTextArea: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.adjustsFontForContentSizeCategory = true
        view.font = .preferredFont(forTextStyle: .body)
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}
