import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// 历史会话列表
struct TranscriptListView: View {

    @EnvironmentObject private var store: TranscriptStore
    @EnvironmentObject private var settings: SettingsStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openSession: TranscriptSession?
    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var pendingDeletion: Set<UUID> = []
    @State private var confirmsDeletion = false

    var body: some View {
        NavigationStack {
            Group {
                if store.isLoading && store.sessions.isEmpty {
                    ProgressView("正在加载历史记录…")
                } else if store.sessions.isEmpty {
                    ContentUnavailableView(
                        "暂无记录",
                        systemImage: "tray",
                        description: Text("完成一次实时字幕后，会话记录会显示在这里。")
                    )
                } else {
                    let rows = store.sessions
                    List {
                        ForEach(rows) { session in
                            historyRow(session)
                        }
                        .onDelete(perform: isSelecting ? nil : { offsets in
                            // 手势期间可能刚插入一场新录制，按用户看到的快照定位。
                            for index in offsets where rows.indices.contains(index) {
                                store.delete(rows[index])
                            }
                        })
                    }
                    .softVerticalScrollEdges()
                }
            }
            .navigationTitle(isSelecting ? "已选 \(selectedIDs.count) 项" : "历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !store.sessions.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(isSelecting ? "取消" : "多选") {
                            setSelecting(!isSelecting)
                        }
                    }
                }
                if isSelecting {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(selectedIDs.count == store.sessions.count ? "取消全选" : "全选") {
                            selectedIDs = selectedIDs.count == store.sessions.count ? [] : Set(store.sessions.map(\.id))
                        }
                    }
                    ToolbarItemGroup(placement: .bottomBar) {
                        ShareLink(
                            item: HistoryExport(sessions: store.sessions.filter { selectedIDs.contains($0.id) }),
                            preview: SharePreview("历史记录")
                        ) {
                            Label("分享", systemImage: "square.and.arrow.up")
                        }
                        .disabled(selectedIDs.isEmpty)
                        Spacer()
                        Button(role: .destructive) {
                            pendingDeletion = selectedIDs
                            confirmsDeletion = true
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .disabled(selectedIDs.isEmpty)
                    }
                }
            }
            .confirmationDialog("删除选中的 \(pendingDeletion.count) 条记录？", isPresented: $confirmsDeletion, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    store.sessions.filter { pendingDeletion.contains($0.id) }.forEach { store.delete($0) }
                    setSelecting(false)
                }
                Button("取消", role: .cancel) {}
            }
            .onChange(of: store.sessions.map(\.id)) { _, ids in
                guard isSelecting else { return }
                selectedIDs.formIntersection(ids)
                if ids.isEmpty { setSelecting(false) }
            }
            .navigationDestination(item: $openSession) { session in
                TranscriptDetailView(session: session)
            }
        }
    }

    private func setSelecting(_ enabled: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            selectedIDs.removeAll()
            isSelecting = enabled
        }
    }

    private func historyRow(_ session: TranscriptSession) -> some View {
        let selected = selectedIDs.contains(session.id)
        return Button {
            if !isSelecting {
                openSession = session
            } else if selected {
                selectedIDs.remove(session.id)
            } else {
                selectedIDs.insert(session.id)
            }
        } label: {
            HStack(spacing: 0) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 24)
                    .frame(width: isSelecting ? 34 : 0, alignment: .leading)
                    .opacity(isSelecting ? 1 : 0)
                    .clipped()
                    .accessibilityHidden(true)
                sessionRow(session)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .opacity(isSelecting ? 0 : 1)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected && isSelecting ? .isSelected : [])
    }

    private func sessionRow(_ session: TranscriptSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titleText(for: session))
                .font(.headline)
            Text(detailText(for: session))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func titleText(for session: TranscriptSession) -> String {
        switch settings.recordTitleStyle {
        case .time:
            return session.startedAt.formatted(date: .abbreviated, time: .shortened)
        case .snippet:
            if let first = session.segments.first?.originalText, !first.isEmpty {
                return String(first.prefix(24))
            }
            return "未命名记录"
        case .aiTitle:
            if let firstLine = session.summary?
                .components(separatedBy: .newlines)
                .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return String(firstLine.prefix(30))
            }
            // 尚无摘要时暂显示时间；在会话详情生成 AI 摘要后即生效
            return session.startedAt.formatted(date: .abbreviated, time: .shortened)
        }
    }

    private func detailText(for session: TranscriptSession) -> String {
        let source = LanguageOption.option(for: session.sourceLanguageIdentifier).displayName
        let target = LanguageOption.option(for: session.targetLanguageIdentifier).displayName
        return "\(source) → \(target) · \(session.segments.count) 条字幕"
    }
}

