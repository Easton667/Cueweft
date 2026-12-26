import Foundation
import UIKit

extension LiveSessionViewModel {
    /// 手动开启 / 关闭灵动岛字幕
    func toggleLiveActivity() {
        guard LiveActivityService.isSupported else {
            errorMessage = "系统未允许实时活动：请在系统设置 → App → 实时活动 中开启。"
            return
        }
        if isLiveActivityActive {
            liveActivity.end()
            isLiveActivityActive = false
        } else {
            startLiveActivity()
        }
    }

    /// 手动开启 / 关闭画中画字幕
    func togglePictureInPicture() {
        guard CaptionPictureInPictureController.isSupported else {
            errorMessage = "当前设备不支持画中画。"
            return
        }
        if pipController.isRequested {
            resetPiPPreview()
            pipController.stop()
            return
        }
        startPictureInPicture()
    }

    private var initialCaptionText: String {
        liveDisplayText.isEmpty ? livePlaceholderText : liveDisplayText
    }

    private func startLiveActivity() {
        lastActivityPreview = nil
        isLiveActivityActive = liveActivity.start(languagePair: "\(sourceIdentifier) → \(targetIdentifier)")
        if isLiveActivityActive {
            liveActivity.update(originalText: initialCaptionText, translatedText: nil)
        }
    }

    func preparePictureInPicture() {
        pipController.shape = settings.pipShape
        pipController.prepare()
    }

    private func startPictureInPicture() {
        resetPiPPreview()
        pipController.shape = settings.pipShape
        if !isRecognitionPaused, liveDisplayText.isEmpty, let caption = segments.last {
            let translation = settings.realtimeTranslationEnabled ? caption.translation.content.text : nil
            pipController.update(original: caption.originalText, translated: translation)
        } else {
            pipController.update(original: initialCaptionText, translated: nil)
        }
        _ = pipController.start()
    }

    /// 画中画字号设置变化后立即按当前字幕重绘
    func refreshPictureInPicture() {
        pipController.refresh()
    }

    func resetAutomaticVisuals() {
        resetPiPPreview()
        lastActivityPreview = nil
        didAttemptAutoStartVisual = false
        pendingAutoPiPStart = false
        pendingAutoPiPTask?.cancel()
        pendingAutoPiPTask = nil
    }

    func teardownOutputs() {
        resetAutomaticVisuals()
        speakerDiarization.stop()
        liveActivity.end()
        keepAlive.stop()
        pipController.stop()
        isLiveActivityActive = false
        isPictureInPictureActive = false
    }

    /// 每次开始录制时重置会话标识与计时
    func startNewSessionContext() {
        sessionID = UUID()
        sessionStart = Date()
        if let selected = continuation {
            continuation = transcriptStore.sessions.first { $0.id == selected.id }
        }
        languagePolicy = CaptionLanguagePolicy(
            source: continuation?.sourceLanguageIdentifier ?? settings.sourceLanguageIdentifier,
            target: continuation?.targetLanguageIdentifier ?? settings.targetLanguageIdentifier,
            mode: settings.chineseSpeechMode
        )
        speechRecognizer.locale = Locale(identifier: sourceIdentifier)
        speechRecognizer.chineseLocale = languagePolicy.additionalLocale
        let source = Locale.Language(identifier: sourceIdentifier)
        let target = Locale.Language(identifier: targetIdentifier)
        translationService.setLanguagePair(source: source, target: target)
        if languagePolicy.mode == .reverse {
            reverseTranslationService.setLanguagePair(source: target, target: source)
        }
        conversation.reset(previous: settings.smartTurnsEnabled ? continuation : nil,
                           includeNames: settings.speakerNameRecognitionEnabled)
        if audioSourceMode == .microphone { startTurnAnalysis() }
        preparePictureInPicture()
    }

    /// 实验性说话人分离：设置开启后随录制启动，模型下载/初始化在后台进行
    func startSpeakerDiarizationIfNeeded() {
        guard settings.speakerDiarizationExperiment else { return }
        let recordingID = sessionID
        Task { [weak self] in
            guard let self, self.state == .listening, self.sessionID == recordingID else { return }
            await self.speakerDiarization.start(sessionStart: self.sessionStart, firstSpeaker: self.continuation?.nextSpeakerNumber ?? 1)
        }
    }

