import AVFoundation
import SwiftUI
import UIKit

enum SystemAudioInputStage: Equatable {
    case waitingForBroadcast
    case reconnecting
    case waitingForAudio
    case waitingForSound
    case startingRecognition
    case listening

    var placeholder: String {
        switch self {
        case .waitingForBroadcast: return "等待 Cueweft 广播…"
        case .reconnecting: return "共享仍在运行，正在重连音频…"
        case .waitingForAudio: return "广播已连接，等待音频…"
        case .waitingForSound: return "已收到音频，等待有声内容…"
        case .startingRecognition: return "已收到声音，正在启动识别…"
        case .listening: return "已收到声音，等待可识别语音…"
        }
    }
}

struct SystemAudioState {
    var preparationDeadline: ContinuousClock.Instant?
    var monitorTask: Task<Void, Never>?
    var isForeground = false
    var presenceRevision = 0
    var observedPresenceID: UUID?
    var endedPresenceID: UUID?
    var hasSharedBroadcastPresence = false
    var recognitionTask: Task<Void, Never>?
    var recognitionStartedAt: ContinuousClock.Instant?
    var recognitionHealthySince: ContinuousClock.Instant?
    var recognitionRetryAfter: ContinuousClock.Instant?
    var recognitionRetryDelay: TimeInterval = 0.8
    var recognitionError: String?
    var lastListenerRestart: ContinuousClock.Instant?
    var dismissedByUser = false
    var isBroadcastConnected = false
    var latestAudioPacket: ContinuousClock.Instant?
    var latestSound: ContinuousClock.Instant?
}

extension LiveSessionViewModel {
    /// 广播心跳让暂停和浮窗可提前使用，识别器等到首个有效音频包才启动。
    func handleBroadcastHeartbeat() {
        guard audioSourceMode == .systemAudio, !systemAudio.dismissedByUser else { return }
        systemAudio.isBroadcastConnected = true
        refreshSystemAudioInputStage()
        if state != .listening {
            beginSystemAudioSession()
        }
    }

    /// 重连后的音频继续写入当前会话。
    func receiveSystemAudio(_ buffer: AVAudioPCMBuffer) {
        guard audioSourceMode == .systemAudio, !systemAudio.dismissedByUser else { return }
        systemAudio.isBroadcastConnected = true
        let now = ContinuousClock().now
        systemAudio.latestAudioPacket = now
        if Self.hasAudibleSamples(buffer) {
            systemAudio.latestSound = now
        }
        refreshSystemAudioInputStage(now: now)
        if state != .listening {
            beginSystemAudioSession()
        }
        guard !isRecognitionPaused else { return }
        speakerDiarization.append(buffer)
        speechRecognizer.appendExternalBuffer(buffer)
        startExternalRecognitionIfNeeded()
    }

    /// 启动广播选择器前先拉起静音保活，以便切到其他 App 后也能接收 PCM。
    func prepareSystemAudioBroadcast() {
        systemAudio.presenceRevision &+= 1
        systemAudio.dismissedByUser = false
        infoMessage = nil
        systemAudioServer.start()
        keepAlive.start()
        guard state != .listening else { return }

        restartSystemAudioListenerIfNeeded()
        systemAudio.preparationDeadline = ContinuousClock().now.advanced(by: .seconds(90))
        updateBroadcastMonitor()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        systemAudioServer.setAppActive(phase == .active)
        systemAudio.isForeground = phase == .active
        updateBroadcastMonitor()
        guard audioSourceMode == .systemAudio else { return }
        if phase == .active {
            handleScreenCaptureChange()
            if pendingAutoPiPStart, state == .listening {
                pendingAutoPiPStart = false
                autoStartVisualIfNeeded()
            }
        } else if phase == .background {
            keepAlive.ensureRunning()
        }
    }

    /// 屏幕采集状态只用于辅助保活和恢复监听。实际音频和扩展的 STOP 决定会话起止。
    func handleScreenCaptureChange() {
        guard audioSourceMode == .systemAudio else { return }
        systemAudioServer.start()
        systemAudio.presenceRevision &+= 1
        if reconcileBroadcastPresence(BroadcastPresence.read()) { return }
        guard !systemAudioServer.hasRecentActivity else { return }
        if state != .listening, systemAudio.preparationDeadline == nil {
            guard activeScreen?.isCaptured == true else {
                systemAudio.dismissedByUser = false
                infoMessage = nil
                return
            }
            guard !systemAudio.dismissedByUser else { return }
            // 从控制中心发起共享时允许扩展先建立连接，普通录屏不会无限期保活。
            systemAudio.preparationDeadline = ContinuousClock().now.advanced(by: .seconds(12))
            updateBroadcastMonitor()
        }
        guard !systemAudio.dismissedByUser else { return }
        keepAlive.start()
        restartSystemAudioListenerIfNeeded()
    }