/// 用户分享时才生成 UTF-8 文本文件，供系统分享面板发送。
private struct HistoryExport: Transferable {
    let sessions: [TranscriptSession]

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { (export: HistoryExport) in
            let fileManager = FileManager.default
            let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

            let filename = export.sessions.count == 1 ? "Cueweft-会话.txt" : "Cueweft-历史记录.txt"
            let file = directory.appendingPathComponent(filename)
            let text = export.sessions.map { $0.exportText() }.joined(separator: "\n\n────────\n\n")
            try text.write(to: file, atomically: true, encoding: .utf8)
            return SentTransferredFile(file)
        }
    }
}

/// 单次会话详情（AI 摘要 + 分段查看 + 分享导出）
private struct TranscriptDetailView: View {

    @EnvironmentObject private var viewModel: LiveSessionViewModel
    @EnvironmentObject private var store: TranscriptStore
    @EnvironmentObject private var aiService: AIService
    /// 订阅设置变化，AI 引擎切换后摘要按钮状态即时刷新
    @EnvironmentObject private var settings: SettingsStore

    private let initialSession: TranscriptSession
    @State private var summaryProgress: TranscriptSummaryProgress?
    @State private var summaryError: String?
    @State private var revealSummary = false
    @State private var summaryTextRequest: TextSelectionRequest?
    @State private var translationRequest: SummaryTranslationSheet.Request?
    /// 单词释义弹窗
    @State private var wordLookupRequest: WordLookupRequest?

    init(session: TranscriptSession) {
        initialSession = session
    }

