import Foundation
import NaturalLanguage
import SwiftUI
import Translation

extension LiveSessionViewModel {
    func clearSegments() {
        resetSpeakerNameAnalysis()
        resetPendingBuffer()
        segments = []
        failedTranslationIDs.removeAll()
        resetPartialPreview()
        sessionStart = Date()
    }

    /// AI 润色结果回填到对应字幕片段
    func applyPolishedText(_ text: String, to segmentID: UUID, in recordingID: UUID) {
        if sessionID == recordingID, let index = segments.firstIndex(where: { $0.id == segmentID }) {
            segments[index].polishedText = text
        }
        transcriptStore.updateSegment(segmentID, in: recordingID) { $0.polishedText = text }
    }

    /// 接入 SwiftUI translationTask 提供的系统翻译会话
    /// 保持 translationTask 的 action 存活：TranslationSession 只在 action 执行期间有效，
    /// 提前返回后再用旧 session 翻译属于未定义行为，可能出现闪退。
    func keepTranslationSessionAlive(_ session: TranslationSession) async {
        let token = translationService.attach(session: session)
        defer { translationService.detach(token: token) }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// 以约 12Hz 的频率发布部分识别结果，避免高频刷新造成文字抖动；尾部补发保证文本不丢失
    func publishPartialText(_ text: String) {
        guard Self.containsSpeechContent(text) else {
            resetPartialPreview()
            return
        }
        latestPartialText = text
        let now = Date()
        let elapsed = now.timeIntervalSince(lastPartialPublish)
        if elapsed >= 0.08 {
            lastPartialPublish = now
            livePartialText = text
            pushPartialUpdate(text)
            return
        }
        partialThrottleTask?.cancel()
        let delay = UInt64((0.08 - elapsed) * 1_000_000_000)
        partialThrottleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, !self.latestPartialText.isEmpty else { return }
            self.lastPartialPublish = Date()
            self.livePartialText = self.latestPartialText
            self.pushPartialUpdate(self.latestPartialText)
        }
    }

    /// 清空实时预览并取消未执行的节流补发
    func resetPartialPreview() {
        partialThrottleTask?.cancel()
        partialThrottleTask = nil
        latestPartialText = ""
        livePartialText = ""
    }

    /// 识别器在静音处可能只给出断句符号。含文字或数字的句子保留完整标点。
    private static func containsSpeechContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    var captionLengthLimit: Int {
        let language = sourceIdentifier.split(separator: "-").first
        return language == "zh" || language == "ja" || language == "ko" ? 72 : 144
    }

    func handleFinalSegment(_ text: String, startTime: TimeInterval, duration: TimeInterval) {
        // 系统识别定稿后，已完整的句子可直接翻译。
        resetPartialPreview()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.containsSpeechContent(trimmed) else { return }

        // 暂停时落下已识别的尾句，实时气泡继续保持暂停提示。
        let chunk = PendingSpeechChunk(text: trimmed, startTime: startTime, duration: duration)
        guard !isRecognitionPaused, aiService.isAvailable else {
            commitSentences(Self.fallbackSegments(for: trimmed), from: [chunk])
            return
        }
        if pendingChunks.isEmpty, Self.endsWithSentenceMark(trimmed) {
            commitSentences(Self.fallbackSegments(for: trimmed), from: [chunk])
            return
        }

        pendingChunks.append(chunk)
        pendingText = pendingChunks.map(\.text).joined()
        updateVisuals(original: trimmed, translated: nil)
        schedulePendingSegmentation()
    }