    func toggleRecognitionPause() {
        guard state == .listening, audioSourceMode == .systemAudio else { return }
        isRecognitionPaused.toggle()
        if isRecognitionPaused {
            // 只结束识别器，广播、TCP 连接及本次记录继续保留。
            cancelRecognitionStart()
            speechRecognizer.stop()
            flushPendingBuffer()
            resetPartialPreview()
            stopTurnAnalysis()
            speakerDiarization.interruptStream()
            resetExternalRecognitionRetry()
        } else {
            // 等首个新包到达，避免沿用暂停前的连接状态和声音时间。
            systemAudio.latestAudioPacket = nil
            systemAudio.latestSound = nil
            refreshSystemAudioInputStage()
        }
        updateVisuals(original: livePlaceholderText, translated: nil)
    }

    func endSystemAudioFromButton() {
        systemAudio.presenceRevision &+= 1
        systemAudio.dismissedByUser = true
        if state == .listening {
            stop()
        }
        infoMessage = "请在系统面板中停止共享。若未出现面板，可在控制中心结束共享。"
    }

    func dismissInfoMessage() {
        infoMessage = nil
    }

    func handleBroadcastEnded(confirmed: Bool = true) {
        systemAudio.presenceRevision &+= 1
        if confirmed, let observedID = systemAudio.observedPresenceID {
            systemAudio.endedPresenceID = observedID
        }
        systemAudio.observedPresenceID = nil
        systemAudio.hasSharedBroadcastPresence = false
        systemAudio.dismissedByUser = false
        guard audioSourceMode == .systemAudio else { return }
        infoMessage = nil
        if state == .listening {
            stop()
        } else {
            stopSystemAudioRecovery()
        }
    }

    func handleBroadcastStalled() {
        guard audioSourceMode == .systemAudio, !systemAudio.dismissedByUser else { return }
        clearSystemAudioInput()
        refreshSystemAudioInputStage()
    }

    func handleBroadcastReconnectTimeout() {
        guard audioSourceMode == .systemAudio, !reconcileBroadcastPresence(BroadcastPresence.read()) else { return }
        if activeScreen?.isCaptured == true {
            if state == .listening, !systemAudio.dismissedByUser {
                restartSystemAudioListenerIfNeeded()
            }
            return
        }
        if state == .listening || systemAudio.dismissedByUser {
            handleBroadcastEnded(confirmed: false)
        }
    }

    func handleExternalRecognitionError(_ message: String) {
        let now = ContinuousClock().now
        if let healthySince = systemAudio.recognitionHealthySince, healthySince.duration(to: now) >= .seconds(20) {
            resetExternalRecognitionRetry()
        }
        systemAudio.recognitionHealthySince = nil
        errorMessage = message
        systemAudio.recognitionError = message
        systemAudio.recognitionRetryAfter = now.advanced(by: .seconds(systemAudio.recognitionRetryDelay))
        systemAudio.recognitionRetryDelay = min(15, systemAudio.recognitionRetryDelay * 2)
    }

    func resetExternalRecognitionRetry() {
        systemAudio.recognitionHealthySince = nil
        systemAudio.recognitionRetryAfter = nil
        systemAudio.recognitionRetryDelay = 0.8
        systemAudio.recognitionError = nil
    }

    func stopSystemAudioRecovery() {
        if systemAudio.preparationDeadline != nil { keepAlive.stop() }
        systemAudio.preparationDeadline = nil
        systemAudio.lastListenerRestart = nil
        updateBroadcastMonitor()
        cancelRecognitionStart()
        resetExternalRecognitionRetry()
        clearSystemAudioInput()
    }

    private func clearSystemAudioInput() {
        systemAudio.isBroadcastConnected = false
        systemAudio.latestAudioPacket = nil
        systemAudio.latestSound = nil
        updateSystemAudioInputStage(.waitingForBroadcast)
    }

    func refreshSystemAudioInputStage(now: ContinuousClock.Instant = ContinuousClock().now) {
        switch (systemAudio.isBroadcastConnected, systemAudio.latestAudioPacket, systemAudio.latestSound) {
        case (false, _, _):
            updateSystemAudioInputStage(systemAudio.hasSharedBroadcastPresence ? .reconnecting : .waitingForBroadcast)
        case (_, let packet?, _) where packet.duration(to: now) >= .seconds(3):
            updateSystemAudioInputStage(.waitingForAudio)
        case (_, nil, _):
            updateSystemAudioInputStage(.waitingForAudio)
        case (_, _, let sound?) where sound.duration(to: now) < .seconds(2):
            let stage: SystemAudioInputStage = speechRecognizer.isExternalAudioRunning ? .listening : .startingRecognition
            updateSystemAudioInputStage(stage)
        default:
            updateSystemAudioInputStage(.waitingForSound)
        }
    }

