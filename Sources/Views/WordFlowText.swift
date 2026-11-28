import NaturalLanguage
import SwiftUI
import UIKit

/// 把句子拆成可点击单词的文本视图：单击查词，横向滑动可选中一组单词并翻译
struct WordFlowText: View {
    let text: String
    let font: Font
    var color: Color = .primary
    var onWordTap: (String) -> Void

    @State private var wordFrames: [Int: CGRect] = [:]
    @State private var selection: ClosedRange<Int>?
    @State private var selectionAnchor: Int?

    private let coordinateSpace = "wordFlow"

    var body: some View {
        let pieces = WordTokenizer.pieces(in: text)
        FlowLayout(spacing: 0, lineSpacing: 2) {
            ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                if let word = piece.word, let wordIndex = piece.wordIndex {
                    Text(piece.text)
                        .font(font)
                        .foregroundStyle(color)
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
                        .onTapGesture { onWordTap(word) }
                } else {
                    Text(piece.text)
                        .font(font)
                        .foregroundStyle(color)
                }
            }
        }
        .coordinateSpace(name: coordinateSpace)
        .onPreferenceChange(WordFramePreferenceKey.self) { wordFrames = $0 }
        .gesture(HorizontalWordPan(
            canStartAt: { isOverWord($0) },
            onDrag: { start, location in updateSelection(from: start, to: location) },
            onEnd: { finishSelection(pieces: pieces) },
            onCancel: { resetSelection() }
        ))
        .onDisappear { resetSelection() }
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
        selection = min(anchor, current)...max(anchor, current)
    }

    private func finishSelection(pieces: [WordPiece]) {
        defer { resetSelection() }
        guard let range = selection, range.lowerBound != range.upperBound else { return }
        // 按原文拼接，中文等无空格语言不额外插入空格。
        let phrase = pieces
            .filter { piece in
                guard let index = piece.wordIndex else { return false }
                return range.contains(index)
            }
            .map(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !phrase.isEmpty { onWordTap(phrase) }
    }

    private func resetSelection() {
        selectionAnchor = nil
        selection = nil
    }

    /// 找到坐标所在的单词；落在词间空隙或跨行时取最近的一个
    private func wordIndex(at point: CGPoint) -> Int? {
        if let hit = wordFrames.first(where: { $0.value.contains(point) })?.key {
            return hit
        }
        let sameLine = wordFrames.filter {
            point.y >= $0.value.minY && point.y <= $0.value.maxY
        }
        if let nearest = sameLine.min(by: {
            abs($0.value.midX - point.x) < abs($1.value.midX - point.x)
        }) {
            return nearest.key
        }
        return wordFrames.min(by: {
            hypot($0.value.midX - point.x, $0.value.midY - point.y)
                < hypot($1.value.midX - point.x, $1.value.midY - point.y)
        })?.key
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
        return pieces
    }
}

// MARK: - 自动换行布局

/// 简单的横向流式布局：放不下时换行，用于逐词排列
struct FlowLayout: Layout {
    var spacing: CGFloat = 0
    var lineSpacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            usedWidth = max(usedWidth, x)
            lineHeight = max(lineHeight, size.height)
        }
        let width = maxWidth.isFinite ? maxWidth : usedWidth
        return CGSize(width: width, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
