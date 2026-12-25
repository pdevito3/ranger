import Foundation

enum SSHMonitor {
    static func samples(url: URL, password: String, fingerprint: String) -> AsyncThrowingStream<ServerSample, Error> {
        AsyncThrowingStream { continuation in
            let reader = Task {
                var live = LiveSamples()
                do {
                    for try await frame in SSHConnection.frames(of: SSHProbe.script, url: url, password: password, fingerprint: fingerprint) {
                        if let sample = try live.consume(frame) { continuation.yield(sample) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    static func sample(of endpoint: SSHEndpoint, password: String, within limit: Duration) async throws -> ServerSample {
        try await withThrowingTaskGroup(of: ServerSample.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                for try await sample in samples(url: endpoint.url, password: password, fingerprint: endpoint.fingerprint) { return sample }
                throw SSHConnection.connectionLost
            }
            group.addTask {
                try await Task.sleep(for: limit)
                throw SSHConnection.timedOut
            }
            guard let sample = try await group.next() else { throw SSHConnection.connectionLost }
            return sample
        }
    }
}
