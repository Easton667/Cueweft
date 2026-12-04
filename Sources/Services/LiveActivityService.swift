import ActivityKit
import Foundation

/// 管理实时字幕 Live Activity 的启动 / 更新 / 结束。
/// 注意：受系统更新预算限制，按“完整句子”粒度更新（而非逐字部分结果）。
@MainActor
final class LiveActivityService {

    private var activity: Activity<LiveCaptionAttributes>?
    private var languagePair = ""
    private var pendingState: LiveCaptionAttributes.ContentState?
    private var updateTask: Task<Void, Never>?

    /// 系统是否允许本 App 使用实时活动
    static var isSupported: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    /// 启动灵动岛字幕；返回是否成功
    @discardableResult
    func start(languagePair: String) -> Bool {
        guard Self.isSupported else { return false }
        if activity != nil {
            return true
        }
        self.languagePair = languagePair
        let attributes = LiveCaptionAttributes(sessionID: UUID().uuidString)
        let state = LiveCaptionAttributes.ContentState(
            originalText: "正在聆听…",
            translatedText: nil,
            languagePair: languagePair
        )
        do {
            activity = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
        } catch {
            activity = nil
            #if DEBUG
            print("[LiveActivity] 启动失败：\(error.localizedDescription)")
            #endif
        }
        return activity != nil
    }

    func update(originalText: String, translatedText: String?) {
        guard let activity else { return }
        pendingState = LiveCaptionAttributes.ContentState(
            originalText: originalText,
            translatedText: translatedText,
            languagePair: languagePair
        )
        guard updateTask == nil else { return }
        // 系统更新较慢时只保留最新字幕，避免每次出字都新增一个等待任务。
        updateTask = Task { [weak self] in
            while !Task.isCancelled, let state = self?.takePendingState(for: activity.id) {
                await activity.update(ActivityContent(state: state, staleDate: nil))
            }
        }
    }

    private func takePendingState(for activityID: String) -> LiveCaptionAttributes.ContentState? {
        guard activity?.id == activityID else { return nil }
        let state = pendingState
        pendingState = nil
        if state == nil { updateTask = nil }
        return state
    }

    func end() {
        updateTask?.cancel()
        updateTask = nil
        pendingState = nil
        let current = activity
        activity = nil
        guard let current else { return }
        Task {
            await current.end(nil, dismissalPolicy: .immediate)
        }
    }
}