import SwiftUI

struct ComposeFileLink: View {
    let project: ComposeProject
    let host: Host

    var body: some View {
        NavigationLink {
            ComposeFilePage(hostID: host.id, project: project)
        } label: {
            DestinationRow(title: "Compose file", icon: "doc.text", color: .action)
        }
        .buttonStyle(CardButtonStyle())
        .panel()
        .accessibilityIdentifier("open-compose-file")
    }
}

private struct ComposeFilePage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID
    let project: ComposeProject
    @ScaledMetric(relativeTo: .footnote) private var lineGap = 2.5
    @State private var files = Loading<[ComposeFile]>.loading(last: nil)

    var body: some View {
        let host = fleet.hosts.first { $0.id == hostID }
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if host != nil {
                    LoadingContent(state: files, unavailable: "Compose file unavailable", icon: "doc.text") { files in
                        ForEach(files) { file($0) }
                    }
                } else {
                    ContentUnavailableView("Server removed", systemImage: "server.rack").padding(.top, 60)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .background(Color.page)
        .coveredOutsideApp()
        .navigationTitle("Compose file")
        .navigationBarTitleDisplayMode(.inline)
        .pullToRefresh { await load(from: host) }
        .task { await load(from: host) }
    }

    private func load(from host: Host?) async {
        if let host { await $files.load { try await SSHMonitor.files(of: project, on: host) } }
    }

    @ViewBuilder
    private func file(_ file: ComposeFile) -> some View {
        Text(file.path).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            .padding(.horizontal, 14).padding(.top, 6)
        switch file.content {
        case .text(let text):
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: lineGap) {
                    ForEach(Array(ComposeFile.blocks(of: text).enumerated()), id: \.offset) { _, block in
                        Text(block).font(.footnote.monospaced()).textSelection(.enabled)
                            .fixedSize()
                            .accessibilityIdentifier("compose-file-text")
                    }
                }
                .padding(14)
            }
            .panel(radius: 18)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        case .unreadable(let reason):
            NoticePanel(title: "Ranger cannot show this file", icon: "exclamationmark.triangle.fill", severity: .elevated, details: [reason])
        }
    }
}