    func autoStartVisualIfNeeded() {
        guard settings.autoStartLiveActivity, !didAttemptAutoStartVisual else { return }
        // 自动模式下 iPad 使用画中画，其他设备使用实时活动。
        let mode = settings.visualMode
        let usePictureInPicture = mode == .pictureInPicture
            || (mode == .auto && UIDevice.current.userInterfaceIdiom == .pad)
        guard usePictureInPicture else {
            guard !isLiveActivityActive else { return }
            startLiveActivity()
            didAttemptAutoStartVisual = isLiveActivityActive
            return
        }

        guard CaptionPictureInPictureController.isSupported, !pipController.isRequested else { return }
        // 广播开始时 App 可能在后台，回到前台后再启动画中画。
        guard UIApplication.shared.applicationState == .active else {
            pendingAutoPiPStart = true
            schedulePendingAutoPiPStart()
            return
        }
        pendingAutoPiPStart = false
        pendingAutoPiPTask?.cancel()
        pendingAutoPiPTask = nil
        didAttemptAutoStartVisual = true
        startPictureInPicture()
    }

    /// 系统面板可能吞掉 scenePhase 回调：轮询等待 App 回到前台后补启动画中画
    private func schedulePendingAutoPiPStart() {
        guard pendingAutoPiPTask == nil else { return }
        pendingAutoPiPTask = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled, self.pendingAutoPiPStart else { return }
                guard self.state == .listening else { continue }
                guard UIApplication.shared.applicationState == .active else { continue }
                self.pendingAutoPiPStart = false
                self.pendingAutoPiPTask = nil
                self.autoStartVisualIfNeeded()
                return
            }
            self?.pendingAutoPiPTask = nil
        }
    }

    /// 灵动岛保留系统更新预算，画中画独立合并预览，定稿和译文即时刷新。
    func pushPartialUpdate(_ text: String) {
        guard !text.isEmpty, isLiveActivityActive || pipController.isRequested else { return }
        let now = ContinuousClock().now
        if isLiveActivityActive, lastActivityPreview.map({ $0.duration(to: now) >= .seconds(1) }) ?? true {
            lastActivityPreview = now
            liveActivity.update(originalText: text, translatedText: nil)
        }
        guard pipController.isRequested, pipPreviewTask == nil else { return }
        let deadline = lastPiPPreview?.advanced(by: .milliseconds(250)) ?? now
        if deadline <= now {
            lastPiPPreview = now
            pipController.update(original: text, translated: nil)
            return
        }
        pipPreviewTask = Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard let self, !Task.isCancelled else { return }
            self.pipPreviewTask = nil
            guard self.pipController.isRequested, !self.isRecognitionPaused,
                  !self.liveDisplayText.isEmpty else { return }
            self.lastPiPPreview = ContinuousClock().now
            self.pipController.update(original: self.liveDisplayText, translated: nil)
        }
    }

    private func resetPiPPreview() {
        pipPreviewTask?.cancel()
        pipPreviewTask = nil
        lastPiPPreview = nil
    }

    func setRealtimeTranslationEnabled(_ enabled: Bool) {
        guard settings.realtimeTranslationEnabled != enabled else { return }
        settings.realtimeTranslationEnabled = enabled
        settings.objectWillChange.send()

        guard isLiveActivityActive || isPictureInPictureActive else { return }
        let preview = liveDisplayText
        if !preview.isEmpty {
            updateVisuals(original: preview, translated: nil)
        } else if let latest = segments.last {
            updateVisuals(original: latest.originalText, translated: latest.translation.content.text)
        }
    }

    func updateVisuals(original: String, translated: String?) {
        resetPiPPreview()
        let visibleTranslation = settings.realtimeTranslationEnabled ? translated : nil
        if isLiveActivityActive {
            liveActivity.update(originalText: original, translatedText: visibleTranslation)
        }
        if pipController.isRequested {
            pipController.update(original: original, translated: visibleTranslation)
        }
    }

    func archiveCurrentSession() {
        let parentID = continuation?.id
        continuation = nil
        guard !segments.isEmpty else { return }
        let batch = TranscriptSession(
            id: sessionID,
            startedAt: sessionStart,
            endedAt: Date(),
            sourceLanguageIdentifier: sourceIdentifier,
            targetLanguageIdentifier: targetIdentifier,
            segments: segments.map(\.snapshot),
            speakerNames: settings.speakerNameRecognitionEnabled && !speakerNames.isEmpty ? speakerNames : nil
        )
        let snapshot = transcriptStore.archive(batch, continuing: parentID)
        guard settings.recordTitleStyle == .aiTitle, aiService.isAvailable else { return }

        Task { [weak self] in
            guard let self,
                  let summary = try? await self.aiService.summarize(session: snapshot) else { return }
            self.transcriptStore.setSummary(summary, for: snapshot, overwrite: false)
        }
    }
}
