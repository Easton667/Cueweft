import Foundation
import Translation

struct TranslationLanguagePair: Equatable {
    let source: Locale.Language
    let target: Locale.Language
}

/// 文本翻译能力抽象，便于二次开发时替换为其他翻译引擎（如在线 API）。
@MainActor
protocol TextTranslating: AnyObject {
    /// 已就绪的翻译引擎长时间没有返回时，请求重新创建 SwiftUI 会话。
    var onSessionStalled: (() -> Void)? { get set }
    /// 设定翻译语言对
    func setLanguagePair(source: Locale.Language, target: Locale.Language)
    /// 接入由 SwiftUI translationTask 提供的系统翻译会话，返回会话令牌
    @discardableResult
    func attach(session: TranslationSession, for pair: TranslationLanguagePair) -> Int?
    /// 会话结束（translationTask 被取消）时释放；令牌不匹配说明已换成新会话
    func detach(token: Int)
    /// 翻译单条文本；失败时返回 nil（界面回退为仅显示原文）
    func translate(_ text: String, for pair: TranslationLanguagePair, contextual: Bool) async -> String?
}

/// 基于系统 Translation 框架的实现。
/// 会话由视图层 .translationTask(_:_:) 注入，
/// 由 SwiftUI 自动等待语言包就绪，无需手动处理下载。
@MainActor
final class TranslationService: TextTranslating {

    private struct PendingItem {
        let text: String
        let pair: TranslationLanguagePair
        let contextual: Bool
        var waiters: [UUID: CheckedContinuation<String?, Never>]
        var enqueuedAt = ContinuousClock().now

        func finish(_ value: String?) {
            for waiter in waiters.values { waiter.resume(returning: value) }
        }
    }

    // 只复用同一系统会话的短句。语言或模型切换时一并清空，不写入磁盘。
    private let recentTranslations: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 64
        return cache
    }()
    var onSessionStalled: (() -> Void)?
    private var progressTask: Task<Void, Never>?
    private var sessionHasResponded = false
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
    func attach(session: TranslationSession, for pair: TranslationLanguagePair) -> Int? {
        // 使用创建会话时的语言对。旧任务迟到时不能取消已经接入的新会话。
        guard !Task.isCancelled, requestedPair == nil || requestedPair == pair else { return nil }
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
        progressTask?.cancel()
        progressTask = nil
        sessionHasResponded = false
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

    func translate(_ text: String, for pair: TranslationLanguagePair, contextual: Bool = false) async -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !trimmed.isEmpty, requestedPair == nil || requestedPair == pair else { return nil }
        if pair.source == pair.target { return trimmed }
        if !contextual, let hit = recentTranslations.object(forKey: trimmed as NSString) { return hit as String }
        #if CUEWEFT_DIAGNOSTICS
        let started = ContinuousClock().now
        #endif
        let id = UUID()
        let result: String? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                enqueue(trimmed, for: pair, id: id, contextual: contextual, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(id) }
        }
        #if CUEWEFT_DIAGNOSTICS
        if let result, !result.isEmpty { CaptionTimings.translated(since: started) }
        #endif
        return result
    }

    private func enqueue(
        _ text: String, for pair: TranslationLanguagePair, id: UUID, contextual: Bool,
        continuation: CheckedContinuation<String?, Never>
    ) {
        // 同一原文可以供多个气泡等待，取消某个气泡时不影响其他气泡。
        if !contextual, let index = activeItems.firstIndex(where: { $0?.contextual == false && $0?.text == text && $0?.pair == pair }),
           let item = activeItems[index], item.waiters.count < 8 {
            activeItems[index]?.waiters[id] = continuation
            return
        }
        if !contextual, let index = pendingItems.firstIndex(where: { !$0.contextual && $0.text == text && $0.pair == pair }),
           pendingItems[index].waiters.count < 8 {
            pendingItems[index].waiters[id] = continuation
            return
        }
        if pendingItems.count >= Self.pendingLimit { pendingItems.removeFirst().finish(nil) }
        pendingItems.append(PendingItem(text: text, pair: pair, contextual: contextual, waiters: [id: continuation]))
        scheduleExpiryIfNeeded()
        processNextIfIdle()
    }

    private func cancelWaiter(_ id: UUID) {
        for index in pendingItems.indices {
            guard let waiter = pendingItems[index].waiters.removeValue(forKey: id) else { continue }
            if pendingItems[index].waiters.isEmpty { pendingItems.remove(at: index) }
            waiter.resume(returning: nil)
            return
        }
        for index in activeItems.indices {
            guard let waiter = activeItems[index]?.waiters.removeValue(forKey: id) else { continue }
            if activeItems[index]?.waiters.isEmpty == true { activeItems[index] = nil }
            waiter.resume(returning: nil)
            return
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
            pendingItems.removeFirst().finish(nil)
        }
        scheduleExpiryIfNeeded()
    }

    // 从最后一次实际回包重新计时。首次安装语言包时不打断系统下载或授权。
    private func monitorProgress(token: Int) {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, !Task.isCancelled, self.sessionToken == token,
                  let pair = self.requestedPair else { return }
            if !self.sessionHasResponded {
                let status = await LanguageAvailability().status(from: pair.source, to: pair.target)
                guard !Task.isCancelled, self.sessionToken == token else { return }
                if status == .supported {
                    self.monitorProgress(token: token)
                    return
                }
            }
            // 只将本批未返回的字幕标记为可重试，排队的字幕交给新会话。
            for index in self.activeItems.indices { self.completeItem(at: index, with: nil) }
            self.releaseSession()
            self.scheduleExpiryIfNeeded()
            self.onSessionStalled?()
        }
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
                self.monitorProgress(token: token)
                if count == 1 {
                    await self.translateRemaining(using: session, token: token)
                } else {
                    await self.translateBatch(using: session, token: token)
                }
                guard self.sessionToken == token else { return }
                self.progressTask?.cancel()
                self.progressTask = nil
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
        if result != nil {
            sessionHasResponded = true
            monitorProgress(token: sessionToken)
        }
        if !item.contextual, let result, !result.isEmpty, item.text.utf8.count <= 512, result.utf8.count <= 1024 {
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
