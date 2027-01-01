import Foundation

@MainActor @Observable
final class TimelineReader {
    private(set) var saved: [TimelineRange: SavedTimeline] = [:]
    private(set) var state = TimelineState.reading
    private(set) var retries = 0

    private var credentialKey: UUID?

    func follow(_ host: Host, canRead: Bool) async {
        if credentialKey != host.credentialKey {
            credentialKey = host.credentialKey
            saved = [:]
            state = .reading
        }
        for range in TimelineRange.allCases where saved[range] == nil {
            let timeline = await Self.savedTimeline(of: host, range)
            guard !Task.isCancelled else { return }
            saved[range] = timeline
        }
        guard canRead else {
            state = .unavailable
            return
        }
        if state == .unavailable { state = .reading }
        var wait = 60.0
        while !Task.isCancelled {
            do {
                for range in TimelineRange.allCases where saved[range]?.isDue(at: Date().timeIntervalSince1970) ?? true {
                    let (timeline, data) = try await Self.read(range, of: host, after: saved[range])
                    // An edited or removed host has no more use for this answer, and its files are gone.
                    try Task.checkCancellation()
                    saved[range] = timeline
                    try? SavedTimeline.write(data, to: SavedTimeline.file(of: host, range))
                }
                state = .read
                wait = 60
                try await Task.sleep(for: .seconds(wait))
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error as? RangerError ?? RangerError("The answer of the alert sender is not valid."))
                if SSHConnection.needsNewSettings(error) { return }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 5, 1_800)
            }
        }
    }

    func retryAfterFailure() {
        if case .failed = state { retries += 1 }
    }

    private nonisolated static func savedTimeline(of host: Host, _ range: TimelineRange) async -> SavedTimeline? {
        SavedTimeline.read(from: SavedTimeline.file(of: host, range))
    }

    private nonisolated static func read(_ range: TimelineRange, of host: Host, after saved: SavedTimeline?) async throws -> (SavedTimeline, Data) {
        let request = SavedTimeline.requestForNewSteps(for: range, after: saved, at: Date().timeIntervalSince1970)
        let answer = try await SSHMonitor.timeline(request, on: host)
        let timeline = SavedTimeline(answer, of: range, after: saved, at: Date().timeIntervalSince1970)
        return (timeline, try JSONEncoder().encode(timeline))
    }
}

enum TimelineState: Equatable, Sendable {
    case reading, read, unavailable
    case failed(RangerError)
}

extension SavedTimeline? {
    func reasonForMissingContainers(of resource: LoadResource, until end: TimeInterval, state: TimelineState, inventory: [ManagedContainer]?) -> String? {
        let steps = map { saved in saved.answer.times.indices.filter { saved.end(at: $0) > end - saved.range.seconds } } ?? []
        let hasContainers = steps.contains { self?.answer.hasContainers(at: $0) == true }
        if let inventory, inventory.runningAlertSender == nil {
            if inventory.contains(where: { $0.isAlertSender == true }) { return LocalHistory.senderAlert + "." }
            return "To see what used this server in the past, run the Ranger alert sender on it."
        }
        switch state {
        case .failed(let error): return error.errorDescription
        case .reading where !hasContainers: return "Reading the past load…"
        case .read, .reading, .unavailable: break
        }
        guard let answer = self?.answer, state == .read || !steps.isEmpty else { return "Ranger has not read the past load of this server." }
        if let problem = answer.problem, answer.times.indices.last.map(answer.hasContainers) != true {
            return problem == "refused" ? "The alert sender is not permitted to read what the containers use. Its README shows the change."
                : "The alert sender cannot connect to Docker."
        }
        guard hasContainers else { return "The first values of the containers arrive within 10 minutes." }
        // Linux on some small computers does not count the memory of containers.
        let hasValues = answer.containers.contains { container in steps.contains { container.use(of: resource).peak[$0] ?? 0 > 0 } }
        return hasValues ? nil : "The alert sender has no \(resource == .cpu ? "CPU" : "memory") values of the containers."
    }
}
