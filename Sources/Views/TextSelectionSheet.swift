import SwiftUI
import UIKit

struct TextSelectionRequest: Identifiable {
    let id = UUID()
    let title: String
    let text: String
}

struct TextSelectionSheet: View {
    let request: TextSelectionRequest
    let polishTitle: String
    let onPolish: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    init(request: TextSelectionRequest, polishTitle: String = "AI 润色译文", onPolish: (() -> Void)? = nil) {
        self.request = request
        self.polishTitle = polishTitle
        self.onPolish = onPolish
    }

    var body: some View {
        NavigationStack {
            SelectableTextArea(text: request.text)
                .padding()
                .navigationTitle(request.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button("拷贝全文", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = request.text
                        }
                        if let onPolish {
                            Spacer()
                            Button(polishTitle, systemImage: "sparkles") {
                                dismiss()
                                onPolish()
                            }
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

struct SelectableTextArea: UIViewRepresentable {
    let text: String
    /// 摘要阅读页由外层统一滚动，选文页仍使用系统文本视图自身的滚动。
    var inline = false
    var secondary = false

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.adjustsFontForContentSizeCategory = true
        if inline {
            view.isScrollEnabled = false
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
        } else {
            view.font = .preferredFont(forTextStyle: .body)
        }
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard inline else {
            if view.text != text { view.text = text }
            return
        }
        let font = UIFont.preferredFont(forTextStyle: secondary ? .subheadline : .body)
        let color: UIColor = secondary ? .secondaryLabel : .label
        guard view.text != text || view.font != font || view.textColor != color else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        view.attributedText = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph
        ])
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard inline, let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }
}
