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
            pipController.stop()
            return
        }
        startPictureInPicture()
    }

    private var initialCaptionText: String {
        liveDisplayText.isEmpty ? livePlaceholderText : liveDisplayText
    }

    private func startLiveActivity() {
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
        pipController.shape = settings.pipShape
        if !isRecognitionPaused, liveDisplayText.isEmpty, let caption = segments.last {
            let translation = settings.realtimeTranslationEnabled ? caption.displayTranslatedText : nil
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

    /// 每次开始录制时重置会话标识、计时与地点
    func startNewSessionContext() {
        sessionID = UUID()
        sessionStart = Date()
        sourceIdentifier = settings.sourceLanguageIdentifier
        targetIdentifier = settings.targetLanguageIdentifier
        sessionLocationName = nil
        preparePictureInPicture()
        startLocationCapture()
    }

    /// 定位仅用于「位置」标题；未选择该标题时不请求权限
    private func startLocationCapture() {
        locationTask?.cancel()
        guard settings.recordTitleStyle == .snippet else { return }
        let currentSessionID = sessionID
        locationTask = Task { [weak self] in
            guard let self else { return }
            let placeName = await self.locationService.currentPlaceName()
            guard !Task.isCancelled, self.sessionID == currentSessionID else { return }
            guard let placeName, !placeName.isEmpty else { return }
            self.sessionLocationName = placeName
            self.transcriptStore.update(currentSessionID) { $0.locationName = placeName }
        }
    }

    /// 实验性说话人分离：设置开启后随录制启动，模型下载/初始化在后台进行
    func startSpeakerDiarizationIfNeeded() {
        guard settings.speakerDiarizationExperiment else { return }
        let recordingID = sessionID
        Task { [weak self] in
            guard let self, self.state == .listening, self.sessionID == recordingID else { return }
            await self.speakerDiarization.start(sessionStart: self.sessionStart)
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

    /// 部分识别结果节流同步到灵动岛 / 画中画（约 1 秒一次）
    func pushPartialUpdate(_ text: String) {
        guard !text.isEmpty else { return }
        let now = Date()
        guard now.timeIntervalSince(lastVisualUpdate) > 1.0 else { return }
        lastVisualUpdate = now
        updateVisuals(original: text, translated: nil)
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
            updateVisuals(original: latest.originalText, translated: latest.displayTranslatedText)
        }
    }

    func updateVisuals(original: String, translated: String?) {
        let visibleTranslation = settings.realtimeTranslationEnabled ? translated : nil
        if isLiveActivityActive {
            liveActivity.update(originalText: original, translatedText: visibleTranslation)
        }
        if pipController.isRequested {
            pipController.update(original: original, translated: visibleTranslation)
        }
    }

    func archiveCurrentSession() {
        guard !segments.isEmpty else { return }
        let snapshot = TranscriptSession(
            id: sessionID,
            startedAt: sessionStart,
            endedAt: Date(),
            sourceLanguageIdentifier: sourceIdentifier,
            targetLanguageIdentifier: targetIdentifier,
            segments: segments,
            locationName: sessionLocationName,
            speakerNames: settings.speakerNameRecognitionEnabled && !speakerNames.isEmpty ? speakerNames : nil
        )
        transcriptStore.save(snapshot)
        guard settings.recordTitleStyle == .aiTitle, aiService.isAvailable else { return }

        Task { [weak self] in
            guard let self,
                  let summary = try? await self.aiService.summarize(session: snapshot) else { return }
            self.transcriptStore.update(snapshot.id) { record in
                if record.summary == nil { record.summary = summary }
            }
        }
    }
}
