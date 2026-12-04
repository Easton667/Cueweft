import SwiftUI
import Translation
import UIKit

struct TextSelectionRequest: Identifiable {
    let id = UUID()
    let title: String
    let text: String
    var languagePair: TranslationLanguagePair? = nil
    var translatesOnOpen = false
}

struct TextSelectionSheet: View {
    let request: TextSelectionRequest
    let polishTitle: String
    let onPolish: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var selection = ""
    @State private var translation: TranslationRequest?

    init(request: TextSelectionRequest, polishTitle: String = "AI 润色译文", onPolish: (() -> Void)? = nil) {
        self.request = request
        self.polishTitle = polishTitle
        self.onPolish = onPolish
        _translation = State(initialValue: request.translatesOnOpen ? TranslationRequest(text: request.text) : nil)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                SelectableTextArea(text: request.text, selection: $selection)
                if let pair = request.languagePair, let translation {
                    Divider()
                    SelectionTranslationPreview(text: translation.text, pair: pair)
                        .id(translation.id)
                        .frame(maxHeight: 220)
                }
            }
            .padding()
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if request.languagePair != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("翻译选中文字") {
                            translation = TranslationRequest(text: selection)
                        }
                        .disabled(selection.isEmpty)
                    }
                }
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

    private struct TranslationRequest {
        let id = UUID()
        let text: String
    }
}

private struct SelectionTranslationPreview: View {
    let text: String
    let pair: TranslationLanguagePair

    @State private var result: String?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("译文").font(.headline)
            if let result {
                SelectableTextArea(text: result, selection: .constant(""))
            } else if failed {
                Text("译文未生成，请检查语言包或语言对。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    failed = false
                    attempt += 1
                }
            } else {
                ProgressView("正在翻译…")
            }
        }
        .translationTask(source: pair.source, target: pair.target) { session in
            do {
                let translated = try await session.translate(text).targetText
                guard !Task.isCancelled else { return }
                if translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    failed = true
                } else {
                    result = translated
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .id(attempt)
    }
}

private struct SelectableTextArea: UIViewRepresentable {
    let text: String
    @Binding var selection: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.adjustsFontForContentSizeCategory = true
        view.font = .preferredFont(forTextStyle: .body)
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.selection = $selection
        if view.text != text { view.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var selection: Binding<String>

        init(selection: Binding<String>) {
            self.selection = selection
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            let text = textView.text ?? ""
            let selected = Range(textView.selectedRange, in: text).map { String(text[$0]) } ?? ""
            let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor [weak self, weak textView] in
                guard let textView, textView.text == text else { return }
                let current = Range(textView.selectedRange, in: text)
                    .map { String(text[$0]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                guard current == trimmed else { return }
                self?.selection.wrappedValue = trimmed
            }
        }
    }
}
