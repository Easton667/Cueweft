import NaturalLanguage
import SwiftUI
import UIKit

/// 点词和横向划词共用同一入口，并把当前句子或摘要段落一起传给查词服务。
struct WordFlowText: View {
    // 缓存当前气泡的原文分词，点按、划词和译文返回时复用。
    @State private var tokens = TokenCache()

    private final class TokenCache {
        private var source: String?
        private var cachedPieces: [WordPiece] = []

        func pieces(in text: String) -> [WordPiece] {
            if source != text {
                cachedPieces = WordTokenizer.pieces(in: text)
                source = text
            }
            return cachedPieces
        }
    }

    let text: String
    var font: Font = .body
    var reveal: LiveCaptionReveal? = nil
    let onWordTap: ((_ word: String, _ sentence: String) -> Void)?

    @State private var wordFrames: [Int: CGRect] = [:]
    @State private var selection: ClosedRange<Int>?
    @State private var selectionAnchor: Int?

    private let coordinateSpace = "wordFlow"

    var body: some View {
        let pieces = tokens.pieces(in: text)
        FlowLayout {
            ForEach(pieces.enumerated(), id: \.offset) { _, piece in
                if let word = piece.word, let wordIndex = piece.wordIndex {
                    pieceText(piece)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.accentColor.opacity(isSelected(wordIndex) ? 0.22 : 0))
                                .padding(.horizontal, -2)
                                .padding(.vertical, -1)
                        )
                        .contentShape(Rectangle())
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: WordFramePreferenceKey.self,
                                    value: [wordIndex: proxy.frame(in: .named(coordinateSpace))]
                                )
                            }
                        )
                        .onTapGesture { onWordTap?(word, text) }
                } else {
                    pieceText(piece)
                }
            }
        }
        .font(font)
        .foregroundStyle(.primary)
        .coordinateSpace(name: coordinateSpace)
        .onPreferenceChange(WordFramePreferenceKey.self) { wordFrames = $0 }
        .gesture(HorizontalWordPan(
            canStartAt: { onWordTap != nil && isOverWord($0) },
            onDrag: { start, location in updateSelection(from: start, to: location) },
            onEnd: { finishSelection(pieces: pieces) },
            onCancel: { resetSelection() }
        ))
        .onDisappear { resetSelection() }
    }

    // 用同一个 Text 测量词宽。模糊绘制只覆盖新增字形，不能改变换行或点击区域。
    private func pieceText(_ piece: WordPiece) -> some View {
        let part = reveal?.portion(piece.text, startingAt: piece.offset)
        return Text(verbatim: piece.text)
            .opacity(part == nil ? 1 : 0)
            .overlay(alignment: .leading) {
                if let part {
                    LiveCaptionText(text: piece.text, reveal: part)
                        .fixedSize()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private func isSelected(_ index: Int) -> Bool {
        selection?.contains(index) ?? false
    }

    private func isOverWord(_ point: CGPoint) -> Bool {
        wordFrames.values.contains { $0.contains(point) }
    }

    private func updateSelection(from start: CGPoint, to location: CGPoint) {
        if selectionAnchor == nil {
            selectionAnchor = wordFrames.first { $0.value.contains(start) }?.key
        }
        guard let anchor = selectionAnchor, let current = wordIndex(at: location) else { return }
        let range = min(anchor, current)...max(anchor, current)
        if selection != range { selection = range }
    }

    private func finishSelection(pieces: [WordPiece]) {
        defer { resetSelection() }
        guard let range = selection, range.lowerBound != range.upperBound else { return }
        // 保留两端之间的原文，包括分词器未标作单词的数字和符号。
        guard let first = pieces.firstIndex(where: { $0.wordIndex == range.lowerBound }),
              let last = pieces.lastIndex(where: { $0.wordIndex == range.upperBound }) else { return }
        let phrase = pieces[first...last].map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !phrase.isEmpty { onWordTap?(phrase, text) }
    }

    private func resetSelection() {
        selectionAnchor = nil
        selection = nil
    }

    /// 找到坐标所在的单词；落在词间空隙或跨行时取最近的一个
    private func wordIndex(at point: CGPoint) -> Int? {
        var sameLine: Int?
        var closest: Int?
        var minX = CGFloat.infinity
        var minDistance = CGFloat.infinity
        for (index, frame) in wordFrames {
            if frame.contains(point) { return index }
            let dx = abs(frame.midX - point.x)
            if point.y >= frame.minY, point.y <= frame.maxY, dx < minX {
                minX = dx
                sameLine = index
            }
            guard sameLine == nil else { continue }
            let dy = frame.midY - point.y
            let distance = dx * dx + dy * dy
            if distance < minDistance {
                closest = index
                minDistance = distance
            }
        }
        return sameLine ?? closest
    }
}

/// 在 UIKit 尚未接受拖动时判断方向，竖滑可以从单词上直接开始。
private struct HorizontalWordPan: UIGestureRecognizerRepresentable {
    let canStartAt: (CGPoint) -> Bool
    let onDrag: (CGPoint, CGPoint) -> Void
    let onEnd: () -> Void
    let onCancel: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, canStartAt: canStartAt)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canStartAt = canStartAt
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began, .changed, .ended:
            guard let start = context.coordinator.startLocation else { return }
            onDrag(start, context.converter.localLocation)
            if pan.state == .ended {
                context.coordinator.startLocation = nil
                onEnd()
            }
        case .cancelled, .failed:
            context.coordinator.startLocation = nil
            onCancel()
        default:
            break
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private let converter: CoordinateSpaceConverter
        var canStartAt: (CGPoint) -> Bool
        var startLocation: CGPoint?

        init(converter: CoordinateSpaceConverter, canStartAt: @escaping (CGPoint) -> Bool) {
            self.converter = converter
            self.canStartAt = canStartAt
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            startLocation = nil
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let motion = converter.localTranslation ?? pan.translation(in: pan.view)
            let direction = motion == .zero ? converter.localVelocity ?? pan.velocity(in: pan.view) : motion
            guard abs(direction.x) > abs(direction.y) * 1.3 else { return false }
            let location = converter.localLocation
            let start = CGPoint(x: location.x - motion.x, y: location.y - motion.y)
            guard canStartAt(start) else { return false }
            startLocation = start
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // 列表等横滑识别器判断方向。竖向时它立即失败，列表接管滚动。
            guard let scrollView = otherGestureRecognizer.view as? UIScrollView else { return false }
            return otherGestureRecognizer === scrollView.panGestureRecognizer
        }
    }
}

