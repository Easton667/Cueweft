import SwiftUI
import Translation

/// 根视图：实时字幕 / 历史 / 设置 三个页签（使用系统浮动液态玻璃 Tab 栏）
struct RootTabView: View {
    @EnvironmentObject private var viewModel: LiveSessionViewModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var configuredPair: TranslationLanguagePair?
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        TabView {
            Tab("实时字幕", systemImage: "captions.bubble") {
                LiveCaptionsView()
            }
            Tab("历史", systemImage: "list.bullet.rectangle") {
                TranscriptListView()
            }
            Tab("设置", systemImage: "gearshape") {
                SettingsView()
            }
        }
        .task(id: languagePair) {
            let pair = languagePair
            let selected = await translationConfiguration(for: pair)
            guard !Task.isCancelled, pair == languagePair else { return }
            configuration = selected
            configuredPair = pair
        }
        .translationTask(configuredPair == languagePair ? configuration : nil) { session in
            await viewModel.keepTranslationSessionAlive(session)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // 放在根视图：分屏/切换页签时字幕页不一定收到生命周期回调
            viewModel.handleScenePhase(phase)
        }
    }

    private var languagePair: TranslationLanguagePair {
        TranslationLanguagePair(source: sourceLanguage, target: targetLanguage)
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

    private var sourceLanguage: Locale.Language {
        Locale.Language(identifier: settings.sourceLanguageIdentifier)
    }

    private var targetLanguage: Locale.Language {
        Locale.Language(identifier: settings.targetLanguageIdentifier)
    }
}
