import Foundation

struct SpeakerNameAnalysisState {
    var task: Task<Void, Never>?
    var isRunning = false
    var lastWindow: [AISpeakerNameLine] = []
}

extension LiveSessionViewModel {
    func setSpeakerNameRecognitionEnabled(_ enabled: Bool) {
        guard settings.speakerNameRecognitionEnabled != enabled else { return }
        settings.speakerNameRecognitionEnabled = enabled
        settings.objectWillChange.send()
        if enabled, state == .listening {
            scheduleSpeakerNameAnalysis()
        } else if !enabled {
            cancelSpeakerNameAnalysis()
        }
    }

    func cancelSpeakerNameAnalysis() {
        speakerNameAnalysis.task?.cancel()
        speakerNameAnalysis = SpeakerNameAnalysisState()
    }

    func resetSpeakerNameAnalysis() {
        cancelSpeakerNameAnalysis()
        speakerNames = [:]
    }

    /// 说话人分离往往晚于文字结果。补齐最近字幕的说话人，再让 AI 读同一段对话。
    func updateCaptionSpeakers() {
        guard settings.speakerDiarizationExperiment, state == .listening else { return }
        restoreSpeakerBoundaries()
        for index in segments.indices.suffix(32) {
            let segment = segments[index]
            guard let speaker = speakerDiarization.speaker(
                for: segment.startTime,
                duration: segment.duration ?? 0,
                previousAssignment: segment.speaker
            ), segment.speaker != speaker else { continue }
            // 后续窗口若纠正了说话人分组，近期字幕同步换人。
            segments[index].speaker = speaker
        }
        scheduleSpeakerNameAnalysis()
    }

    func scheduleSpeakerNameAnalysis() {
        guard state == .listening else { return }
        enqueueSpeakerNameAnalysis(after: .seconds(8))
    }

    func finishSpeakerNameAnalysis() {
        guard canAnalyzeSpeakerNames, !speakerNameAnalysis.isRunning else { return }
        speakerNameAnalysis.task?.cancel()
        speakerNameAnalysis.task = nil
        enqueueSpeakerNameAnalysis(after: .zero)
    }

    private var canAnalyzeSpeakerNames: Bool {
        settings.speakerDiarizationExperiment && settings.speakerNameRecognitionEnabled && aiService.isAvailable
    }

    private func speakerNameWindow() -> [AISpeakerNameLine]? {
        let recent = segments.suffix(12)
        guard recent.contains(where: { segment in
            guard let speaker = segment.speaker else { return false }
            return speakerNames[speaker.number] == nil
        }) else { return nil }
        return recent.enumerated().map { index, segment in
            AISpeakerNameLine(
                segmentID: segment.id,
                line: index + 1,
                speaker: segment.speaker?.number,
                text: String(segment.originalText.suffix(180))
            )
        }
    }

    private func enqueueSpeakerNameAnalysis(after delay: Duration) {
        guard canAnalyzeSpeakerNames, speakerNameAnalysis.task == nil,
              let lines = speakerNameWindow(), lines != speakerNameAnalysis.lastWindow else { return }
        let recordingID = sessionID
        speakerNameAnalysis.task = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled, self.sessionID == recordingID else { return }
            await self.runSpeakerNameAnalysis(for: recordingID)
        }
    }

    private func runSpeakerNameAnalysis(for recordingID: UUID) async {
        guard canAnalyzeSpeakerNames, let lines = speakerNameWindow(), lines != speakerNameAnalysis.lastWindow else {
            speakerNameAnalysis.task = nil
            return
        }

        speakerNameAnalysis.isRunning = true
        speakerNameAnalysis.lastWindow = lines
        let inferred = await aiService.analyzeSpeakerNames(in: lines)
        guard !Task.isCancelled, sessionID == recordingID else { return }
        speakerNameAnalysis.task = nil
        speakerNameAnalysis.isRunning = false
        guard canAnalyzeSpeakerNames else { return }

        if hasUnchangedSpeakerAssignments(for: lines) {
            applySpeakerNames(inferred, to: recordingID)
        }
        enqueueSpeakerNameAnalysis(after: state == .ended ? .zero : .seconds(8))
    }

    private func hasUnchangedSpeakerAssignments(for lines: [AISpeakerNameLine]) -> Bool {
        let ids = Set(lines.map(\.segmentID))
        let assignments = Dictionary(uniqueKeysWithValues: segments.lazy
            .filter { ids.contains($0.id) }
            .map { ($0.id, $0) })
        return lines.allSatisfy { line in
            guard let row = assignments[line.segmentID] else { return false }
            return row.speaker?.number == line.speaker && String(row.originalText.suffix(180)) == line.text
        }
    }

    private func applySpeakerNames(_ inferred: [Int: String], to recordingID: UUID) {
        var names = speakerNames
        for (speaker, name) in inferred where names[speaker] == nil {
            if !names.values.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                names[speaker] = name
            }
        }
        guard names != speakerNames else { return }
        speakerNames = names
        transcriptStore.updateSpeakerNames(names, for: recordingID)
    }
}
