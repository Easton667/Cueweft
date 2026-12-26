import Foundation
import SwiftUI

/// 应用设置（通过 UserDefaults 持久化；API Key 存系统钥匙串）
@MainActor
final class SettingsStore: ObservableObject {
    @AppStorage("sourceLanguageIdentifier") var sourceLanguageIdentifier = "zh-Hans"
    @AppStorage("targetLanguageIdentifier") var targetLanguageIdentifier = "en-US"
    /// 录制开始时自动开启字幕浮窗（灵动岛或画中画，按机型自动选择）
    @AppStorage("autoStartLiveActivity") var autoStartLiveActivity = false
    /// 音频来源：麦克风 / 系统共享音频
    @AppStorage("audioSourceModeRaw") private var audioSourceModeRaw = AudioSourceMode.microphone.rawValue
    /// 字幕记录列表标题样式
    @AppStorage("recordTitleStyleRaw") private var recordTitleStyleRaw = RecordTitleStyle.time.rawValue
    /// 字幕浮窗显示方式
    @AppStorage("visualModeRaw") private var visualModeRaw = VisualMode.auto.rawValue
    /// 画中画窗口形状
    @AppStorage("pipShapeRaw") private var pipShapeRaw = PiPShape.standard.rawValue
    /// 画中画原文字号缩放（1.0 为默认，允许 0.6–1.6）
    @AppStorage("pipOriginalFontScale") private var pipOriginalFontScaleRaw = 1.0
    /// 画中画译文字号缩放
    @AppStorage("pipTranslatedFontScale") private var pipTranslatedFontScaleRaw = 1.0
    @AppStorage("chineseSpeechMode") var chineseSpeechMode: ChineseSpeechMode = .original

    /// 智能分段模型按需下载。
    @AppStorage("smartTurnsEnabled") var smartTurnsEnabled = false
    /// 是否开启实时翻译（录制中可通过主按钮左侧的玻璃按钮切换）
    @AppStorage("realtimeTranslationEnabled") var realtimeTranslationEnabled = true
    /// 识别期间是否阻止屏幕自动熄灭
    @AppStorage("keepScreenOnWhileRecognizing") private var keepScreenOnRaw = false
    /// 实验：本地说话人分离，给字幕标注说话人
    @AppStorage("speakerDiarizationExperiment") var speakerDiarizationExperiment = false
    @AppStorage("speakerNameRecognitionEnabled") var speakerNameRecognitionEnabled = false

    /// 摘要、润色、查词及说话人姓名识别共用的 AI 设置
    @AppStorage("aiProviderModeRaw") private var aiProviderModeRaw = AIProviderMode.auto.rawValue
    @AppStorage("aiAPIEndpoint") private var aiAPIEndpointRaw = ""
    @AppStorage("aiAPIConsentEndpoint") private var aiAPIConsentEndpoint = ""
    @AppStorage("aiAPIModel") var aiAPIModel = ""
    @AppStorage("hasCompletedSetup") var hasCompletedSetup = false

    var aiProviderMode: AIProviderMode {
        get { AIProviderMode(rawValue: aiProviderModeRaw) ?? .auto }
        set { aiProviderModeRaw = newValue.rawValue }
    }

    var audioSourceMode: AudioSourceMode {
        get { AudioSourceMode(rawValue: audioSourceModeRaw) ?? .microphone }
        set { audioSourceModeRaw = newValue.rawValue }
    }

    var recordTitleStyle: RecordTitleStyle {
        get { RecordTitleStyle(rawValue: recordTitleStyleRaw) ?? .time }
        set { recordTitleStyleRaw = newValue.rawValue }
    }

    var visualMode: VisualMode {
        get { VisualMode(rawValue: visualModeRaw) ?? .auto }
        set { visualModeRaw = newValue.rawValue }
    }

    var pipShape: PiPShape {
        get { PiPShape(rawValue: pipShapeRaw) ?? .standard }
        set { pipShapeRaw = newValue.rawValue }
    }

    /// 画中画原文字号倍率
    var pipOriginalFontScale: Double {
        get { min(1.6, max(0.6, pipOriginalFontScaleRaw)) }
        set {
            pipOriginalFontScaleRaw = min(1.6, max(0.6, newValue))
            objectWillChange.send()
        }
    }

    /// 画中画译文字号倍率
    var pipTranslatedFontScale: Double {
        get { min(1.6, max(0.6, pipTranslatedFontScaleRaw)) }
        set {
            pipTranslatedFontScaleRaw = min(1.6, max(0.6, newValue))
            objectWillChange.send()
        }
    }

    /// 识别时保持屏幕常亮；切换后手动通知界面刷新
    var keepScreenOnWhileRecognizing: Bool {
        get { keepScreenOnRaw }
        set {
            keepScreenOnRaw = newValue
            objectWillChange.send()
        }
    }

    var aiAPIEndpoint: String {
        get { aiAPIEndpointRaw }
        set {
            let previous = aiAPIEndpointRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            aiAPIEndpointRaw = newValue
            if previous != normalizedAIAPIEndpoint { aiAPIConsentEndpoint = "" }
        }
    }

    var normalizedAIAPIEndpoint: String {
        aiAPIEndpointRaw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isAPIConfigured: Bool { !normalizedAIAPIEndpoint.isEmpty }

    /// 授权绑定到具体地址，原先配置过的用户也需要确认后才发送字幕。
    var hasAIAPIConsent: Bool {
        get { isAPIConfigured && aiAPIConsentEndpoint == normalizedAIAPIEndpoint }
        set { aiAPIConsentEndpoint = newValue ? normalizedAIAPIEndpoint : "" }
    }

    var apiKey: String { KeychainStore.read() ?? "" }

    func setAPIKey(_ key: String) {
        if key.isEmpty {
            KeychainStore.delete()
        } else {
            KeychainStore.save(key)
        }
    }
}