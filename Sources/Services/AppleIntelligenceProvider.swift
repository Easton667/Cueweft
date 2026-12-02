import Foundation
import FoundationModels

/// 基于 iOS 26 Foundation Models 框架的实现：直接调用驱动 Apple Intelligence 的设备端大模型。
/// 需要 Xcode 26 编译，且运行在支持 Apple Intelligence 的设备上。
@MainActor
final class AppleIntelligenceProvider: TextAIProviding {

    private var summarizeSession: LanguageModelSession?
    private var polishSession: LanguageModelSession?
    private var segmentationSession: LanguageModelSession?
    private var explainSession: LanguageModelSession?

    func summarize(_ text: String) async throws -> String? {
        let response = try await summarizeSessionValue().respond(
            to: "请综合下面的原文与译文做压缩归纳，摘要必须使用原文的语言，不要翻译成译文的语言；不要新增或改写内容：\n\n\(text)",
            options: GenerationOptions(temperature: 0.1)
        )
        return AITextSanitizer.plainText(response.content)
    }

    func polish(_ text: String, targetLanguage: String) async throws -> String? {
        let response = try await polishSessionValue().respond(
            to: """
            目标语言是\(targetLanguage)。下面这段文本已经是目标语言的译文，请保持\(targetLanguage)不变，
            只把表达改得更自然、口语化。严禁翻译成其他语言，严禁改写回原始语言：
            \(text)
            """,
            options: GenerationOptions(temperature: 0.4)
        )
        return AITextSanitizer.plainText(response.content)
    }

    func segment(_ text: String, context: String?) async throws -> String? {
        let response = try await segmentationSessionValue().respond(
            to: AISegmentationPrompt.userMessage(text: text, context: context),
            options: GenerationOptions(temperature: 0.1)
        )
        return response.content
    }

    func analyzeSpeakerNames(_ context: String) async throws -> String? {
        let session = LanguageModelSession(
            instructions: Instructions { AISpeakerNameAnalysis.instructions }
        )
        let response = try await session.respond(to: context, options: GenerationOptions(temperature: 0.1))
        return response.content
    }

    func explainWord(_ word: String, sentence: String, outputLanguage: String) async throws -> String? {
        let response = try await explainSessionValue().respond(
            to: """
            选中的单词或短语：\(word)
            所在句子：\(sentence)

            请结合句子语境，用\(outputLanguage)处理：
            - 如果是单词，简洁解释它在这里的意思；
            - 如果是多个单词组成的短语，直接给出它在句中的自然译文。
            要求：只输出 1-2 句纯文本，不要 Markdown、编号或引号；
            词性明确时可用「词性. 」开头（仅限单词）；不要翻译整句。
            """,
            options: GenerationOptions(temperature: 0.3)
        )
        return AITextSanitizer.plainText(response.content)
    }

    // MARK: - 私有

    private func summarizeSessionValue() -> LanguageModelSession {
        if let summarizeSession { return summarizeSession }
        let session = LanguageModelSession(
            instructions: Instructions {
                AISummaryPrompt.system
            }
        )
        session.prewarm()
        summarizeSession = session
        return session
    }

    private func polishSessionValue() -> LanguageModelSession {
        if let polishSession { return polishSession }
        let session = LanguageModelSession(
            instructions: Instructions {
                "你是译文润色助手。输入文本已经是目标语言的译文。"
                "只改进表达，使其自然、口语化，必须保持输入文本的语言不变。"
                "绝对不要把译文翻译成其他语言，也不要把译文改写回原始语言。"
                "只输出润色后的纯文本：不要解释、引号、星号或任何格式符号。"
            }
        )
        session.prewarm()
        polishSession = session
        return session
    }

    private func segmentationSessionValue() -> LanguageModelSession {
        if let segmentationSession { return segmentationSession }
        let session = LanguageModelSession(
            instructions: Instructions {
                AISegmentationPrompt.system
            }
        )
        session.prewarm()
        segmentationSession = session
        return session
    }

    private func explainSessionValue() -> LanguageModelSession {
        if let explainSession { return explainSession }
        let session = LanguageModelSession(
            instructions: Instructions {
                "你是词典助手。用户会给出一个单词和它所在的句子，要求结合语境用指定语言解释该词。"
                "只输出简洁的纯文本释义，不要翻译整句，不要解释过程或格式符号。"
            }
        )
        session.prewarm()
        explainSession = session
        return session
    }
}

/// 苹果智能可用性检查（iOS 26+ 专用）
enum AppleIntelligenceSupport {
    static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static var unavailabilityReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.appleIntelligenceNotEnabled):
            return "系统未开启 Apple Intelligence"
        case .unavailable(.modelNotReady):
            return "模型尚未就绪，请稍后重试"
        default:
            return "当前设备或系统版本不支持 Apple Intelligence"
        }
    }
}
