import SwiftUI

struct ProjectNoticesView: View {
    var body: some View {
        List {
            NavigationLink("开源许可证与第三方声明") {
                NoticeTextView(title: "开源许可证与第三方声明", resource: "OpenSourceNotices")
            }
            NavigationLink("隐私与数据使用") {
                NoticeTextView(title: "隐私与数据使用", resource: "PrivacyAndServices")
            }
        }
        .softVerticalScrollEdges()
        .navigationTitle("许可与隐私")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NoticeTextView: View {
    let title: String
    let resource: String
    @State private var content: String?

    var body: some View {
        ScrollView {
            Text(verbatim: content ?? "")
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .softVerticalScrollEdges()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
               let text = try? String(contentsOf: url, encoding: .utf8) {
                content = text
            } else {
                content = "说明文件暂不可用。"
            }
        }
    }
}
