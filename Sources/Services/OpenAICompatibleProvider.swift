import Foundation

/// 自定义 AI API（OpenAI 兼容 Chat Completions 接口，兼容各类本地/在线模型服务）
@MainActor
final class OpenAICompatibleProvider: TextAIProviding {

    struct Config {
        let endpoint: String
        let apiKey: String
        let model: String
    }

    private let config: Config
    private let canSendCaptions: @MainActor () -> Bool

    init(config: Config, canSendCaptions: @escaping @MainActor () -> Bool) {
        self.config = config
        self.canSendCaptions = canSendCaptions
    }

    func summarize(_ text: String) async throws -> String? {
        let result = try await chat(system: AISummaryPrompt.system, user: text, temperature: 0.1)
        return AITextSanitizer.plainText(result ?? "")
    }

    func polish(_ text: String, targetLanguage: String) async throws -> String? {
        let system = """
        你是译文润色助手。输入文本已经是\(targetLanguage)译文。
        请只把表达改得更自然、口语化，必须保持\(targetLanguage)，严禁翻译成其他语言，严禁改写回原始语言。
        只输出润色后的纯文本，不要解释、引号、星号或任何格式符号。
        """
        let result = try await chat(system: system, user: text)
        return AITextSanitizer.plainText(result ?? "")
    }

    func segment(_ text: String, context: String?, smart: Bool) async throws -> String? {
        try await chat(
            system: AISegmentationPrompt.system + (smart ? "\n" + AISegmentationPrompt.decision : ""),
            user: AISegmentationPrompt.userMessage(text: text, context: context),
            temperature: 0.1
        )
    }

    func contextualTranslation(_ prompt: String) async throws -> String? {
        try await chat(system: AISegmentationPrompt.contextual, user: prompt, temperature: 0.1)
    }

    func analyzeSpeakerNames(_ context: String) async throws -> String? {
        try await chat(system: AISpeakerNameAnalysis.instructions, user: context, temperature: 0.1)
    }

    func explainWord(_ word: String, sentence: String, outputLanguage: String) async throws -> String? {
        let system = """
        你是词典与翻译助手。用户会给出一个单词或短语，以及它所在的句子。
        如果是单词，结合语境用\(outputLanguage)简明解释它的意思；
        如果是多个单词组成的短语，直接给出该短语在句中的自然\(outputLanguage)译文。
        只输出 1-2 句纯文本，不要 Markdown、编号或引号；词性明确时可用「词性. 」开头（仅限单词）。
        不要翻译整句。
        """
        let user = """
        选中的单词或短语：\(word)
        所在句子：\(sentence)
        """
        let result = try await chat(system: system, user: user, temperature: 0.3)
        return AITextSanitizer.plainText(result ?? "")
    }

    // MARK: - 私有

    private func chat(system: String, user: String, temperature: Double = 0.3) async throws -> String? {
        guard let url = URL(string: config.endpoint) else { return nil }

        struct ChatMessage: Encodable {
            let role: String
            let content: String
        }
        struct ChatRequestBody: Encodable {
            let model: String
            let messages: [ChatMessage]
            let temperature: Double
        }
        struct ChatResponseBody: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let content: String
                }
                let message: Message
            }
            let choices: [Choice]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.apiKey.isEmpty {
            request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body = ChatRequestBody(
            model: config.model.isEmpty ? "gpt-4o-mini" : config.model,
            messages: [
                ChatMessage(role: "system", content: system),
                ChatMessage(role: "user", content: user),
            ],
            temperature: temperature
        )
        request.httpBody = try JSONEncoder().encode(body)

        try Task.checkCancellation()
        guard canSendCaptions() else { throw URLError(.cancelled) }
        let (data, response) = try await URLSession.shared.data(for: request, delegate: APIRequestDelegate())
        try Task.checkCancellation()
        guard canSendCaptions() else { throw URLError(.cancelled) }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let decoded = try JSONDecoder().decode(ChatResponseBody.self, from: data)
        let content = decoded.choices.first?.message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return (content?.isEmpty ?? true) ? nil : content
    }
}
/// 授权绑定到用户填写的地址，每次请求直接使用该地址。
private final class APIRequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