    /// 音量仅用于区分等待播放和等待识别，不影响识别器收到的音频。
    private static func hasAudibleSamples(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let channel = buffer.int16ChannelData?[0] else { return false }
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        return samples.contains { $0 > 80 || $0 < -80 }
    }

    // MARK: - 共享音频会话

    private var activeScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        return scene?.screen
    }

    func beginSystemAudioSession() {
        systemAudio.presenceRevision &+= 1
        systemAudio.preparationDeadline = nil
        errorMessage = nil
        infoMessage = nil
        resetForNewRecording()
        state = .listening
        keepAlive.start()
        autoStartVisualIfNeeded()
        startSpeakerDiarizationIfNeeded()
        updateBroadcastMonitor()
    }

    private func startExternalRecognitionIfNeeded() {
        guard state == .listening, audioSourceMode == .systemAudio, !isRecognitionPaused,
              !speechRecognizer.isExternalAudioRunning, systemAudio.recognitionTask == nil else { return }
        let now = ContinuousClock().now
        if let retryAfter = systemAudio.recognitionRetryAfter, now < retryAfter { return }

        systemAudio.recognitionStartedAt = now
        resetPartialPreview()
        systemAudio.recognitionTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.translationService.setLanguagePair(
                source: Locale.Language(identifier: self.sourceIdentifier),
                target: Locale.Language(identifier: self.targetIdentifier)
            )
            guard !Task.isCancelled else { return }
            self.speechRecognizer.locale = Locale(identifier: self.sourceIdentifier)
            self.startTurnAnalysis()
            await self.speechRecognizer.startExternalAudio(sessionStartedAt: self.sessionStart)
            guard !Task.isCancelled else { return }
            self.finishExternalRecognitionStart()
        }
    }

    private func finishExternalRecognitionStart() {
        systemAudio.recognitionTask = nil
        systemAudio.recognitionStartedAt = nil
        guard speechRecognizer.isExternalAudioRunning else {
            let now = ContinuousClock().now
            if systemAudio.recognitionRetryAfter.map({ $0 <= now }) ?? true {
                handleExternalRecognitionError("语音识别暂未就绪，正在重试。")
            }
            return
        }

        if let previousError = systemAudio.recognitionError, errorMessage == previousError {
            errorMessage = nil
        }
        systemAudio.recognitionError = nil
        systemAudio.recognitionHealthySince = ContinuousClock().now
        refreshSystemAudioInputStage()
    }

    private func cancelRecognitionStart() {
        systemAudio.recognitionTask?.cancel()
        systemAudio.recognitionTask = nil
        systemAudio.recognitionStartedAt = nil
    }

    func restartSystemAudioListenerIfNeeded(now: ContinuousClock.Instant = ContinuousClock().now) {
        guard !systemAudioServer.hasRecentActivity, !systemAudioServer.isAwaitingInitialPacket else { return }
        if let lastRestart = systemAudio.lastListenerRestart, lastRestart.duration(to: now) < .seconds(5) {
            return
        }
        systemAudio.lastListenerRestart = now
        systemAudioServer.restartListener()
        clearSystemAudioInput()
    }

    func checkSystemAudio(presence: BroadcastPresence?) {
        guard audioSourceMode == .systemAudio else { return }
        systemAudioServer.start()
        reconcileBroadcastPresence(presence)
        guard state == .listening || systemAudio.preparationDeadline != nil else { return }
        let now = ContinuousClock().now
        if let deadline = systemAudio.preparationDeadline {
            if now >= deadline {
                stopSystemAudioRecovery()
            } else {
                keepAlive.ensureRunning()
                restartSystemAudioListenerIfNeeded(now: now)
            }
            return
        }
        keepAlive.ensureRunning()
        refreshSystemAudioInputStage(now: now)
        if UIApplication.shared.applicationState == .background {
            restartSystemAudioListenerIfNeeded(now: now)
        }
        if let startedAt = systemAudio.recognitionStartedAt, startedAt.duration(to: now) > .seconds(45) {
            cancelRecognitionStart()
            handleExternalRecognitionError("语音识别启动超时，正在重试。")
        }
        if systemAudio.latestAudioPacket != nil, systemAudioServer.isReceivingAudio {
            startExternalRecognitionIfNeeded()
        }
    }
}
