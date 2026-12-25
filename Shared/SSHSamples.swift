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
}
