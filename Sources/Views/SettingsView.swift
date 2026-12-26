import SwiftUI

/// 设置页：实时字幕、说话人、字幕浮窗、记录与 AI
struct SettingsView: View {

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var viewModel: LiveSessionViewModel
    @EnvironmentObject private var aiService: AIService
    @EnvironmentObject private var speakerDiarization: SpeakerDiarizationService

    @State private var apiKeyInput = ""
    @State private var apiKeyLoaded = false

    var body: some View {
        NavigationStack {
            Form {
                captionSection
                smartTurnsSection
                speakerSection
                floatingCaptionSection
                historyAndAISection
                Section {
                    #if CUEWEFT_DIAGNOSTICS
                    NavigationLink {
                        DiagnosticsView(viewModel: viewModel)
                    } label: {
                        Label("调试工具", systemImage: "waveform.path.ecg")
                    }
                    #endif
                    NavigationLink {
                        ProjectNoticesView()
                    } label: {
                        Label("许可与隐私", systemImage: "doc.text")
                    }
                }
                settingsFooter
            }
            .softVerticalScrollEdges()
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if !apiKeyLoaded {
                    apiKeyInput = settings.apiKey
                    apiKeyLoaded = true
                }
                // 已开启实验但模型缺失（首装/被系统清理）时自动补下载
                if settings.speakerDiarizationExperiment {
                    Task { await speakerDiarization.prepareModel() }
                }
            }
        }
    }

    private var captionSection: some View {
        Section {
            Picker("音频来源", selection: Binding(
                get: { settings.audioSourceMode.rawValue },
                set: { viewModel.setAudioSourceMode(AudioSourceMode(rawValue: $0) ?? .microphone) }
            )) {
                ForEach(AudioSourceMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            }
            Toggle("实时翻译", isOn: Binding(
                get: { settings.realtimeTranslationEnabled },
                set: { viewModel.setRealtimeTranslationEnabled($0) }
            ))
            Picker("英译中时听到中文", selection: Binding(
                get: { settings.chineseSpeechMode },
                set: { value in
                    settings.chineseSpeechMode = value
                    settings.objectWillChange.send()
                }
            )) {
                ForEach(ChineseSpeechMode.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .disabled(!viewModel.canContinueRecording)
            Toggle("识别时保持屏幕常亮", isOn: Binding(
                get: { settings.keepScreenOnWhileRecognizing },
                set: { settings.keepScreenOnWhileRecognizing = $0 }
            ))
        } header: {
            Text("实时字幕")
        } footer: {
            Text("英译中可同时识别英语和普通话。首次使用可能需要下载系统中文语音模型。关闭实时翻译时只显示原文。")
        }
    }

    private var smartTurnsSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { settings.smartTurnsEnabled },
                set: { enabled in
                    settings.smartTurnsEnabled = enabled
                    settings.objectWillChange.send()
                    if enabled { viewModel.turns.prepare() } else { viewModel.turns.disable() }
                }
            )) {
                Label("智能分段与续接", systemImage: "text.bubble")
            }
            .disabled(!viewModel.canContinueRecording)

            if settings.smartTurnsEnabled {
                HStack {
                    Text(viewModel.turns.status).font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    if viewModel.turns.preparing { ProgressView().controlSize(.small) }
                    if viewModel.turns.failed { Button("重试") { viewModel.turns.prepare() } }
                }
            }
        } header: {
            Text("对话处理")
        } footer: {
            if !viewModel.canContinueRecording {
                Text("停止识别后可更改此选项。")
            } else {
                Text("首次开启需下载约 18 MB，音频在本机分析。使用已授权的自定义 AI 时，会发送相关字幕上下文以判断续接、话题和译文。")
            }
        }
    }

    private var speakerSection: some View {
        Section {
            Toggle("本地说话人分组（实验）", isOn: speakerExperimentBinding)
            Toggle("AI 从字幕推断姓名", isOn: Binding(
                get: { settings.speakerNameRecognitionEnabled },
                set: { viewModel.setSpeakerNameRecognitionEnabled($0) }
            ))
            .disabled(!settings.speakerDiarizationExperiment)

            if settings.speakerDiarizationExperiment {
                speakerStatusRow
            }
        } header: {
            Text("说话人")
        } footer: {
            if settings.speakerDiarizationExperiment, settings.speakerNameRecognitionEnabled {
                if aiService.isAvailable {
                    Text("使用自定义 AI API 时会发送近期字幕原文。姓名随会话保存在本机。")
                } else {
                    Text("推断姓名需要可用的 AI 引擎，可在「记录与 AI」中设置。")
                }
            } else if settings.speakerDiarizationExperiment {
                Text("标注设置在下次开始识别时生效。")
            }
        }
    }

    private var speakerStatusRow: some View {
        LabeledContent("标注状态") {
            HStack(spacing: 6) {
                if speakerDiarization.isPreparingModel {
                    ProgressView().controlSize(.mini)
                }
                Text(speakerDiarization.statusText)
            }
            .foregroundStyle(.secondary)
        }
    }

    /// 开关打开时立即预下载模型，不必先开始识别
    private var speakerExperimentBinding: Binding<Bool> {
        Binding(
            get: { settings.speakerDiarizationExperiment },
            set: { enabled in
                settings.speakerDiarizationExperiment = enabled
                settings.objectWillChange.send()
                if enabled {
                    Task { await speakerDiarization.prepareModel() }
                } else {
                    viewModel.cancelSpeakerNameAnalysis()
                }
            }
        )
    }

    private var floatingCaptionSection: some View {
        Section {
            Picker("显示方式", selection: Binding(
                get: { settings.visualMode.rawValue },
                set: { settings.visualMode = VisualMode(rawValue: $0) ?? .auto }
            )) {
                ForEach(VisualMode.allCases) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            }
            Toggle("录制时自动开启浮窗", isOn: $settings.autoStartLiveActivity)
            DisclosureGroup("画中画设置") {
                pictureInPictureSettings
            }
        } header: {
            Text("字幕浮窗")
        }
    }

    @ViewBuilder
    private var pictureInPictureSettings: some View {
        Picker("形状", selection: Binding(
            get: { settings.pipShape.rawValue },
            set: { settings.pipShape = PiPShape(rawValue: $0) ?? .standard }
        )) {
            ForEach(PiPShape.allCases) { shape in
                Text(shape.displayName).tag(shape.rawValue)
            }
        }
        pipFontScaleRow(
            title: "原文字号",
            value: Binding(
                get: { settings.pipOriginalFontScale },
                set: { settings.pipOriginalFontScale = $0 }
            )
        )
        pipFontScaleRow(
            title: "译文字号",
            value: Binding(
                get: { settings.pipTranslatedFontScale },
                set: { settings.pipTranslatedFontScale = $0 }
            )
        )
    }

    /// 画中画字号滑块：标题 + 百分比，范围 60%–160%
    private func pipFontScaleRow(title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: 0.6...1.6, step: 0.05)
                .accessibilityLabel(title)
        }
    }

    private var historyAndAISection: some View {
        Section {
            Picker("记录标题", selection: Binding(
                get: { settings.recordTitleStyle.rawValue },
                set: { settings.recordTitleStyle = RecordTitleStyle(rawValue: $0) ?? .time }
            )) {
                ForEach(RecordTitleStyle.allCases) { style in
                    Text(style.displayName).tag(style.rawValue)
                }
            }
            Picker("AI 引擎", selection: Binding(
                get: { settings.aiProviderMode.rawValue },
                set: { settings.aiProviderMode = AIProviderMode(rawValue: $0) ?? .auto }
            )) {
                ForEach(AIProviderMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            }
            LabeledContent("AI 状态", value: aiService.statusText)
            if settings.aiProviderMode == .api {
                apiSettings
            } else if settings.aiProviderMode == .auto {
                DisclosureGroup("自定义 AI API") {
                    apiSettings
                }
            }
        } header: {
            Text("记录与 AI")
        } footer: {
            Text("AI 用于字幕分段、摘要和译文润色。")
        }
    }

    @ViewBuilder
    private var apiSettings: some View {
        TextField("API 地址（OpenAI 兼容）", text: $settings.aiAPIEndpoint)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        TextField("模型名称", text: $settings.aiAPIModel)
            .autocorrectionDisabled()
        SecureField("API Key（可选）", text: $apiKeyInput)
            .onChange(of: apiKeyInput) { _, newValue in
                settings.setAPIKey(newValue)
            }
        Toggle("同意向该地址发送字幕文本", isOn: $settings.hasAIAPIConsent)
            .disabled(!settings.isAPIConfigured)
        Text("断句、摘要、润色、查词和姓名推断会把相关字幕文本发送到你填写的地址。智能续接还可能包含历史摘要、译文与称呼。服务方的条款和隐私政策适用。")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private var settingsFooter: some View {
        VStack(spacing: 0) {
            Text("内部版本号 \(buildNumber)")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if let profileURL = URL(string: "https://github.com/Easton667") {
                Link(destination: profileURL) {
                    Image(decorative: "GitHubMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开 GitHub 个人主页")
            }
        }
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var buildNumber: String {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        #if CUEWEFT_DIAGNOSTICS
        return "\(build) · 诊断版"
        #else
        return "\(build) · 普通版"
        #endif
    }
}