    /// 把最终确定的句子落库，并异步回填译文
    private func appendCommittedSegment(_ text: String, startTime: TimeInterval, duration: TimeInterval) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.containsSpeechContent(trimmed) else { return }
        let speaker = settings.speakerDiarizationExperiment
            ? speakerDiarization.speaker(for: startTime, duration: duration)
            : nil
        let segment = CaptionSegment(originalText: trimmed, startTime: startTime, duration: duration, speaker: speaker)
        segments.append(segment)
        recentSegmentContext.append(trimmed)
        if recentSegmentContext.count > 3 {
            recentSegmentContext.removeFirst(recentSegmentContext.count - 3)
        }
        updateVisuals(original: trimmed, translated: nil)
        requestTranslation(for: segment)
        scheduleSpeakerNameAnalysis()
    }

    // MARK: - AI 分段

    /// 还在等断句时合并新文本，送出请求后只在取消或收尾时作废。
    private func schedulePendingSegmentation() {
        guard !pendingChunks.isEmpty, !isSegmentingPending else { return }
        guard aiService.isAvailable else {
            flushPendingBuffer()
            return
        }

        segmentationTask?.cancel()
        let force = pendingText.count >= 120 || pendingChunks.count >= 4
        let shouldCoalesce = !force && !Self.endsWithSentenceMark(pendingText)
        segmentationTask = Task { [weak self] in
            if shouldCoalesce { try? await Task.sleep(for: .milliseconds(220)) }
            guard let self, !Task.isCancelled else { return }
            await self.segmentAndCommitPending()
        }
    }

    private func segmentAndCommitPending() async {
        isSegmentingPending = true
        let chunks = pendingChunks
        let original = chunks.map(\.text).joined()
        let context = recentSegmentContext.isEmpty ? nil : recentSegmentContext.joined(separator: "\n")
        segmentationDeadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard let self, !Task.isCancelled else { return }
            self.segmentationTask?.cancel()
            self.finishPendingSegmentation(chunks, sentences: nil, original: original)
        }

        let sentences = await aiService.segmentSentences(original, context: context)
        guard !Task.isCancelled else { return }
        finishPendingSegmentation(chunks, sentences: sentences, original: original)
    }

    private func finishPendingSegmentation(_ chunks: [PendingSpeechChunk], sentences: [String]?, original: String) {
        segmentationDeadlineTask?.cancel()
        segmentationDeadlineTask = nil
        segmentationTask = nil
        isSegmentingPending = false

        pendingChunks.removeFirst(chunks.count)
        pendingText = pendingChunks.map(\.text).joined()
        commitSentences(sentences ?? Self.fallbackSegments(for: original), from: chunks)
        schedulePendingSegmentation()
    }

    /// 停止或暂停时直接按标点落库，避免等待 AI 导致字幕丢失。
    func flushPendingBuffer() {
        let chunks = takePendingChunks()
        guard !chunks.isEmpty else { return }
        commitSentences(Self.fallbackSegments(for: chunks.map(\.text).joined()), from: chunks)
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

    private func commitSentences(_ sentences: [String], from chunks: [PendingSpeechChunk]) {
        let pieces = sentences.flatMap { CaptionLength.split($0, limit: captionLengthLimit) }
        for (piece, timing) in zip(pieces, sentenceTimings(for: pieces, chunks: chunks)) {
            appendCommittedSegment(piece, startTime: timing.start, duration: timing.duration)
        }
    }

    private static func endsWithSentenceMark(_ text: String) -> Bool {
        let closingMarks = CharacterSet(charactersIn: "\"'”’」』》）)]}")
        let sentence = text.trimmingCharacters(in: closingMarks)
        return sentence.last.map { ".。！？!?…।॥؟".contains($0) } ?? false
    }

    /// 使用本地句界切分，保留缩写、小数和正常标点。
    private static func fallbackSegments(for text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let sentences = tokenizer.tokens(for: text.startIndex..<text.endIndex)
            .map { text[$0].trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let originalContent = text.filter { !$0.isWhitespace }
        let segmentedContent = sentences.joined().filter { !$0.isWhitespace }
        guard segmentedContent == originalContent else { return [text] }
        return sentences.isEmpty ? [text] : sentences
    }

    /// 将分句位置映射到识别器提供的音频范围。单个识别片段内按字数估算。
    private func sentenceTimings(
        for sentences: [String], chunks: [PendingSpeechChunk]
    ) -> [(start: TimeInterval, duration: TimeInterval)] {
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
        Task { [weak self] in
            guard let self else { return }
            defer { self.translationIDsInFlight.remove(segmentID) }
            let result = await self.translationService.translate(segment.originalText, for: pair)
            self.applyTranslation(result, to: segment, in: recordingID)
        }
    }

    private func applyTranslation(_ text: String?, to segment: CaptionSegment, in recordingID: UUID) {
        let index = sessionID == recordingID ? segments.firstIndex(where: { $0.id == segment.id }) : nil
        guard let text, !text.isEmpty else {
            if index != nil { failedTranslationIDs.insert(segment.id) }
            return
        }
        if let index {
            segments[index].translatedText = text
            failedTranslationIDs.remove(segment.id)
            if index == segments.count - 1, liveDisplayText.isEmpty {
                updateVisuals(original: segment.originalText, translated: text)
            }
        }
        transcriptStore.updateSegment(segment.id, in: recordingID) { $0.translatedText = text }
    }
}
