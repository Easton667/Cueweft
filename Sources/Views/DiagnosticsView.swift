#if CUEWEFT_DIAGNOSTICS
import SwiftUI
import UIKit

struct DiagnosticsView: View {
    let viewModel: LiveSessionViewModel

    @Environment(\.scenePhase) private var scenePhase
    @State private var sample: DiagnosticsSample?
    @State private var previousBatteryMonitoring: Bool?

    var body: some View {
        Form {
            performanceSection
            timingSection
            sessionSection
            if viewModel.settings.speakerDiarizationExperiment {
                speakerSection
            }
        }
        .navigationTitle("调试工具")
        .navigationBarTitleDisplayMode(.inline)
        .softVerticalScrollEdges()
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await sampleWhileVisible()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { restoreBatteryMonitoring() }
        }
        .onDisappear {
            restoreBatteryMonitoring()
        }
    }

    private var timingSection: some View {
        let recent = CaptionTimings.translations
        let mean: Int? = recent.isEmpty ? nil : recent.reduce(0, +) / recent.count
        return Section {
            LabeledContent("识别器准备", value: milliseconds(CaptionTimings.preparation))
            LabeledContent("首条有效文字", value: milliseconds(CaptionTimings.firstText))
            LabeledContent("最近一次翻译", value: milliseconds(recent.last))
            LabeledContent("翻译平均耗时（\(recent.count) 次）", value: milliseconds(mean))
        } header: {
            Text("字幕速度")
        } footer: {
            Text("从启动识别器开始计时，首条文字包含准备和等待说话的时间。翻译统计最近 30 次成功请求，含排队，不含缓存命中。")
        }
    }

    private func milliseconds(_ value: Int?) -> String {
        value.map { "\($0) ms" } ?? "—"
    }

    private var performanceSection: some View {
        Section {
            LabeledContent("主 App CPU", value: percentage(sample?.cpuUsage))
            LabeledContent("主 App 内存", value: memoryText)
            LabeledContent("设备电量", value: percentage(sample?.batteryLevel))
            LabeledContent("充电状态", value: batteryStateText)
            LabeledContent("设备温度状态", value: thermalStateText)
            LabeledContent("低电量模式", value: sample.map { onOff($0.isLowPowerMode) } ?? "—")
        } header: {
            Text("性能与电池")
        } footer: {
            Text("每 2 秒采样。CPU 100% 表示占满一个核心。实时功耗归因可用 Xcode Instruments 的 Power Profiler。")
        }
    }

    private var sessionSection: some View {
        Section("字幕会话") {
            LabeledContent("音频来源", value: viewModel.audioSourceMode.displayName)
            LabeledContent("会话状态", value: sessionStateText)
            if viewModel.audioSourceMode == .systemAudio {
                LabeledContent("共享音频", value: viewModel.systemAudioInputStage.placeholder)
                LabeledContent("广播连接", value: viewModel.systemAudio.isBroadcastConnected ? "已连接" : "未连接")
                LabeledContent("上次收到音频", value: ageText(since: viewModel.systemAudio.latestAudioPacket))
                LabeledContent("上次收到有声内容", value: ageText(since: viewModel.systemAudio.latestSound))
            }
            LabeledContent("已确认字幕", value: viewModel.segments.count.formatted())
            LabeledContent("实时翻译", value: onOff(viewModel.settings.realtimeTranslationEnabled))
            LabeledContent("翻译进行中", value: viewModel.translationTasks.count.formatted())
            LabeledContent("翻译失败", value: viewModel.segments.lazy.filter { $0.translation.content.status == .failed }.count.formatted())
            LabeledContent("AI 引擎", value: viewModel.aiService.statusText)
            LabeledContent("画中画", value: onOff(viewModel.isPictureInPictureActive))
        }
    }

    private var speakerSection: some View {
        let diarization = viewModel.speakerDiarization
        let duration = diarization.lastChunkSeconds
        return Section("说话人分离") {
            LabeledContent("模型状态", value: diarization.statusText)
            LabeledContent("已分组人数", value: diarization.speakerCount.formatted())
            LabeledContent("最近处理耗时", value: duration > 0 ? "\(duration.formatted(.number.precision(.fractionLength(2)))) 秒" : "—")
        }
    }

    private func sampleWhileVisible() async {
        guard !Task.isCancelled else { return }
        if previousBatteryMonitoring == nil {
            let device = UIDevice.current
            previousBatteryMonitoring = device.isBatteryMonitoringEnabled
            device.isBatteryMonitoringEnabled = true
        }

        var sampler = DiagnosticsSampler()
        while !Task.isCancelled {
            sample = sampler.sample()
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
        }
    }

    private func restoreBatteryMonitoring() {
        guard let previousBatteryMonitoring else { return }
        UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring
        self.previousBatteryMonitoring = nil
    }

    private var sessionStateText: String {
        switch viewModel.state {
        case .idle: return "未开始"
        case .listening: return viewModel.isRecognitionPaused ? "已暂停识别" : "进行中"
        case .ended: return "已结束"
        }
    }

    private var memoryText: String {
        guard let bytes = sample?.memoryBytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    private var batteryStateText: String {
        guard let state = sample?.batteryState else { return "—" }
        switch state {
        case .unplugged: return "未充电"
        case .charging: return "充电中"
        case .full: return "已充满"
        case .unknown: return "—"
        @unknown default: return "—"
        }
    }

    private var thermalStateText: String {
        guard let state = sample?.thermalState else { return "—" }
        switch state {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "较热"
        case .critical: return "过热"
        @unknown default: return "未知"
        }
    }

    private func percentage(_ value: Double?) -> String {
        value?.formatted(.percent.precision(.fractionLength(0))) ?? "—"
    }

    private func onOff(_ enabled: Bool) -> String {
        enabled ? "开启" : "关闭"
    }

    private func ageText(since instant: ContinuousClock.Instant?) -> String {
        guard let instant, let sample else { return "—" }
        let seconds = max(0, instant.duration(to: sample.time).components.seconds)
        return "\(seconds.formatted()) 秒前"
    }
}
#endif
