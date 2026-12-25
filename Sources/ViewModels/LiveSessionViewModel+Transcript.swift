import Foundation
import SwiftUI
import Translation

extension LiveSessionViewModel {
    func clearSegments() {
        speechRecognizer.discardPreview()
        resetSpeakerNameAnalysis()
        resetPendingBuffer()
        conversation.reset()
        clearCaptionRows()
        if state == .listening {
            for task in translationTasks.values { task.cancel() }
        }
        translationTasks.removeAll()
        resetPartialPreview()
        // 识别器和说话人时间轴仍以本次录制开始为零点。
        if state == .listening { updateVisuals(original: livePlaceholderText, translated: nil) }
    }

    /// AI 润色结果回填到对应字幕片段
    func applyPolishedText(_ text: String, to segmentID: UUID, original: String, in recordingID: UUID) {
        if sessionID == recordingID, let index = segments.lastIndex(where: { $0.id == segmentID }) {
            guard segments[index].originalText == original else { return }
            segments[index].translation.polish(text)
        }
        transcriptStore.updateSegment(segmentID, in: recordingID) { if $0.originalText == original { $0.polishedText = text } }
    }

    /// 接入 SwiftUI translationTask 提供的系统翻译会话
    /// 保持 translationTask 的 action 存活：TranslationSession 只在 action 执行期间有效，
    /// 提前返回后再用旧 session 翻译属于未定义行为，可能出现闪退。
    func keepTranslationSessionAlive(_ session: TranslationSession, for pair: TranslationLanguagePair) async {
        guard let token = translationService.attach(session: session, for: pair) else { return }
        defer { translationService.detach(token: token) }
        // 仅在 SwiftUI 取消任务时结束会话，空闲期间无需定时唤醒。
        let lifetime = AsyncStream<Void>.makeStream()
        defer { lifetime.continuation.finish() }
        for await _ in lifetime.stream { }
    }

