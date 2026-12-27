import SwiftUI

struct LogsLink: View {
    let title: String
    let containers: [ManagedContainer]
    let host: Host

    var body: some View {
        if host.isSSH {
            NavigationLink {
                LogsPage(hostID: host.id, title: title, containers: containers)
            } label: {
                DestinationRow(title: "Logs", icon: "text.alignleft", color: .action)
            }
            .buttonStyle(CardButtonStyle())
            .panel()
            .accessibilityIdentifier("open-logs")
        }
    }
}

struct LogsPage: View {
    @EnvironmentObject private var fleet: FleetStore
    let hostID: UUID
    let title: String
    let containers: [ManagedContainer]

    var body: some View {
        Group {
            if let host = fleet.hosts.first(where: { $0.id == hostID }) {
                HostLogs(host: host, title: title, containers: containers).id(host.credentialKey)
            } else {
                ContentUnavailableView("Server removed", systemImage: "server.rack")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private enum LogFeed: Equatable {
    case connecting(failure: String?)
    case live(failure: String?)
    case unavailable(failure: String)
    case paused
    case stopped(failure: String)

    init(_ failures: [String], of containers: Int) {
        let reasons = failures.joined(separator: "\n")
        if failures.isEmpty {
            self = .live(failure: nil)
        } else if failures.count < containers {
            self = .live(failure: "Some logs are unavailable.\n" + reasons)
        } else {
            self = .unavailable(failure: "Docker did not return new lines.\n" + reasons)
        }
    }

    var isRunning: Bool {
        switch self {
        case .connecting, .live, .unavailable: true
        case .paused, .stopped: false
        }
    }

    var failure: String? {
        switch self {
        case .connecting(let failure), .live(let failure): failure
        case .unavailable(let failure), .stopped(let failure): failure
        case .paused: nil
        }
    }
}

private struct HostLogs: View {
    private struct Session: Equatable {
        let isRunning: Bool
        let containers: [String]
    }

    private struct SharedFile: Identifiable {
        let url: URL
        var id: URL { url }
    }

    let host: Host
    let title: String
    let containers: [ManagedContainer]
    @Environment(\.scenePhase) private var scenePhase
    @State private var logs: ContainerLogs?
    @State private var feed = LogFeed.connecting(failure: nil)
    @State private var query = ""
    @State private var followsEnd = true
    @State private var copied: Copied?
    @State private var shared: SharedFile?
    @State private var shareFailure: String?

    private var session: Session {
        Session(isRunning: feed.isRunning && scenePhase != .background, containers: containers.map(\.id))
    }

    var body: some View {
        let shown = logs?.matching(query) ?? []
        Group { content(shown) }
        .background(Color.page)
        .safeAreaInset(edge: .bottom, spacing: 0) { LogStatus(feed: feed, logs: logs, shown: shown.count, copied: copied) }
        .overlay {
            // iOS saves an image of the screen for the app switcher, and logs can hold secrets.
            if scenePhase != .active { Color.page.ignoresSafeArea() }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter logs")
        .onChange(of: query) { followsEnd = true }
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .keepsToolbarDuringSearch()
        .task(id: session) { if session.isRunning { await follow() } }
        .toolbar {
            Button(feed.isRunning ? "Pause" : "Continue", systemImage: feed.isRunning ? "pause.fill" : "play.fill") {
                feed = feed.isRunning ? .paused : .connecting(failure: nil)
            }
            .disabled(logs == nil && feed.isRunning)
            .accessibilityIdentifier("pause-logs")
            LogMenu(lines: shown, copy: { copy($0) }, share: share)
                .disabled(shown.isEmpty)
                .accessibilityIdentifier("log-actions")
        }
        .task(id: copied) {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { copied = nil }
        }
        .onAppear(perform: LogExport.removeFiles)
        .sheet(item: $shared) { ActivitySheet(url: $0.url) }
        .alert("Could not share the logs", isPresented: Binding(get: { shareFailure != nil }, set: { if !$0 { shareFailure = nil } })) {
            Button("OK") { shareFailure = nil }
        } message: { Text(shareFailure ?? "") }
    }

    private func export(_ lines: [ContainerLogs.Line], namesGaps: Bool = true) -> LogExport {
        LogExport(title: title, lines: lines, namesContainers: containers.count > 1, namesGaps: namesGaps)
    }

    private func copy(_ lines: [ContainerLogs.Line], namesGaps: Bool = true) {
        UIPasteboard.general.string = export(lines, namesGaps: namesGaps).text
        copied = Copied(count: lines.count)
    }

    private func share(_ lines: [ContainerLogs.Line]) {
        do { shared = SharedFile(url: try export(lines).write()) } catch { shareFailure = error.localizedDescription }
    }

    private func follow() async {
        feed = .connecting(failure: nil)
        var failures = 0
        while !Task.isCancelled {
            do {
                var received = logs ?? ContainerLogs()
                for try await frame in try SSHMonitor.logs(of: containers, after: received, on: host) {
                    guard !Task.isCancelled, feed.isRunning else { return }
                    received.append(frame, limit: followsEnd ? ContainerLogs.limit : ContainerLogs.limitWhileReading)
                    logs = received
                    feed = LogFeed(received.failures, of: containers.count)
                    failures = 0
                }
            } catch {
                guard !Task.isCancelled, feed.isRunning else { return }
                if SSHConnection.needsNewSettings(error) {
                    feed = .stopped(failure: error.localizedDescription)
                    return
                }
                feed = .connecting(failure: error.localizedDescription)
                failures += 1
            }
            try? await Task.sleep(for: ReadingInterval.retry(afterFailures: failures))
        }
    }

    @ViewBuilder
    private func content(_ shown: [ContainerLogs.Line]) -> some View {
        if let logs, !shown.isEmpty {
            LogList(lines: shown, failures: logs.failures, namesContainers: containers.count > 1, followsEnd: $followsEnd) {
                copy([$0], namesGaps: false)
            }
            .overlay(alignment: .bottomTrailing) {
                if !followsEnd {
                    Button("Latest", systemImage: "arrow.down") { withAnimation { followsEnd = true } }
                        .buttonStyle(LatestButtonStyle())
                        .padding(16)
                        .accessibilityIdentifier("latest-logs")
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 10) { empty }.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder
    private var empty: some View {
        if let logs, !logs.lines.isEmpty || logs.failures.count < containers.count {
            if !logs.failures.isEmpty { LogsNotice(failures: logs.failures) }
            Text(logs.lines.isEmpty ? "No log lines." : "No lines match.")
                .font(.subheadline).foregroundStyle(.secondary).padding(.top, 40)
        } else if let failure = logs?.failures.joined(separator: "\n") ?? feed.failure {
            ContentUnavailableView("Logs unavailable", systemImage: "text.alignleft", description: Text(failure)).padding(.top, 60)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 80).accessibilityIdentifier("loading")
        }
    }
}

/// Each update of the page replaces the items of an open SwiftUI `Menu` and loses a tap. UIKit asks for these items only when the menu opens.
private struct LogMenu: UIViewRepresentable {
    let lines: [ContainerLogs.Line]
    let copy: ([ContainerLogs.Line]) -> Void
    let share: ([ContainerLogs.Line]) -> Void
    @ScaledMetric private var symbolSize = 17.0
    /// The color that iOS gives a disabled button of a navigation bar. A disabled `UIButton` is paler.
    private static let disabledColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.23) : UIColor(white: 0, alpha: 0.32) }

    final class Coordinator {
        var menu: LogMenu
        init(_ menu: LogMenu) { self.menu = menu }
    }

    private var actions: [UIAction] {
        [action("Copy " + lines.count.lines, icon: "doc.on.doc", copy), action("Share as file", icon: "square.and.arrow.up", share)]
    }

    private func action(_ title: String, icon: String, _ run: @escaping ([ContainerLogs.Line]) -> Void) -> UIAction {
        let image = UIImage(systemName: icon)?.withTintColor(UIColor(.action), renderingMode: .alwaysOriginal)
        return UIAction(title: title, image: image) { _ in run(lines) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.accessibilityLabel = "Log actions"
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [coordinator = context.coordinator] in $0(coordinator.menu.actions) }])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.menu = self
        let symbol = UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .regular, scale: .large))
        button.setImage(symbol, for: .normal)
        button.setImage(symbol?.withTintColor(Self.disabledColor, renderingMode: .alwaysOriginal), for: .disabled)
        button.isEnabled = context.environment.isEnabled
    }

    /// The size of a SwiftUI `Menu` with this symbol. Without it, the button takes all the width that is free.
    func sizeThatFits(_ size: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? { CGSize(width: symbolSize + 21, height: 36) }
}

struct LogsNotice: View {
    let failures: [String]

    var body: some View {
        NoticePanel(title: "Some logs are unavailable", icon: "exclamationmark.triangle.fill", severity: .elevated, details: failures)
    }
}

private extension View {
    @ViewBuilder
    func keepsToolbarDuringSearch() -> some View {
        if #available(iOS 17.1, *) { searchPresentationToolbarBehavior(.avoidHidingContent) } else { self }
    }
}

private extension Int {
    var lines: String { "\(formatted()) \(self == 1 ? "line" : "lines")" }
}

private struct Copied: Equatable {
    let id = UUID()
    let count: Int
}

private struct LogStatus: View {
    let feed: LogFeed
    let logs: ContainerLogs?
    let shown: Int
    let copied: Copied?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(state).fontWeight(.semibold).accessibilityIdentifier("log-state")
                Spacer(minLength: 8)
                if let copied {
                    Text("Copied " + copied.count.lines).accessibilityIdentifier("logs-copied")
                } else if let logs, !logs.lines.isEmpty {
                    Text(count(in: logs)).foregroundStyle(.secondary).monospacedDigit().accessibilityIdentifier("log-count")
                }
            }
            if let logs, !logs.lines.isEmpty, let failure = feed.failure {
                Text(failure).foregroundStyle(.secondary).lineLimit(4).accessibilityIdentifier("log-failure")
            }
        }
        .font(.caption)
        .padding(.horizontal, 30).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.page)
    }

    private var state: String {
        switch feed {
        case .connecting: logs == nil ? "Connecting" : "Reconnecting"
        case .live: "Live"
        case .unavailable: "Unavailable"
        case .paused: "Paused"
        case .stopped: "Disconnected"
        }
    }

    private var color: Color {
        switch feed {
        case .connecting, .unavailable: Severity.elevated.color
        case .live: Severity.normal.color
        case .paused: .secondary
        case .stopped: Severity.critical.color
        }
    }

    private func count(in logs: ContainerLogs) -> String {
        let all = logs.lines.count.lines
        guard shown == logs.lines.count else { return "\(shown.formatted()) of \(all)" }
        return "Last " + all + (logs.hasDroppedLines ? ", older lines dropped" : "")
    }
}

private struct LatestButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.tint, in: Capsule())
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
