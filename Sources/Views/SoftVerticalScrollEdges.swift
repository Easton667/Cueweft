import SwiftUI

extension View {
    func softVerticalScrollEdges() -> some View {
        scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
    }
}