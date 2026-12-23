import SwiftUI

struct StatusDot: View {
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if live && !reduced && phase == .active { Pulse() }
            else { Circle() }
        }.frame(width: 6, height: 6)
    }

    private struct Pulse: View {
        @ViewState private var dim = false
        var body: some View {
            Circle().opacity(dim ? 0.5 : 1)
                .onAppear {
                    withAnimation(.easeInOut(duration: 1.35).repeatForever()) { dim = true }
                }
        }
    }
}

struct EditFeedback: ViewModifier {
    let revision: UInt64
    @Environment(\.accessibilityReduceMotion) private var reduced
    @ViewState private var opacity = 1.0

    func body(content: Content) -> some View {
        content.opacity(opacity)
            .onChange(of: revision) { _ in if !reduced { opacity = 0.78 } }
            .task(id: opacity) {
                guard opacity < 1 else { return }
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.18)) { opacity = 1 }
            }
    }
}
