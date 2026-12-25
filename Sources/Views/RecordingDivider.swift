import SwiftUI

struct RecordingDivider: View {
    let date: Date

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 1)
            Text("继续录制 · \(date.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 1)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
    }
}
