import SwiftUI
import Translation

/// 根视图：实时字幕 / 历史 / 设置 三个页签（使用系统浮动液态玻璃 Tab 栏）
struct RootTabView: View {
    @EnvironmentObject private var viewModel: LiveSessionViewModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let pair = languagePair
        return TabView(selection: $viewModel.selectedTab) {
            Tab("实时字幕", systemImage: "captions.bubble", value: 0) {
                LiveCaptionsView()
            }
            Tab("历史", systemImage: "list.bullet.rectangle", value: 1) {
                TranscriptListView()
            }
            Tab("设置", systemImage: "gearshape", value: 2) {
                SettingsView()
            }
        }
        .background {
            TranslationSessionHost(pair: pair, service: viewModel.translationService,
                                   revision: viewModel.translationRevision)
            if viewModel.languagePolicy.mode == .reverse, viewModel.recordingLanguagePair != nil {
                TranslationSessionHost(
                    pair: TranslationLanguagePair(source: pair.target, target: pair.source),
                    service: viewModel.reverseTranslationService,
                    revision: viewModel.reverseTranslationRevision
                )
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // 放在根视图：分屏/切换页签时字幕页不一定收到生命周期回调
            viewModel.handleScenePhase(phase)
        }
    }

    private var languagePair: TranslationLanguagePair {
        viewModel.recordingLanguagePair ?? TranslationLanguagePair(
            source: Locale.Language(identifier: settings.sourceLanguageIdentifier),
            target: Locale.Language(identifier: settings.targetLanguageIdentifier)
        )
    }
}

/// 两个方向独立管理系统会话、排队和缓存，避免英文和中文回填互相取消。
private struct TranslationSessionHost: View {
    let pair: TranslationLanguagePair
    let service: any TextTranslating
    let revision: Int
    @State private var configuredPair: TranslationLanguagePair?
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .task(id: pair) {
                guard !Task.isCancelled else { return }
                service.setLanguagePair(source: pair.source, target: pair.target)
                let selected = await translationConfiguration(for: pair)
                guard !Task.isCancelled else { return }
                configuration = selected
                configuredPair = pair
            }
            .translationTask(configuredPair == pair ? configuration : nil) { session in
                guard !Task.isCancelled, configuredPair == pair,
                      let token = service.attach(session: session, for: pair) else { return }
                defer { service.detach(token: token) }
                let lifetime = AsyncStream<Void>.makeStream()
                defer { lifetime.continuation.finish() }
                for await _ in lifetime.stream { }
            }
            .onChange(of: revision) { _, _ in
                if configuredPair == pair { configuration?.invalidate() }
            }
    }

    // 只在低延迟模型已安装时切换，其他情况保留系统默认的下载和翻译流程。
    private func translationConfiguration(for pair: TranslationLanguagePair) async -> TranslationSession.Configuration {
        if #available(iOS 26.4, *) {
            let availability = LanguageAvailability(preferredStrategy: .lowLatency)
            if await availability.status(from: pair.source, to: pair.target) == .installed {
                return .init(source: pair.source, target: pair.target, preferredStrategy: .lowLatency)
            }
        }
        return .init(source: pair.source, target: pair.target)
    }
}
