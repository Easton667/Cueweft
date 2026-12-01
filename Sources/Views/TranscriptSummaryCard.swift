import SwiftUI

/// 按摘要原有段落排版，保留原语言、编号与内容。
struct TranscriptSummaryCard: View {
    let summary: String

    var body: some View {
        let paragraphs = summary.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        VStack(alignment: .leading, spacing: 14) {
            Label("AI 摘要", systemImage: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .accessibilityAddTraits(.isHeader)

            if let lead = paragraphs.first {
                Text(verbatim: lead)
                    .font(.headline)
                    .lineSpacing(4)
            }

            if paragraphs.count > 1 {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(paragraphs.dropFirst().enumerated()), id: \.offset) { _, paragraph in
                        Text(verbatim: paragraph)
                            .font(.body)
                            .lineSpacing(3)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 12)
    }
}
