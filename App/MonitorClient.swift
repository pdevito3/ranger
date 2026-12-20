import Foundation

enum MonitorClient {
    static func request(_ host: Host, token: String, path: String, method: String = "GET") async throws -> Data {
        var request = URLRequest(url: host.url.appendingPathComponent(path))
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpMethod = method
        if method == "POST" { request.timeoutInterval = 32 }
        let (data, response) = try await MonitorTransport.session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw RangerError("Unexpected monitor response.") }
        switch status {
        case 200..<300: return data
        case 401, 403: throw RangerError("Access denied. Check the token and monitor permissions.")
        default: throw RangerError("Monitor returned HTTP \(status).")
        }
    }
}
