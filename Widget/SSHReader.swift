import Foundation

enum SSHReader {
    /// iOS can end a widget that takes too long for its timeline.
    private static let limit = Duration.seconds(20)

    static func read(_ published: WidgetHostSummary, from endpoint: SSHEndpoint) async -> WidgetHostSummary {
        let key = "ssh." + endpoint.credentialKey.uuidString
        var record = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(SSHWidgetRecord.self, from: $0) }
            ?? SSHWidgetRecord()
        if case .show(let host) = record.plan(for: published, at: .now) { return host }
        let host: WidgetHostSummary
        do {
            let password = try Credentials.read(endpoint.credentialKey)
            let sample = try await SSHMonitor.sample(of: endpoint, password: password, within: limit)
            host = record.succeeded(with: sample, from: published, at: .now)
        } catch {
            host = record.failed(from: published, passwordRefused: error as? RangerError == SSHConnection.passwordRefused, at: .now)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(record), forKey: key)
        return host
    }
}
