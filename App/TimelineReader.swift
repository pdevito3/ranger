import Foundation

@MainActor @Observable
final class TimelineReader {
    private(set) var saved: [TimelineRange: SavedTimeline] = [:]
    private(set) var state = TimelineState.reading

    private var credentialKey: UUID?

    private static let interval = Duration.seconds(300)

    func follow(_ host: Host, canRead: Bool) async {
        if credentialKey != host.credentialKey {
            credentialKey = host.credentialKey
            saved = [:]
            state = .reading
        }
        for range in TimelineRange.allCases where saved[range] == nil { saved[range] = await Self.savedTimeline(of: host, range) }
        guard canRead else {
            state = .unavailable
            return
        }
        if state == .unavailable { state = .reading }
        var readAt: [TimelineRange: TimeInterval] = [:]
        while !Task.isCancelled {
            do {
                for range in TimelineRange.allCases {
                    let now = Date().timeIntervalSince1970
                    guard readAt[range].map({ !(0..<range.step - 1).contains(now - $0) }) ?? true else { continue }
                    saved[range] = try await Self.read(range, of: host, after: saved[range])
                    readAt[range] = now
                }
                state = .read
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error as? RangerError ?? RangerError("The answer of the alert sender is not valid."))
            }
            try? await Task.sleep(for: Self.interval)
        }
    }

    private nonisolated static func savedTimeline(of host: Host, _ range: TimelineRange) async -> SavedTimeline? {
        SavedTimeline.read(from: SavedTimeline.file(of: host, range))
    }

    private nonisolated static func read(_ range: TimelineRange, of host: Host, after saved: SavedTimeline?) async throws -> SavedTimeline {
        let request = SavedTimeline.requestForNewSteps(for: range, after: saved, at: Date().timeIntervalSince1970)
        let answer = try await SSHMonitor.timeline(request, on: host)
        try Task.checkCancellation()
        let timeline = SavedTimeline(answer, of: range, after: saved, at: Date().timeIntervalSince1970)
        try? timeline.write(to: SavedTimeline.file(of: host, range))
        return timeline
    }
}

enum TimelineState: Equatable, Sendable {
    case reading, read, unavailable
    case failed(RangerError)
}

extension SavedTimeline? {
    func reasonForMissingContainers(state: TimelineState, inventory: [ManagedContainer]?) -> String? {
        let hasContainers = self?.answer.hasContainers == true
        if let inventory, inventory.runningAlertSender == nil {
            if inventory.contains(where: { $0.isAlertSender == true }) { return LocalHistory.senderAlert + "." }
            return "To see what used this server in the past, run the Ranger alert sender on it."
        }
        switch state {
        case .failed(let error): return error.errorDescription
        case .reading where !hasContainers: return "Reading the past load…"
        case .read, .reading, .unavailable: break
        }
        guard let answer = self?.answer else { return "Ranger has not read the past load of this server." }
        if let problem = answer.problem, answer.times.indices.last.map(answer.hasContainers) != true {
            return problem == "refused" ? "The alert sender is not permitted to read what the containers use. Its README shows the change."
                : "The alert sender cannot connect to Docker."
        }
        return hasContainers ? nil : "The first values of the containers arrive within 10 minutes."
    }
}
