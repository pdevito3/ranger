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
                HostLogs(host: host, containers: containers).id(host.credentialKey)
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

    private static let end = "end"

    let host: Host
    let containers: [ManagedContainer]
    @Environment(\.scenePhase) private var scenePhase
    @State private var logs: ContainerLogs?
    @State private var feed = LogFeed.connecting(failure: nil)
    @State private var query = ""
    @State private var followsEnd = true

    private var session: Session {
        Session(isRunning: feed.isRunning && scenePhase != .background, containers: containers.map(\.id))
    }

    var body: some View {
        let shown = logs?.matching(query) ?? []
        // The scroll anchor pins short content to the bottom, so the content fills the page.
        GeometryReader { page in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 10) { content(shown) }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .frame(minHeight: page.size.height, alignment: .top)
                        .modifier(EndOfScroll(isFollowed: $followsEnd))
                        .id(Self.end)
                }
                .defaultScrollAnchor(.bottom)
                .hardTopEdge()
                .onChange(of: shown.last?.id) { if followsEnd { scroll.scrollTo(Self.end, anchor: .bottom) } }
                .overlay(alignment: .bottomTrailing) {
                    if !followsEnd, !shown.isEmpty {
                        Button("Latest", systemImage: "arrow.down") { withAnimation { scroll.scrollTo(Self.end, anchor: .bottom) } }
                            .buttonStyle(LatestButtonStyle())
                            .padding(16)
                            .accessibilityIdentifier("latest-logs")
                    }
                }
            }
        }
        .background(Color.page)
        .safeAreaInset(edge: .bottom, spacing: 0) { LogStatus(feed: feed, logs: logs, shown: shown.count) }
        .overlay {
            // iOS saves an image of the screen for the app switcher, and logs can hold secrets.
            if scenePhase != .active { Color.page.ignoresSafeArea() }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Filter logs")
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .keepsToolbarDuringSearch()
        .task(id: session) { if session.isRunning { await follow() } }
        .toolbar {
            Button(feed.isRunning ? "Pause" : "Continue", systemImage: feed.isRunning ? "pause.fill" : "play.fill") {
                feed = feed.isRunning ? .paused : .connecting(failure: nil)
            }
            .disabled(logs == nil && feed.isRunning)
            .accessibilityIdentifier("pause-logs")
        }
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
        if let logs, !logs.lines.isEmpty || logs.failures.count < containers.count {
            if !logs.failures.isEmpty {
                NoticePanel(title: "Some logs are unavailable", icon: "exclamationmark.triangle.fill", severity: .elevated,
                            details: logs.failures)
            }
            if shown.isEmpty {
                Text(logs.lines.isEmpty ? "No log lines." : "No lines match.")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.top, 40)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(shown) { LogRow(line: $0, namesContainer: containers.count > 1) }
                }
                .padding(14)
                .panel(radius: 18)
            }
        } else if let failure = logs?.failures.joined(separator: "\n") ?? feed.failure {
            ContentUnavailableView("Logs unavailable", systemImage: "text.alignleft", description: Text(failure)).padding(.top, 60)
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 80).accessibilityIdentifier("loading")
        }
    }
}

private struct EndOfScroll: ViewModifier {
    private struct Place: Equatable {
        let height: CGFloat
        let hidden: CGFloat
    }

    @Binding var isFollowed: Bool
    @State private var place = Place(height: 0, hidden: 0)

    func body(content: Content) -> some View {
        content.onGeometryChange(for: Place.self) { content in
            Place(height: content.size.height,
                  hidden: content.frame(in: .scrollView).maxY - (content.bounds(of: .scrollView)?.height ?? 0))
        } action: { new in
            let isAtEnd = new.hidden < 24
            let userScrolledUp = new.height == place.height && new.hidden > place.hidden
            if isAtEnd {
                isFollowed = true
            } else if userScrolledUp {
                isFollowed = false
            }
            place = new
        }
    }
}

private extension View {
    @ViewBuilder
    func keepsToolbarDuringSearch() -> some View {
        if #available(iOS 17.1, *) { searchPresentationToolbarBehavior(.avoidHidingContent) } else { self }
    }

    @ViewBuilder
    func hardTopEdge() -> some View {
        if #available(iOS 26, *) { scrollEdgeEffectStyle(.hard, for: .top) } else { self }
    }
}

private struct LogRow: View {
    let line: ContainerLogs.Line
    let namesContainer: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if line.followsGap {
                Text(ContainerLogs.gap).font(.caption2.weight(.semibold)).foregroundStyle(.orange).padding(.vertical, 4)
            }
            if namesContainer {
                Text(line.container).font(.caption2.weight(.semibold)).foregroundStyle(.tint)
            }
            Text(line.text.isEmpty ? " " : line.text).font(.caption.monospaced()).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct LogStatus: View {
    let feed: LogFeed
    let logs: ContainerLogs?
    let shown: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(state).fontWeight(.semibold).accessibilityIdentifier("log-state")
                Spacer(minLength: 8)
                if let logs, !logs.lines.isEmpty {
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
        let all = logs.lines.count.formatted()
        guard shown == logs.lines.count else { return "\(shown.formatted()) of \(all) lines" }
        return logs.hasDroppedLines ? "Last \(all) lines, older lines dropped" : "Last \(all) lines"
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
