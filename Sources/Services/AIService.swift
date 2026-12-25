import Foundation
import SwiftUI

/// AI 服务编排：按设置与设备能力选择引擎（苹果智能 → 自定义 API → 关闭）
@MainActor
final class AIService: ObservableObject {

    private let settings: SettingsStore
    private lazy var appleProvider = AppleIntelligenceProvider()

    init(settings: SettingsStore) {
        self.settings = settings
    }

    // MARK: - 能力查询

    /// 设备是否可用苹果智能（iOS 26 + Apple Intelligence 机型且已开启）
    static var appleIntelligenceAvailable: Bool {
        AppleIntelligenceSupport.isAvailable
    }

    static var appleIntelligenceUnavailableReason: String? {
        AppleIntelligenceSupport.unavailabilityReason
    }

    /// 是否有可用的 AI 引擎供摘要 / 润色使用
    var isAvailable: Bool {
        switch resolvedMode {
        case .apple:
            return Self.appleIntelligenceAvailable
        case .api:
            return settings.hasAIAPIConsent
        case .auto, .off:
            return false
        }
    }

    /// 当前引擎的展示文案
    var statusText: String {
        switch resolvedMode {
        case .apple where Self.appleIntelligenceAvailable:
            return "苹果智能（设备端）"
        case .apple:
            return "苹果智能（不可用）"
        case .api where settings.hasAIAPIConsent:
            return "自定义 AI API"
        case .api where settings.isAPIConfigured:
            return "自定义 AI API（待授权）"
        case .api:
            return "自定义 AI API（未配置）"
        case .auto, .off:
            return "已关闭"
        }
    }

    // MARK: - 能力

    func summarize(
        session: TranscriptSession,
        onProgress: (TranscriptSummaryProgress) -> Void = { _ in }
    ) async throws -> String {
        guard let provider = availableProvider() else { throw TranscriptSummaryError.engineUnavailable }
        return try await TranscriptSummarizer.summarize(session, using: provider, onProgress: onProgress)
    }

    func polish(segment: CaptionSegment, targetLanguage: String? = nil) async -> String? {
        guard let text = segment.translatedText else { return nil }
        let identifier = targetLanguage ?? settings.targetLanguageIdentifier
        let languageName = LanguageOption.option(for: identifier).displayName
        return await run { provider in
            try await provider.polish(text, targetLanguage: languageName)
        }
    }

    /// AI 语义断句：返回按顺序排列的完整句子；模型改写原文时返回 nil
    /// - Parameter context: 前几段已确定字幕，仅用于理解语境
    func segmentSentences(_ text: String, context: String?, smart: Bool) async -> SegmentationPlan? {
        guard let content = await run({ provider in
            try await provider.segment(text, context: context, smart: smart)
        }) else { return nil }
        return AISegmentationParser.parse(content, original: text, smart: smart)
    }

    func conversationBrief(_ input: String) async -> String? {
        await run { provider in
            try await provider.summarize("用简短纪要保留话题、人物关系、已确认的术语和决定，不添加事实。\n\(input)")
        }
    }

    func contextualTranslation(text: String, draft: String, context: String, target: String) async -> String? {
        let prompt = """
        目标语言：\(LanguageOption.option(for: target).displayName)
        前文：\(context)
        当前原文：\(text)
        初译：\(draft)
        """
        guard let answer = await run({ try await $0.contextualTranslation(prompt) }),
              let value = AITextSanitizer.plainText(answer), value != "KEEP", value != draft,
              value.count <= max(40, draft.count * 2) else { return nil }
        return value
    }

    /// 结合句子语境解释单词，输出语言取当前译文语言
    func explainWord(_ word: String, sentence: String) async -> String? {
        let languageName = LanguageOption.option(for: settings.targetLanguageIdentifier).displayName
        return await run { provider in
            try await provider.explainWord(word, sentence: sentence, outputLanguage: languageName)
        }
    }

    func analyzeSpeakerNames(in lines: [AISpeakerNameLine]) async -> [Int: String] {
        guard let context = AISpeakerNameAnalysis.message(for: lines),
              let result = await run({ try await $0.analyzeSpeakerNames(context) }) else { return [:] }
        return AISpeakerNameAnalysis.names(from: result, using: lines)
    }

    // MARK: - 私有

    private var resolvedMode: AIProviderMode {
        switch settings.aiProviderMode {
        case .auto:
            if Self.appleIntelligenceAvailable {
                return .apple
            }
            return settings.isAPIConfigured ? .api : .off
        case .apple, .api, .off:
            return settings.aiProviderMode
        }
    }

    private func availableProvider() -> (any TextAIProviding)? {
        switch resolvedMode {
        case .apple:
            return Self.appleIntelligenceAvailable ? appleProvider : nil
        case .api:
            guard settings.hasAIAPIConsent else { return nil }
            let endpoint = settings.normalizedAIAPIEndpoint
            return OpenAICompatibleProvider(config: .init(
                endpoint: endpoint,
                apiKey: settings.apiKey,
                model: settings.aiAPIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            )) { [weak self] in
                guard let self else { return false }
                return self.resolvedMode == .api && self.settings.hasAIAPIConsent
                    && self.settings.normalizedAIAPIEndpoint == endpoint
            }
        case .auto, .off:
            return nil
        }
    }

    private func run(_ operation: (any TextAIProviding) async throws -> String?) async -> String? {
        guard !Task.isCancelled, let provider = availableProvider() else { return nil }
        do {
            return try await operation(provider)
        } catch {
            #if DEBUG
            print("[AIService] 请求失败：\(error.localizedDescription)")
            #endif
            return nil
        }
    }
}
