import Foundation

extension LiveSessionViewModel {
    /// 空闲和收听共用同一个任务。切换音源、结束共享或进入后台时重新计算生命周期。
    func updateBroadcastMonitor() {
        let shouldRun = audioSourceMode == .systemAudio &&
            (systemAudio.isForeground || systemAudio.preparationDeadline != nil || state == .listening)
        guard shouldRun else {
            systemAudio.monitorTask?.cancel()
            systemAudio.monitorTask = nil
            return
        }
        guard systemAudio.monitorTask == nil else { return }
        systemAudio.monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.broadcastCheckInterval else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let revision = self?.systemAudio.presenceRevision else { return }
                let status = await BroadcastPresence.readForMonitor()
                guard !Task.isCancelled else { return }
                // 读盘期间如果用户已停止，或新会话已建立，忽略上一次读取。
                guard revision == self?.systemAudio.presenceRevision else { continue }
                self?.checkSystemAudio(presence: status)
            }
        }
    }

    private var broadcastCheckInterval: Duration {
        state == .listening || systemAudio.preparationDeadline != nil ? .seconds(3) : .seconds(2)
    }

    /// 使用扩展的专属状态辅助检测。无共享容器权限时仍走 TCP。
    @discardableResult
    func reconcileBroadcastPresence(_ presence: BroadcastPresence?) -> Bool {
        guard audioSourceMode == .systemAudio, let presence,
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
            // 不同广播必须分别归档，即使上一次 STOP 丢失也不能拼成同一场。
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
