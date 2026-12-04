import SwiftUI

/// 单词查询请求
struct WordLookupRequest: Identifiable {
    let id = UUID()
    let word: String
    let sentence: String
}

/// 单词释义小卡片：查询中 → 释义 / 失败提示
struct WordLookupCard: View {
    let request: WordLookupRequest

    @EnvironmentObject private var aiService: AIService
    @Environment(\.dismiss) private var dismiss

    @State private var result: WordLookupResult?
    @State private var isLoading = true
    @State private var requestsOnlineLookup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.word)
                    .font(.title2.weight(.bold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            if isLoading {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在查询…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if let result {
                ScrollView {
                    Text(result.definition)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                attribution(for: result)
            } else if !requestsOnlineLookup, WordLookupService.canLookUpOnline(request.word) {
                Button("使用在线词典") { requestsOnlineLookup = true }
                Text("仅将这个单词发送给 Free Dictionary API。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Text("暂时无法获取结果。可以长按句子拷贝后用系统词典查询。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: request.id) {
            requestsOnlineLookup = false
            isLoading = true
            result = await WordLookupService(aiService: aiService)
                .lookupUsingAI(word: request.word, sentence: request.sentence)
            isLoading = false
        }
        .task(id: requestsOnlineLookup) {
            guard requestsOnlineLookup else { return }
            isLoading = true
            result = await WordLookupService.lookupOnline(word: request.word)
            isLoading = false
        }
    }

    private func attribution(for result: WordLookupResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let url = result.sourceURL {
                Link(result.source, destination: url)
            } else {
                Text(result.source).foregroundStyle(.secondary)
            }
            if let name = result.licenseName {
                if let url = result.licenseURL {
                    Link(name, destination: url)
                } else {
                    Text(name).foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption)
    }
}
