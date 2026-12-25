import Foundation

extension LiveSessionViewModel {
    func startTurnAnalysis() {
        guard settings.smartTurnsEnabled else { return }
        speechRecognizer.onAnalysisBuffer = turns.start()
    }

    func stopTurnAnalysis() {
        speechRecognizer.onAnalysisBuffer = nil
        turns.stop()
        conversation.topicTask?.cancel()
        conversation.summaryTask?.cancel()
        conversation.summaryTask = nil
        conversation.topicTask = nil
        topicDetector = TopicDetector()
        conversation.closedID = segments.last?.id
    }

    var segmentationContext: String? {
        if !settings.smartTurnsEnabled {
            return recentSegmentContext.isEmpty ? nil : recentSegmentContext.joined(separator: "\n")
        }
        let text = conversation.context(segments[...], names: settings.speakerNameRecognitionEnabled ? speakerNames : [:])
        return text.isEmpty ? nil : text
    }

    func cancelTranslation(for id: UUID) {
        conversation.translationTokens.removeValue(forKey: id)
        translationTasks.removeValue(forKey: id)?.cancel()
    }

    /// 只尝试接回同一录制中紧邻的末句，合并后仍用原气泡 ID。
    func appendSmart(_ incoming: [LiveCaptionSegment], plan: SegmentationPlan?) {
        var batch = repairAutomaticSplits(incoming)
        var provisional: String?
        guard let first = batch.first else { return }
        let advice = plan?.advice ?? .automatic
        var join = false
        var gap: TimeInterval = 0
        if let previous = segments.last, previous.id != conversation.closedID {
            let end = previous.startTime + (previous.duration ?? 0)
            gap = first.startTime - end
            join = ConversationBoundary.shouldJoin(
                previous.snapshot, first.snapshot, probability: turns.score(near: end, nextStart: first.startTime),
                advice: advice, continuousSpeech: turns.continuousSpeech(near: end, nextStart: first.startTime)
            )
            if join {
                provisional = previous.translation.content.text
                cancelTranslation(for: previous.id)
                let combined = ConversationBoundary.joined(previous.snapshot, first.snapshot)
                batch[0] = LiveCaptionSegment(combined)
                segments[segments.count - 1] = batch[0]
            }
        }
        if !join, advice == .topic {
            conversation.startTopic(at: segments.count)
            batch[0].markTopic()
        }
        let prior = join ? segments.dropLast() : segments[...]
        let context = plan?.needsContext == true && advice != .topic
            ? conversation.context(prior, names: settings.speakerNameRecognitionEnabled ? speakerNames : [:]) : ""
        let recent = prior.dropFirst(conversation.topicStart).suffix(3).map(\.originalText)
        segments.append(contentsOf: batch.dropFirst(join ? 1 : 0))
        for (index, segment) in batch.enumerated() {
            requestTranslation(for: segment, context: index == 0 ? context : "",
                               keeping: index == 0 ? provisional : nil)
        }
        if !join, gap >= 1.4, advice == .automatic, recent.count >= 2 {
            detectTopic(recent: recent, next: first)
        }
        refreshConversationSummary()
    }

    func repairAutomaticSplits(_ rows: [LiveCaptionSegment]) -> [LiveCaptionSegment] {
        guard rows.count > 1 else { return rows }
        var result: [LiveCaptionSegment] = []
        for row in rows {
            guard let previous = result.last else {
                result.append(row)
                continue
            }
            let end = previous.startTime + (previous.duration ?? 0)
            let join = ConversationBoundary.shouldJoin(
                previous.snapshot, row.snapshot,
                probability: turns.score(near: end, nextStart: row.startTime),
                advice: .automatic, withinResult: true,
                continuousSpeech: turns.continuousSpeech(near: end, nextStart: row.startTime)
            )
            if join {
                result[result.count - 1] = LiveCaptionSegment(ConversationBoundary.joined(previous.snapshot, row.snapshot))
            } else {
                result.append(row)
            }
        }
        return result
    }

    private func detectTopic(recent: [String], next: LiveCaptionSegment) {
        conversation.topicTask?.cancel()
        let detector = topicDetector
        let text = String(next.originalText.prefix(350))
        let id = next.id
        conversation.topicTask = Task { [weak self] in
            let changed = await detector.changed(from: recent.map { String($0.suffix(350)) }, to: text)
            guard changed, !Task.isCancelled, let self,
                  let index = self.segments.lastIndex(where: { $0.id == id }),
                  self.segments[index].translation === next.translation else { return }
            self.conversation.startTopic(at: index)
            self.segments[index].markTopic()
        }
    }

    private func refreshConversationSummary() {
        guard !isRecognitionPaused, aiService.isAvailable, conversation.summaryTask == nil,
              segments.count - conversation.summarizedCount >= 20 else { return }
        let count = segments.count - 2
        let names = settings.speakerNameRecognitionEnabled ? speakerNames : [:]
        let lines = segments[conversation.summarizedCount..<count].suffix(20)
            .map { ConversationMemory.line($0.snapshot, names: names) }
        let input = String(conversation.summary.prefix(500)) + "\n" + String(lines.joined(separator: "\n").suffix(2000))
        let recording = sessionID
        conversation.summarizedCount = count
        conversation.summaryTask = Task { [weak self] in
            guard let self else { return }
            let brief = await self.aiService.conversationBrief(input)
            guard !Task.isCancelled, self.sessionID == recording else { return }
            self.conversation.summaryTask = nil
            if let brief { self.conversation.summary = String(brief.prefix(550)) }
        }
    }

    /// 分组结果可能晚于文字。若后续证据表明有两位说话人，恢复原始分段和各自译文。
    func restoreSpeakerBoundaries() {
        guard settings.smartTurnsEnabled else { return }
        for index in segments.indices.suffix(12).reversed() {
            let row = segments[index]
            guard let parts = row.fragments, parts.count > 1 else { continue }
            let speakers = parts.map { speakerDiarization.speaker(for: $0.start, duration: $0.duration) }
            guard let groups = ConversationBoundary.regroup(parts, speakers: speakers) else { continue }
            cancelTranslation(for: row.id)
            var restored = groups.map(LiveCaptionSegment.init)
            if row.id == conversation.closedID { conversation.closedID = restored.last?.id }
            conversation.didSplitRow(at: index, additional: restored.count - 1)
            if row.startsTopic { restored[0].markTopic() }
            segments.replaceSubrange(index...index, with: restored)
            for segment in restored { requestTranslation(for: segment) }
        }
    }
}
