import Foundation

extension LiveSessionViewModel {
    /// 前台空闲时仍监听扩展。开始共享后由现有会话监测器接管。
    func setIdleBroadcastMonitor(_ enabled: Bool) {
        guard enabled, audioSourceMode == .systemAudio else {
            systemAudio.idlePresenceTask?.cancel()
            systemAudio.idlePresenceTask = nil
            return
        }
        guard systemAudio.idlePresenceTask == nil else { return }
        systemAudio.idlePresenceTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.systemAudio.monitorTask == nil {
                    self.systemAudioServer.start()
                    self.reconcileBroadcastPresence()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// 使用扩展的专属状态辅助检测。无共享容器权限时仍走 TCP。
    @discardableResult
    func reconcileBroadcastPresence() -> Bool {
        guard audioSourceMode == .systemAudio,
              let presence = BroadcastPresence.read(),
              presence.id != systemAudio.endedPresenceID else {
            systemAudio.hasSharedBroadcastPresence = false
            return false
        }
        if !presence.isBroadcasting {
            systemAudio.hasSharedBroadcastPresence = false
            if systemAudio.observedPresenceID == presence.id, !systemAudioServer.hasRecentActivity {
                handleBroadcastEnded()
            }
            return false
        }
        guard presence.isFresh else {
            systemAudio.hasSharedBroadcastPresence = false
            return false
        }

        if let previous = systemAudio.observedPresenceID, previous != presence.id {
            handleBroadcastEnded()
        }
        systemAudio.observedPresenceID = presence.id
        systemAudio.hasSharedBroadcastPresence = true
        guard !systemAudio.dismissedByUser else { return true }
        if state != .listening { beginSystemAudioSession() }
        if !systemAudioServer.hasRecentActivity { restartSystemAudioListenerIfNeeded() }
        refreshSystemAudioInputStage()
        return true
    }
}