    private var session: TranscriptSession {
        store.sessions.first { $0.id == initialSession.id } ?? initialSession
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                let snapshot = session
                LazyVStack(spacing: 0) {
                    if let summary = snapshot.summary {
                        summaryCard(summary, in: snapshot)
                            .id("history-summary")
                            .transition(.blurReplace)
                    }
                    ForEach(snapshot.segments.enumerated(), id: \.element.id) { index, segment in
                        let boundary = snapshot.continuations?.first { $0.firstSegmentID == segment.id }
                        if let boundary {
                            if let previous = boundary.previousSummary {
                                DisclosureGroup("续录前的摘要") {
                                    Text(previous)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .font(.subheadline)
                                .padding(.horizontal, 20)
                                .padding(.top, 16)
                            }
                            RecordingDivider(date: boundary.startedAt)
                        } else if segment.startsTopic == true {
                            Divider().padding(.horizontal, 20).padding(.top, 16)
                        }
                        let previousSpeaker = index > 0 && boundary == nil ? snapshot.segments[index - 1].speaker : nil
                        historyCaptionRow(
                            segment,
                            name: historySpeakerName(for: segment.speaker, in: snapshot),
                            after: previousSpeaker,
                            hasPrevious: index > 0 || snapshot.summary != nil
                        )
                    }
                }
                .padding(.vertical, 12)
            }
            .softVerticalScrollEdges()
            .onChange(of: revealSummary) { _, _ in
                proxy.scrollTo("history-summary", anchor: .top)
            }
        }
        .overlay(alignment: .top) {
            SummaryProgressBanner(progress: summaryProgress)
        }
        // 与实时字幕页一致：用系统背景色作底，气泡的 secondary 底色和描边才清晰
        .background(Color(.systemBackground))
        .navigationTitle("会话详情")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $summaryTextRequest) { TextSelectionSheet(request: $0) }
        .sheet(item: $translationRequest) { SummaryTranslationSheet(request: $0) }
        .wordLookupSheet($wordLookupRequest)
        .alert("摘要未生成", isPresented: Binding(
            get: { summaryError != nil },
            set: { if !$0 { summaryError = nil } }
        )) {
            Button("好", role: .cancel) { summaryError = nil }
        } message: {
            Text(summaryError ?? "")
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("继续识别") {
                    guard viewModel.canContinueRecording else { return }
                    viewModel.clearSegments()
                    viewModel.continuation = session
                    viewModel.selectedTab = 0
                }
                .disabled(!viewModel.canContinueRecording)
                .accessibilityHint("返回实时字幕，点击录制按钮后接续当前记录")
                summarizeButton
                ShareLink(item: HistoryExport(sessions: [session]), preview: SharePreview("会话记录")) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
    }

    private func summaryCard(_ text: String, in session: TranscriptSession) -> some View {
        TranscriptSummaryCard(
            summary: text,
            onSelectText: {
                summaryTextRequest = TextSelectionRequest(title: "选择摘要文本", text: text)
            },
            onTranslateSummary: {
                translationRequest = SummaryTranslationSheet.Request(
                    text: text,
                    source: LanguageOption.option(for: session.sourceLanguageIdentifier),
                    target: LanguageOption.option(for: session.targetLanguageIdentifier)
                )
            },
            onWordTap: lookupWord
        )
    }

    private func lookupWord(_ word: String, in sentence: String) {
        wordLookupRequest = WordLookupRequest(word: word, sentence: sentence)
    }

    private func historySpeakerName(for speaker: CaptionSpeaker?, in session: TranscriptSession) -> String? {
        guard settings.speakerNameRecognitionEnabled, let speaker else { return nil }
        return session.speakerNames?[speaker.number]
    }

    private func historyCaptionRow(
        _ segment: CaptionSegment,
        name: String?,
        after previousSpeaker: CaptionSpeaker?,
        hasPrevious: Bool
    ) -> some View {
        CaptionSegmentRow(
            source: .history(segment),
            suppressChineseTranslation: segment.isChineseSpeech == true && segment.displayTranslatedText == nil,
            onPolishRequest: { polish(segment) },
            onWordTap: lookupWord,
            speaker: segment.speaker
        )
        .captionRow(speaker: segment.speaker, name: name, after: previousSpeaker, hasPrevious: hasPrevious)
    }

    // MARK: - AI 摘要

    private var summarizeButton: some View {
        Button {
            summarize()
        } label: {
            Image(systemName: "sparkles")
        }
        .disabled(summaryProgress != nil)
        .accessibilityLabel("生成 AI 摘要")
    }

    private func summarize() {
        guard summaryProgress == nil else { return }
        let snapshot = session
        summaryProgress = .summarizing
        Task {
            defer { summaryProgress = nil }
            do {
                let summary = try await aiService.summarize(session: snapshot) { progress in
                    summaryProgress = progress
                }
                withAnimation(.easeOut(duration: 0.34)) {
                    store.setSummary(summary, for: snapshot, overwrite: true)
                }
                revealSummary.toggle()
            } catch {
                summaryError = (error as? TranscriptSummaryError)?.errorDescription
                    ?? "AI 请求失败，请检查引擎配置或网络后重试。"
            }
        }
    }

    /// 长按字幕行触发 AI 润色，并把结果写回当前会话
    private func polish(_ segment: CaptionSegment) {
        let snapshot = session
        Task {
            guard let polished = await aiService.polish(
                segment: segment,
                targetLanguage: segment.isChineseSpeech == true ? snapshot.sourceLanguageIdentifier : snapshot.targetLanguageIdentifier
            ) else { return }
            store.updateSegment(segment.id, in: snapshot.id) { $0.polishedText = polished }
        }
    }
}
