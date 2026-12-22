import SwiftUI

struct LoadingContent<Value, Content: View>: View {
    let state: Loading<Value>
    let unavailable: String
    let icon: String
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        if let value = state.value {
            if let failure = state.failure {
                NoticePanel(title: "Refresh failed", icon: "exclamationmark.arrow.circlepath", severity: .elevated, details: [failure])
            }
            content(value)
        } else if let failure = state.failure {
            ContentUnavailableView(unavailable, systemImage: icon, description: Text(failure)).padding(.top, 60)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 80).accessibilityIdentifier("loading")
        }
    }
}

extension View {
    /// SwiftUI cancels the task of `refreshable` when the load changes the state of the page, so the page owns the task.
    func pullToRefresh(_ load: @escaping @MainActor () async -> Void) -> some View { modifier(PullToRefresh(load: load)) }
}

private struct PullToRefresh: ViewModifier {
    let load: @MainActor () async -> Void
    @State private var refresh: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .refreshable {
                let task = Task { await load() }
                refresh = task
                await task.value
            }
            .onDisappear { refresh?.cancel() }
    }
}
