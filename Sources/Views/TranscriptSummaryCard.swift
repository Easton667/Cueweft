import SwiftUI

/// 按摘要原有段落排版，保留原语言、编号与内容。
struct TranscriptSummaryCard: View {
    let summary: String
    let onSelectText: () -> Void
    let onTranslateSummary: () -> Void
    let onWordTap: (_ word: String, _ sentence: String) -> Void

    var body: some View {
        let paragraphs = summary.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("AI 摘要", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button(action: onTranslateSummary) {
                    Label("查看翻译", systemImage: "translate")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
            }

            if let lead = paragraphs.first {
                WordFlowText(text: lead, font: .headline, onWordTap: onWordTap)
                    .onLongPressGesture(perform: onSelectText)
            }

            if paragraphs.count > 1 {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(paragraphs.dropFirst().enumerated()), id: \.offset) { _, paragraph in
                        WordFlowText(text: paragraph, onWordTap: onWordTap)
                            .onLongPressGesture(perform: onSelectText)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 12)
    }
}
