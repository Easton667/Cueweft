import Foundation
import Translation

struct TranslationLanguagePair: Equatable {
    let source: Locale.Language
    let target: Locale.Language
}

/// 文本翻译能力抽象，便于二次开发时替换为其他翻译引擎（如在线 API）。
@MainActor
protocol TextTranslating: AnyObject {
    /// 设定翻译语言对
    func setLanguagePair(source: Locale.Language, target: Locale.Language)
    /// 接入由 SwiftUI translationTask 提供的系统翻译会话，返回会话令牌
    @discardableResult
    func attach(session: TranslationSession) -> Int
    /// 会话结束（translationTask 被取消）时释放；令牌不匹配说明已换成新会话
    func detach(token: Int)
    /// 翻译单条文本；失败时返回 nil（界面回退为仅显示原文）
    func translate(_ text: String, for pair: TranslationLanguagePair) async -> String?
}

/// 基于系统 Translation 框架的实现。
/// 会话由视图层 .translationTask(source:target:) 注入，
/// 由 SwiftUI 自动等待语言包就绪，无需手动处理下载。
@MainActor
final class TranslationService: TextTranslating {

    private struct PendingItem {
        let id: UUID
        let text: String
        let pair: TranslationLanguagePair
        let continuation: CheckedContinuation<String?, Never>
    }

    private var session: TranslationSession?
    private var sessionToken = 0
    private var requestedPair: TranslationLanguagePair?
    private var attachedPair: TranslationLanguagePair?
    private static let pendingLimit = 48
    private var pendingItems: [PendingItem] = []
    private var waitTimeouts: [UUID: Task<Void, Never>] = [:]
    private var isProcessing = false

    func setLanguagePair(source: Locale.Language, target: Locale.Language) {
        let pair = TranslationLanguagePair(source: source, target: target)
        guard requestedPair != pair else { return }
        requestedPair = pair
        // 相同语言对继续复用现有会话；只有真正切换语言时才等待新会话。
        if let attachedPair, attachedPair != pair {
            session?.cancel()
            session = nil
            self.attachedPair = nil
            for item in pendingItems {
                scheduleWaitTimeout(for: item.id)
            }
        }
    }

    @discardableResult
    func attach(session: TranslationSession) -> Int {
        sessionToken += 1
        let token = sessionToken
        let pair = TranslationLanguagePair(
            source: session.sourceLanguage ?? requestedPair?.source ?? Locale.Language(identifier: "en"),
            target: session.targetLanguage ?? requestedPair?.target ?? Locale.Language(identifier: "en")
        )
        if let attachedPair, attachedPair != pair {
            self.session?.cancel()
        }
        self.session = session
        attachedPair = pair
        requestedPair = pair
        processNextIfIdle()
        return token
    }

    func detach(token: Int) {
        guard token == sessionToken else { return }
        session = nil
        attachedPair = nil
        for item in pendingItems {
            scheduleWaitTimeout(for: item.id)
        }
    }

    func translate(_ text: String, for pair: TranslationLanguagePair) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            let id = UUID()
            // 下载语言包或翻译变慢时，为最新字幕留出空间。被移除的译文可手动重试。
            if pendingItems.count >= Self.pendingLimit, let oldest = pendingItems.first {
                expireWaitingItem(oldest.id)
            }
            pendingItems.append(PendingItem(id: id, text: trimmed, pair: pair, continuation: continuation))
            scheduleWaitTimeout(for: id)
            processNextIfIdle()
        }
    }

    /// 翻译会话由 SwiftUI 在视图出现后异步注入；首次识别往往早于注入完成，
    /// 因此先排队等待会话，而不是立即判定翻译失败。
    private func scheduleWaitTimeout(for id: UUID) {
        guard session == nil else { return }
        waitTimeouts[id]?.cancel()
        waitTimeouts[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self?.expireWaitingItem(id)
        }
    }

    private func expireWaitingItem(_ id: UUID) {
        waitTimeouts.removeValue(forKey: id)?.cancel()
        guard let index = pendingItems.firstIndex(where: { $0.id == id }) else { return }
        let item = pendingItems.remove(at: index)
        item.continuation.resume(returning: nil)
    }

    /// 串行处理队列，保证译文回填顺序与原文顺序一致
    private func processNextIfIdle() {
        guard !isProcessing, session != nil, !pendingItems.isEmpty else { return }
        isProcessing = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isProcessing = false }
            while let session = self.session, !self.pendingItems.isEmpty {
                let item = self.pendingItems.removeFirst()
                self.waitTimeouts.removeValue(forKey: item.id)?.cancel()
                guard self.attachedPair == item.pair else {
                    item.continuation.resume(returning: nil)
                    continue
                }
                let token = self.sessionToken
                let translated = await self.performTranslation(item.text, using: session, token: token)
                item.continuation.resume(returning: translated)
            }
        }
    }

    /// 只有旧会话仍有效时，才重试系统翻译的临时错误。
    private func performTranslation(_ text: String, using session: TranslationSession, token: Int) async -> String? {
        do {
            return try await session.translate(text).targetText
        } catch {
            guard isRetryable(error) else { return nil }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, token == sessionToken, self.session != nil else { return nil }
            return try? await session.translate(text).targetText
        }
    }

    private func isRetryable(_ error: Error) -> Bool {
        switch error {
        case TranslationError.internalError:
            return true
        default:
            return false
        }
    }
}