    /// 识别突发时合并同一时间窗内的更新，第一条和最后一条都能显示。
    func publishPartialText(_ text: String) {
        guard Self.containsSpeechContent(text) else {
            resetPartialPreview()
            return
        }
        guard latestPartialText != text else { return }
        latestPartialText = text
        guard partialThrottleTask == nil else { return }
        let now = ContinuousClock().now
        let deadline = lastPartialPublish?.advanced(by: .milliseconds(60)) ?? now
        guard now < deadline else {
            sendLatestPartial()
            return
        }

        // 一个时间窗只安排一次补发，后续识别结果直接替换待发文本。
        partialThrottleTask = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard let self, !Task.isCancelled else { return }
            self.partialThrottleTask = nil
            self.sendLatestPartial()
        }
    }

    private func sendLatestPartial() {
        guard !latestPartialText.isEmpty, livePartialText != latestPartialText else { return }
        lastPartialPublish = ContinuousClock().now
        livePartialText = latestPartialText
        pushPartialUpdate(liveDisplayText)
    }

    /// 清空实时预览并取消未执行的节流补发
    func resetPartialPreview() {
        partialThrottleTask?.cancel()
        partialThrottleTask = nil
        lastPartialPublish = nil
        latestPartialText = ""
        livePartialText = ""
    }

    /// 识别器在静音处可能只给出断句符号。含文字或数字的句子保留完整标点。
    private static func containsSpeechContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    func handleFinalSegment(_ text: String, startTime: TimeInterval, duration: TimeInterval, words: [SpeechWordTiming]) {
        // 系统识别定稿后，已完整的句子可直接翻译。
        resetPartialPreview()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.containsSpeechContent(trimmed) else { return }

        // 暂停时落下已识别的尾句，实时气泡继续保持暂停提示。
        let chunk = PendingSpeechChunk(text: trimmed, startTime: startTime, duration: duration, words: words)
        guard !isRecognitionPaused, aiService.isAvailable else {
            // 暂停或切换引擎时，先按原顺序取出仍在等待 AI 的前文。
            if !pendingChunks.isEmpty { flushPendingBuffer() }
            commitSentences(CaptionText.sentences(in: trimmed), from: [chunk])
            return
        }
        // 已有前文时，系统补上的句号也需要参与语义判断。
        let needsDecision = settings.smartTurnsEnabled && (
            !segments.isEmpty || continuation != nil || trimmed.count > 60 || CaptionText.sentences(in: trimmed).count > 1
        )
        if pendingChunks.isEmpty, !needsDecision, Self.endsWithSentenceMark(trimmed) {
            commitSentences(CaptionText.sentences(in: trimmed), from: [chunk])
            return
        }

        pendingChunks.append(chunk)
        pendingText = CaptionText.join(pendingChunks.map(\.text))
        updateVisuals(original: trimmed, translated: nil)
        schedulePendingSegmentation()
    }

    // MARK: - AI 分段

    /// 还在等断句时合并新文本，送出请求后只在取消或收尾时作废。
    private func schedulePendingSegmentation() {
        guard let first = pendingChunks.first, !isSegmentingPending else { return }
        guard aiService.isAvailable else {
            flushPendingBuffer()
            return
        }

        // 从最早一条开始计时。连续到达的新片段和上一批 AI 耗时都计入等待窗口。
        let deadline = first.receivedAt.advanced(by: .milliseconds(120))
        let sendNow = settings.smartTurnsEnabled || pendingChunks.count >= 4 || Self.endsWithSentenceMark(pendingText)
        if !sendNow, segmentationTask != nil { return }
        segmentationTask?.cancel()
        segmentationTask = Task { [weak self] in
            if !sendNow, ContinuousClock().now < deadline {
                try? await ContinuousClock().sleep(until: deadline)
            }
            guard let self, !Task.isCancelled else { return }
            await self.segmentAndCommitPending()
        }
    }

    private func segmentAndCommitPending() async {
        isSegmentingPending = true
        let smart = settings.smartTurnsEnabled
        // 不将不同时间段或说话人的待处理发言预先拼在一起。
        let chunks = smart ? Array(pendingChunks.prefix(1)) : pendingChunks
        guard let batchID = chunks.first?.id else {
            isSegmentingPending = false
            return
        }
        let original = CaptionText.join(chunks.map(\.text))
        let context = segmentationContext
        let deadline = chunks[0].receivedAt.advanced(by: .milliseconds(smart ? 950 : 770))
        guard ContinuousClock().now < deadline else {
            finishPendingSegmentation(chunks, plan: nil, original: original)
            return
        }
        segmentationDeadlineTask = Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard let self, !Task.isCancelled, self.pendingChunks.first?.id == batchID else { return }
            self.segmentationTask?.cancel()
            self.finishPendingSegmentation(chunks, plan: nil, original: original)
        }

        let plan = await aiService.segmentSentences(original, context: context, smart: smart)
        guard !Task.isCancelled else { return }
        finishPendingSegmentation(chunks, plan: plan, original: original)
    }

    private func finishPendingSegmentation(_ chunks: [PendingSpeechChunk], plan: SegmentationPlan?, original: String) {
        // 超时兜底、清空或停止后，旧模型响应不可移走下一批字幕。
        guard isSegmentingPending, !chunks.isEmpty, pendingChunks.count >= chunks.count,
              pendingChunks.first?.id == chunks.first?.id else { return }
        segmentationDeadlineTask?.cancel()
        segmentationDeadlineTask = nil
        segmentationTask = nil
        isSegmentingPending = false

        pendingChunks.removeFirst(chunks.count)
        pendingText = CaptionText.join(pendingChunks.map(\.text))
        commitSentences(plan?.lines ?? CaptionText.sentences(in: original), from: chunks, plan: plan)
        schedulePendingSegmentation()
    }

    /// 停止或暂停时直接按标点落库，避免等待 AI 导致字幕丢失。
    func flushPendingBuffer() {
        let chunks = takePendingChunks()
        guard !chunks.isEmpty else { return }
        if settings.smartTurnsEnabled {
            for chunk in chunks { commitSentences(CaptionText.sentences(in: chunk.text), from: [chunk]) }
        } else {
            commitSentences(CaptionText.sentences(in: CaptionText.join(chunks.map(\.text))), from: chunks)
        }
    }

    func resetPendingBuffer() {
        _ = takePendingChunks()
        recentSegmentContext.removeAll()
    }

    private func takePendingChunks() -> [PendingSpeechChunk] {
        segmentationDeadlineTask?.cancel()
        segmentationDeadlineTask = nil
        segmentationTask?.cancel()
        segmentationTask = nil
        isSegmentingPending = false
        let chunks = pendingChunks
        pendingChunks.removeAll()
        pendingText = ""
        return chunks
    }

    /// 一次断句只发布一次列表变化，浮窗直接显示最新内容。
    private func commitSentences(_ sentences: [String], from chunks: [PendingSpeechChunk], plan: SegmentationPlan? = nil) {
        let timings = sentenceTimings(for: sentences, chunks: chunks)
        var batch: [LiveCaptionSegment] = []
        for (sentence, timing) in zip(sentences, timings) {
            let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.containsSpeechContent(text) else { continue }
            let speaker = settings.speakerDiarizationExperiment
                ? speakerDiarization.speaker(for: timing.start, duration: timing.duration)
                : nil
            batch.append(LiveCaptionSegment(CaptionSegment(
                originalText: text, startTime: timing.start, duration: timing.duration, speaker: speaker
            )))
        }
        guard !batch.isEmpty else { return }
        if settings.smartTurnsEnabled {
            appendSmart(batch, plan: plan)
        } else {
            // 基础模式仅复核 AI 在同一段音频内额外插入的换行，不跨识别结果续接。
            if chunks.count == 1, plan != nil { batch = repairAutomaticSplits(batch) }
            segments.append(contentsOf: batch)
            for segment in batch { requestTranslation(for: segment) }
        }
        recentSegmentContext = segments.suffix(3).map(\.originalText)
        guard let latest = segments.last else { return }
        updateVisuals(original: liveDisplayText.isEmpty ? latest.originalText : liveDisplayText, translated: nil)
        scheduleSpeakerNameAnalysis()
    }

    private static func endsWithSentenceMark(_ text: String) -> Bool {
        let closingMarks = CharacterSet(charactersIn: "\"'”’」』》）)]}")
        let sentence = text.trimmingCharacters(in: closingMarks)
        return sentence.last.map { ".。！？!?…।॥؟".contains($0) } ?? false
    }

    /// 优先保留词间真实停顿，只有词级时间不完整时才按字符位置估算。
    private func sentenceTimings(
        for sentences: [String], chunks: [PendingSpeechChunk]
    ) -> [(start: TimeInterval, duration: TimeInterval)] {
        if chunks.count == 1, let only = chunks.first {
            if !only.words.isEmpty {
                var offset = 0
                let times = sentences.compactMap { sentence -> (TimeInterval, TimeInterval)? in
                    let length = sentence.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
                    let range = offset..<(offset + length)
                    offset += length
                    guard let span = SpeechWordTiming.span(in: only.words, covering: range) else { return nil }
                    return (only.startTime + span.start, span.duration)
                }
                if times.count == sentences.count { return times }
            }
            if sentences.count == 1 { return [(only.startTime, only.duration)] }
        }
        // 断句可能调整空格，按可见文字在原识别文本中的顺序定位。
        let offsets = chunks.map(\.text).joined().enumerated().compactMap { offset, character in
            character.isWhitespace ? nil : offset
        }
        var consumed = 0
        return sentences.map { sentence in
            let count = sentence.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
            guard count > 0, consumed + count <= offsets.count else {
                return (chunks.last?.startTime ?? 0, 0)
            }
            let lower = offsets[consumed]
            consumed += count
            let upper = offsets[consumed - 1] + 1
            let start = timestamp(at: lower, in: chunks, isEnd: false)
            let end = timestamp(at: upper, in: chunks, isEnd: true)
            return (start, max(0, end - start))
        }
    }

    private func timestamp(at offset: Int, in chunks: [PendingSpeechChunk], isEnd: Bool) -> TimeInterval {
        var consumed = 0
        for chunk in chunks {
            let length = chunk.text.count
            guard length > 0 else { continue }
            let end = consumed + length
            if offset < end || (isEnd && offset == end) {
                return chunk.startTime + chunk.duration * Double(offset - consumed) / Double(length)
            }
            consumed = end
        }
        guard let last = chunks.last else { return 0 }
        return last.startTime + last.duration
    }

    func retryTranslation(for segment: LiveCaptionSegment) {
        guard segments.contains(where: { $0.translation === segment.translation }) else { return }
        requestTranslation(for: segment)
    }

    /// 自动翻译和手动重试走同一路径，只把结果回填到原有会话和字幕。
    func requestTranslation(for segment: LiveCaptionSegment, context: String = "", keeping previous: String? = nil) {
        let segmentID = segment.id
        guard settings.realtimeTranslationEnabled, translationTasks[segmentID] == nil else { return }
        segment.translation.begin(keeping: previous)
        let token = UUID()
        let contextID = conversation.contextID
        conversation.translationTokens[segmentID] = token
        let target = targetIdentifier
        let recordingID = sessionID
        let pair = TranslationLanguagePair(
            source: Locale.Language(identifier: sourceIdentifier),
            target: Locale.Language(identifier: targetIdentifier)
        )
        translationTasks[segmentID] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if self.conversation.translationTokens[segmentID] == token {
                    self.conversation.translationTokens.removeValue(forKey: segmentID)
                    self.translationTasks.removeValue(forKey: segmentID)
                    if self.state != .listening, self.translationTasks.isEmpty { self.objectWillChange.send() }
                }
            }
            let result = await self.translationService.translate(segment.originalText, for: pair, contextual: !context.isEmpty)
            guard !Task.isCancelled else { return }
            self.applyTranslation(result, to: segment, in: recordingID)
            // 先显示系统首译。只有语义分析指出歧义时才结合上下文校正，不写入逐句缓存。
            guard !context.isEmpty, let result, self.settings.smartTurnsEnabled,
                  self.conversation.contextID == contextID, self.sessionID == recordingID,
                  self.settings.realtimeTranslationEnabled, pair.source != pair.target,
                  let refined = await self.aiService.contextualTranslation(
                    text: segment.originalText, draft: result, context: context, target: target
                  ), !Task.isCancelled, self.conversation.contextID == contextID,
                  self.conversation.translationTokens[segmentID] == token,
                  self.settings.smartTurnsEnabled, self.settings.realtimeTranslationEnabled,
                  segment.translation.content.polished == nil else { return }
            self.applyTranslation(refined, to: segment, in: recordingID)
        }
    }

    private func applyTranslation(_ text: String?, to segment: LiveCaptionSegment, in recordingID: UUID) {
        segment.translation.complete(text)
        guard let text, !text.isEmpty else { return }
        if sessionID == recordingID, segments.last?.id == segment.id,
           liveDisplayText.isEmpty, !isRecognitionPaused {
            updateVisuals(original: segment.originalText, translated: segment.translation.content.text)
        }
        transcriptStore.updateSegment(segment.id, in: recordingID) {
            if $0.originalText == segment.originalText { $0.translatedText = text }
        }
    }
}
