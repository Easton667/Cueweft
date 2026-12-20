import Foundation
import SwiftUI
import Translation

extension LiveSessionViewModel {
    func clearSegments() {
        speechRecognizer.discardPreview()
        resetSpeakerNameAnalysis()
        resetPendingBuffer()
        segments = []
        failedTranslationIDs.removeAll()
        if state == .listening {
            for task in translationTasks.values { task.cancel() }
        }
        translationTasks.removeAll()
        translationStarts = CaptionTranslationStarts()
        translationIDsInFlight.removeAll()
        resetPartialPreview()
        // 识别器和说话人时间轴仍以本次录制开始为零点。
        if state == .listening { updateVisuals(original: livePlaceholderText, translated: nil) }
    }

    /// AI 润色结果回填到对应字幕片段
    func applyPolishedText(_ text: String, to segmentID: UUID, in recordingID: UUID) {
        if sessionID == recordingID, let index = segments.lastIndex(where: { $0.id == segmentID }) {
            if segments[index].displayTranslatedText != text {
                translationStarts.record(segmentID)
            }
            segments[index].polishedText = text
        }
        transcriptStore.updateSegment(segmentID, in: recordingID) { $0.polishedText = text }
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

    func handleFinalSegment(_ text: String, startTime: TimeInterval, duration: TimeInterval) {
        // 系统识别定稿后，已完整的句子可直接翻译。
        resetPartialPreview()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.containsSpeechContent(trimmed) else { return }

        // 暂停时落下已识别的尾句，实时气泡继续保持暂停提示。
        let chunk = PendingSpeechChunk(text: trimmed, startTime: startTime, duration: duration)
        guard !isRecognitionPaused, aiService.isAvailable else {
            // 暂停或切换引擎时，先按原顺序取出仍在等待 AI 的前文。
            if !pendingChunks.isEmpty { flushPendingBuffer() }
            commitSentences(CaptionText.sentences(in: trimmed), from: [chunk])
            return
        }
        if pendingChunks.isEmpty, Self.endsWithSentenceMark(trimmed) {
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
        let sendNow = pendingChunks.count >= 4 || Self.endsWithSentenceMark(pendingText)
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
        let chunks = pendingChunks
        guard let batchID = chunks.first?.id else {
            isSegmentingPending = false
            return
        }
        let original = pendingText
        let context = recentSegmentContext.isEmpty ? nil : recentSegmentContext.joined(separator: "\n")
        segmentationDeadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard let self, !Task.isCancelled, self.pendingChunks.first?.id == batchID else { return }
            self.segmentationTask?.cancel()
            self.finishPendingSegmentation(chunks, sentences: nil, original: original)
        }

        let sentences = await aiService.segmentSentences(original, context: context)
        guard !Task.isCancelled else { return }
        finishPendingSegmentation(chunks, sentences: sentences, original: original)
    }

    private func finishPendingSegmentation(_ chunks: [PendingSpeechChunk], sentences: [String]?, original: String) {
        // 超时兜底、清空或停止后，旧模型响应不可移走下一批字幕。
        guard isSegmentingPending, !chunks.isEmpty, pendingChunks.count >= chunks.count,
              pendingChunks.first?.id == chunks.first?.id else { return }
        segmentationDeadlineTask?.cancel()
        segmentationDeadlineTask = nil
        segmentationTask = nil
        isSegmentingPending = false

        pendingChunks.removeFirst(chunks.count)
        pendingText = CaptionText.join(pendingChunks.map(\.text))
        commitSentences(sentences ?? CaptionText.sentences(in: original), from: chunks)
        schedulePendingSegmentation()
    }

    /// 停止或暂停时直接按标点落库，避免等待 AI 导致字幕丢失。
    func flushPendingBuffer() {
        let chunks = takePendingChunks()
        guard !chunks.isEmpty else { return }
        commitSentences(CaptionText.sentences(in: CaptionText.join(chunks.map(\.text))), from: chunks)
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
    private func commitSentences(_ sentences: [String], from chunks: [PendingSpeechChunk]) {
        let timings = sentenceTimings(for: sentences, chunks: chunks)
        var batch: [CaptionSegment] = []
        for (sentence, timing) in zip(sentences, timings) {
            let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.containsSpeechContent(text) else { continue }
            let speaker = settings.speakerDiarizationExperiment
                ? speakerDiarization.speaker(for: timing.start, duration: timing.duration)
                : nil
            batch.append(CaptionSegment(
                originalText: text, startTime: timing.start, duration: timing.duration, speaker: speaker
            ))
        }
        guard let latest = batch.last else { return }
        segments.append(contentsOf: batch)
        recentSegmentContext.append(contentsOf: batch.suffix(3).map(\.originalText))
        if recentSegmentContext.count > 3 {
            recentSegmentContext.removeFirst(recentSegmentContext.count - 3)
        }
        updateVisuals(original: liveDisplayText.isEmpty ? latest.originalText : liveDisplayText, translated: nil)
        for segment in batch { requestTranslation(for: segment) }
        scheduleSpeakerNameAnalysis()
    }

    private static func endsWithSentenceMark(_ text: String) -> Bool {
        let closingMarks = CharacterSet(charactersIn: "\"'”’」』》）)]}")
        let sentence = text.trimmingCharacters(in: closingMarks)
        return sentence.last.map { ".。！？!?…।॥؟".contains($0) } ?? false
    }

    /// 将分句位置映射到识别器提供的音频范围。单个识别片段内按字数估算。
    private func sentenceTimings(
        for sentences: [String], chunks: [PendingSpeechChunk]
    ) -> [(start: TimeInterval, duration: TimeInterval)] {
        if sentences.count == 1, chunks.count == 1, let only = chunks.first {
            return [(only.startTime, only.duration)]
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

    func retryTranslation(for segment: CaptionSegment) {
        guard segments.contains(where: { $0.id == segment.id }) else { return }
        requestTranslation(for: segment)
    }

    /// 自动翻译和手动重试走同一路径，只把结果回填到原有会话和字幕。
    private func requestTranslation(for segment: CaptionSegment) {
        let segmentID = segment.id
        guard settings.realtimeTranslationEnabled, translationIDsInFlight.insert(segmentID).inserted else { return }
        failedTranslationIDs.remove(segmentID)

        let recordingID = sessionID
        let pair = TranslationLanguagePair(
            source: Locale.Language(identifier: sourceIdentifier),
            target: Locale.Language(identifier: targetIdentifier)
        )
        translationTasks[segmentID] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                self.translationTasks.removeValue(forKey: segmentID)
                self.translationIDsInFlight.remove(segmentID)
            }
            let result = await self.translationService.translate(segment.originalText, for: pair)
            guard !Task.isCancelled else { return }
            self.applyTranslation(result, to: segment, in: recordingID)
        }
    }

    private func applyTranslation(_ text: String?, to segment: CaptionSegment, in recordingID: UUID) {
        let index = sessionID == recordingID ? segments.lastIndex(where: { $0.id == segment.id }) : nil
        guard let text, !text.isEmpty else {
            if index != nil { failedTranslationIDs.insert(segment.id) }
            return
        }
        if let index {
            if segments[index].polishedText == nil, segments[index].translatedText != text {
                translationStarts.record(segment.id)
            }
            segments[index].translatedText = text
            failedTranslationIDs.remove(segment.id)
            if index == segments.count - 1, liveDisplayText.isEmpty, !isRecognitionPaused {
                updateVisuals(original: segment.originalText, translated: text)
            }
        }
        transcriptStore.updateSegment(segment.id, in: recordingID) { $0.translatedText = text }
    }
}
