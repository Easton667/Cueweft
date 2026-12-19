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
/// 会话由视图层 .translationTask(_:_:) 注入，
/// 由 SwiftUI 自动等待语言包就绪，无需手动处理下载。
@MainActor
final class TranslationService: TextTranslating {

    private struct PendingItem {
        let text: String
        let pair: TranslationLanguagePair
        var waiters: [CheckedContinuation<String?, Never>]
        var enqueuedAt = ContinuousClock().now

        func finish(_ value: String?) {
            for waiter in waiters { waiter.resume(returning: value) }
        }
    }

    // 只复用同一系统会话的短句。语言或模型切换时一并清空，不写入磁盘。
    private let recentTranslations: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 64
        return cache
    }()
    private var session: TranslationSession?
    private var sessionToken = 0
    private var requestedPair: TranslationLanguagePair?
    private static let pendingLimit = 48
    private var pendingItems: [PendingItem] = []
    /// 只合并已经排队的字幕，不额外等待凑批。空位表示本批已回填。
    private static let batchLimit = 6
    private var activeItems: [PendingItem?] = []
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
        recentTranslations.removeAllObjects()
        pendingItems.insert(contentsOf: activeItems.compactMap { $0 }, at: 0)
        activeItems.removeAll(keepingCapacity: true)
        while pendingItems.count > Self.pendingLimit {
            pendingItems.removeFirst().finish(nil)
        }
        let now = ContinuousClock().now
        for index in pendingItems.indices { pendingItems[index].enqueuedAt = now }
    }

    private func discardUnmatchedItems(for pair: TranslationLanguagePair) {
        pendingItems.removeAll { item in
            guard item.pair != pair else { return false }
            item.finish(nil)
            return true
        }
    }

    func translate(_ text: String, for pair: TranslationLanguagePair) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, requestedPair == nil || requestedPair == pair else { return nil }
        if let hit = recentTranslations.object(forKey: trimmed as NSString) { return hit as String }
        #if CUEWEFT_DIAGNOSTICS
        let started = ContinuousClock().now
        #endif
        let result: String? = await withCheckedContinuation { continuation in
            // 同批或上一批仍在翻译相同原文时，共用一次请求，保留每个气泡各自的回填。
            if let index = activeItems.firstIndex(where: { $0?.text == trimmed && $0?.pair == pair }),
               let item = activeItems[index], item.waiters.count < 8 {
                activeItems[index]?.waiters.append(continuation)
                return
            }
            if let index = pendingItems.firstIndex(where: { $0.text == trimmed && $0.pair == pair }),
               pendingItems[index].waiters.count < 8 {
                pendingItems[index].waiters.append(continuation)
                return
            }
            if pendingItems.count >= Self.pendingLimit {
                pendingItems.removeFirst().finish(nil)
            }
            pendingItems.append(PendingItem(text: trimmed, pair: pair, waiters: [continuation]))
            scheduleExpiryIfNeeded()
            processNextIfIdle()
        }
        #if CUEWEFT_DIAGNOSTICS
        if let result, !result.isEmpty { CaptionTimings.translated(since: started) }
        #endif
        return result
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
            pendingItems.removeFirst().finish(nil)
        }
        scheduleExpiryIfNeeded()
    }

    private func processNextIfIdle() {
        guard worker == nil, let session, !pendingItems.isEmpty else { return }
        let token = sessionToken
        worker = Task { [weak self] in
            guard let self, self.sessionToken == token else { return }
            while !self.pendingItems.isEmpty {
                let count = min(Self.batchLimit, self.pendingItems.count)
                for item in self.pendingItems.prefix(count) { self.activeItems.append(item) }
                self.pendingItems.removeFirst(count)
                if count == 1 {
                    await self.translateRemaining(using: session, token: token)
                } else {
                    await self.translateBatch(using: session, token: token)
                }
                guard self.sessionToken == token else { return }
                self.activeItems.removeAll(keepingCapacity: true)
            }
            self.worker = nil
        }
    }

    private func translateBatch(using session: TranslationSession, token: Int) async {
        guard token == sessionToken else { return }
        let requests = activeItems.enumerated().compactMap { index, item -> TranslationSession.Request? in
            guard let item else { return nil }
            return TranslationSession.Request(sourceText: item.text, clientIdentifier: String(index))
        }
        do {
            for try await response in session.translate(batch: requests) {
                guard token == sessionToken else { return }
                guard let id = response.clientIdentifier, let index = Int(id),
                      activeItems.indices.contains(index) else { continue }
                completeItem(at: index, with: response.targetText)
            }
        } catch {
            guard token == sessionToken else { return }
            if !isRetryable(error) {
                for index in activeItems.indices { completeItem(at: index, with: nil) }
                return
            }
        }
        await translateRemaining(using: session, token: token)
    }

    /// 单句直接翻译。批量返回不完整或临时失败时，只补发尚未完成的句子。
    private func translateRemaining(using session: TranslationSession, token: Int) async {
        guard token == sessionToken else { return }
        for index in activeItems.indices {
            guard let item = activeItems[index] else { continue }
            let result = await performTranslation(item.text, using: session, token: token)
            guard token == sessionToken else { return }
            completeItem(at: index, with: result)
        }
    }

    private func completeItem(at index: Int, with result: String?) {
        guard let item = activeItems[index] else { return }
        activeItems[index] = nil
        if let result, !result.isEmpty, item.text.utf8.count <= 512, result.utf8.count <= 1024 {
            recentTranslations.setObject(result as NSString, forKey: item.text as NSString)
        }
        item.finish(result)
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
