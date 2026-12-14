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
        let text: String
        let pair: TranslationLanguagePair
        let continuation: CheckedContinuation<String?, Never>
        var enqueuedAt = ContinuousClock().now
    }

    private var session: TranslationSession?
    private var sessionToken = 0
    private var requestedPair: TranslationLanguagePair?
    private static let pendingLimit = 48
    private var pendingItems: [PendingItem] = []
    private var activeItem: PendingItem?
    private var worker: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?

    func setLanguagePair(source: Locale.Language, target: Locale.Language) {
        let pair = TranslationLanguagePair(source: source, target: target)
        guard requestedPair != pair else { return }
        requestedPair = pair
        if session != nil { releaseSession() }
        discardUnmatchedItems(for: pair)
        scheduleExpiryIfNeeded()
    }

    @discardableResult
    func attach(session: TranslationSession) -> Int {
        let pair = TranslationLanguagePair(
            source: session.sourceLanguage ?? requestedPair?.source ?? Locale.Language(identifier: "en"),
            target: session.targetLanguage ?? requestedPair?.target ?? Locale.Language(identifier: "en")
        )
        if self.session != nil { releaseSession() }
        expiryTask?.cancel()
        expiryTask = nil
        sessionToken += 1
        self.session = session
        requestedPair = pair
        discardUnmatchedItems(for: pair)
        processNextIfIdle()
        return sessionToken
    }

    func detach(token: Int) {
        guard token == sessionToken, session != nil else { return }
        releaseSession()
        scheduleExpiryIfNeeded()
    }

    /// 旧任务可能延迟返回。先作废令牌，将尚未回填的请求交回队列。
    private func releaseSession() {
        sessionToken += 1
        worker?.cancel()
        worker = nil
        session?.cancel()
        session = nil
        if let activeItem {
            pendingItems.insert(activeItem, at: 0)
            self.activeItem = nil
        }
        if pendingItems.count > Self.pendingLimit {
            pendingItems.removeFirst().continuation.resume(returning: nil)
        }
        let now = ContinuousClock().now
        for index in pendingItems.indices { pendingItems[index].enqueuedAt = now }
    }

    private func discardUnmatchedItems(for pair: TranslationLanguagePair) {
        pendingItems.removeAll { item in
            guard item.pair != pair else { return false }
            item.continuation.resume(returning: nil)
            return true
        }
    }

    func translate(_ text: String, for pair: TranslationLanguagePair) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, requestedPair == nil || requestedPair == pair else { return nil }
        return await withCheckedContinuation { continuation in
            if pendingItems.count >= Self.pendingLimit {
                pendingItems.removeFirst().continuation.resume(returning: nil)
            }
            pendingItems.append(PendingItem(text: trimmed, pair: pair, continuation: continuation))
            scheduleExpiryIfNeeded()
            processNextIfIdle()
        }
    }

    /// 等待 SwiftUI 注入会话期间，整条队列只保留一个计时任务。
    private func scheduleExpiryIfNeeded() {
        guard session == nil, expiryTask == nil, let first = pendingItems.first else { return }
        let deadline = first.enqueuedAt.advanced(by: .seconds(20))
        expiryTask = Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard let self, !Task.isCancelled else { return }
            self.expiryTask = nil
            self.expireWaitingItems()
        }
    }

    private func expireWaitingItems() {
        guard session == nil else { return }
        let now = ContinuousClock().now
        while let first = pendingItems.first, first.enqueuedAt.duration(to: now) >= .seconds(20) {
            pendingItems.removeFirst().continuation.resume(returning: nil)
        }
        scheduleExpiryIfNeeded()
    }

    private func processNextIfIdle() {
        guard worker == nil, let session, !pendingItems.isEmpty else { return }
        let token = sessionToken
        worker = Task { [weak self] in
            guard let self, self.sessionToken == token else { return }
            while !self.pendingItems.isEmpty {
                let item = self.pendingItems.removeFirst()
                self.activeItem = item
                let result = await self.performTranslation(item.text, using: session, token: token)
                guard self.sessionToken == token else { return }
                self.activeItem = nil
                item.continuation.resume(returning: result)
            }
            self.worker = nil
        }
    }

    /// 只有旧会话仍有效时，才重试系统翻译的临时错误。
    private func performTranslation(_ text: String, using session: TranslationSession, token: Int) async -> String? {
        do {
            return try await session.translate(text).targetText
        } catch {
            guard !Task.isCancelled, token == sessionToken, isRetryable(error) else { return nil }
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