/// 记录每个单词在文本坐标系中的位置，用于滑选命中
private struct WordFramePreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - 分词

private struct WordPiece {
    var offset = 0
    var text: String
    var word: String?
    /// 单词序号（不含空格 / 标点），用于滑选范围
    var wordIndex: Int?
}

private enum WordTokenizer {
    /// 用 NaturalLanguage 分词；单词之间的空格、标点跟随前一个词，避免换行时行首出现空隙
    static func pieces(in text: String) -> [WordPiece] {
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var pieces: [WordPiece] = []
        var cursor = text.startIndex
        var nextWordIndex = 0

        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let gap = String(text[cursor..<range.lowerBound])
            if !gap.isEmpty {
                if pieces.indices.contains(pieces.count - 1) {
                    pieces[pieces.count - 1].text += gap
                } else {
                    pieces.append(WordPiece(text: gap, word: nil, wordIndex: nil))
                }
            }
            let token = String(text[range])
            let isWord = token.rangeOfCharacter(from: .letters) != nil
            pieces.append(
                WordPiece(
                    text: token,
                    word: isWord ? token : nil,
                    wordIndex: isWord ? nextWordIndex : nil
                )
            )
            if isWord { nextWordIndex += 1 }
            cursor = range.upperBound
            return true
        }

        if cursor < text.endIndex {
            let tail = String(text[cursor...])
            if !tail.isEmpty {
                if pieces.indices.contains(pieces.count - 1) {
                    pieces[pieces.count - 1].text += tail
                } else {
                    pieces.append(WordPiece(text: tail, word: nil, wordIndex: nil))
                }
            }
        }
        var offset = 0
        for index in pieces.indices {
            pieces[index].offset = offset
            offset += pieces[index].text.count
        }
        return pieces
    }
}

// MARK: - 自动换行布局

/// 简单的横向流式布局：放不下时换行，用于逐词排列
private struct FlowLayout: Layout {
    private let lineSpacing: CGFloat = 2

    struct Cache {
        let sizes: [CGSize]
        var frames: [CGRect] = []
        var width: CGFloat?
        var size = CGSize.zero
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        arrange(width: proposal.width ?? .infinity, cache: &cache)
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        arrange(width: bounds.width, cache: &cache)
        for (subview, frame) in zip(subviews, cache.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    /// 测量与落位共用一份布局。窗口宽度改变时重新换行，子视图改变时由 SwiftUI 重建缓存。
    private func arrange(width: CGFloat, cache: inout Cache) {
        guard cache.width != width else { return }
        cache.width = width
        cache.frames.removeAll(keepingCapacity: true)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for size in cache.sizes {
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            cache.frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width
            usedWidth = max(usedWidth, x)
            lineHeight = max(lineHeight, size.height)
        }
        cache.size = CGSize(width: width.isFinite ? width : usedWidth, height: y + lineHeight)
    }
}
