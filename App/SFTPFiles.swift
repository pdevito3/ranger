import Foundation
import NIOCore

struct SFTPEntry: Sendable {
    let name: String
    let isDirectory: Bool
    let isRegularFile: Bool
    let size: UInt64?

    fileprivate static func read(from buffer: inout ByteBuffer) throws -> SFTPEntry? {
        let name = String(bytes: try buffer.sftpBytes(), encoding: .utf8)
        _ = try buffer.sftpBytes() // SFTP v3 longname is display text, not a reliable file type.
        let flags = try buffer.sftpNumber(UInt32.self)
        let size = flags & 1 != 0 ? try buffer.sftpNumber(UInt64.self) : nil
        if flags & 2 != 0 { _ = try buffer.sftpNumber(UInt64.self) }
        let mode = flags & 4 != 0 ? try buffer.sftpNumber(UInt32.self) : 0
        if flags & 8 != 0 { _ = try buffer.sftpNumber(UInt64.self) }
        if flags & 0x80000000 != 0 {
            let count = try buffer.sftpNumber(UInt32.self)
            for _ in 0..<count {
                _ = try buffer.sftpBytes()
                _ = try buffer.sftpBytes()
            }
        }
        guard let name, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.utf8.contains(0) else { return nil }
        let type = mode & 0o170000
        return SFTPEntry(name: name, isDirectory: type == 0o040000, isRegularFile: type == 0o100000, size: size)
    }
}

enum SFTPFiles {
    private static let chunk = 32 * 1024

    private static func session<T: Sendable>(_ host: Host,
        perform: @escaping @Sendable (SFTPChannel) async throws -> T
    ) async throws -> T {
        guard host.isSSH, let pin = host.fingerprint else { throw RangerError("Select a verified SSH host.") }
        return try await SSHConnection.withSession(url: host.url, password: Credentials.read(host.credentialKey),
                                                   fingerprint: pin, timeout: .minutes(20)) { channel, result in
            channel.eventLoop.makeCompletedFuture {
                let handler = SFTPChannel(channel: channel) { client in
                    Task {
                        do { result.succeed(try await perform(client)) }
                        catch { result.fail(error) }
                    }
                } failed: { result.fail($0) }
                try channel.pipeline.syncOperations.addHandler(handler)
            }
        }
    }

    private static func pathPacket(_ path: String) throws -> ByteBuffer {
        guard !path.isEmpty, path.utf8.count <= 16384, !path.utf8.contains(0) else {
            throw RangerError("Invalid remote path.")
        }
        var payload = ByteBuffer()
        payload.putPath(path)
        return payload
    }

    private static func open(_ client: SFTPChannel, path: String, flags: UInt32?) async throws -> ByteBuffer {
        var payload = try pathPacket(path)
        if let flags {
            payload.writeInteger(flags)
            payload.writeInteger(UInt32(0))
        }
        let reply = try await client.request(flags == nil ? .openDirectory : .open, payload)
        guard var body = try reply.unpack(.handle) else { throw RangerError("Missing SFTP handle.") }
        var handle = ByteBuffer()
        handle.putBytes(try body.sftpBytes())
        return handle
    }

    private static func close(_ client: SFTPChannel, handle: ByteBuffer) async throws {
        _ = try await client.request(.close, handle).unpack(.status)
    }

    static func list(host: Host, path: String) async throws -> [SFTPEntry] {
        try await session(host) { client in
            let handle = try await open(client, path: path, flags: nil)
            var entries: [SFTPEntry] = []
            while var page = try await client.request(.readDirectory, handle).unpack(.names, allowEnd: true) {
                let count = try page.sftpNumber(UInt32.self)
                guard count > 0, count <= 50_000, entries.count + Int(count) <= 50_000 else {
                    throw RangerError("Directory listing exceeds the supported size.")
                }
                for _ in 0..<count {
                    if let entry = try SFTPEntry.read(from: &page) { entries.append(entry) }
                }
            }
            try await close(client, handle: handle)
            return entries
        }
    }

    static func download(host: Host, path: String, to destination: URL) async throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw RangerError("Could not create a local download.")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await session(host) { client in
            let output = try FileHandle(forWritingTo: temporary)
            defer { try? output.close() }
            let handle = try await open(client, path: path, flags: 1)
            var offset: UInt64 = 0
            while true {
                var payload = handle
                payload.writeInteger(offset)
                payload.writeInteger(UInt32(chunk))
                guard var body = try await client.request(.read, payload).unpack(.data, allowEnd: true) else { break }
                let bytes = try body.sftpBytes()
                guard !bytes.isEmpty, bytes.count <= chunk else { throw RangerError("Invalid SFTP file data.") }
                try output.write(contentsOf: Data(bytes))
                offset += UInt64(bytes.count)
            }
            try await close(client, handle: handle)
            try output.synchronize()
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    static func upload(host: Host, from source: URL, to path: String) async throws {
        let destination = try pathPacket(path)
        let folder = path.lastIndex(of: "/").map { String(path[...$0]) } ?? ""
        let temporary = folder + ".ranger-" + UUID().uuidString + ".part"
        try await session(host) { client in
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let handle = try await open(client, path: temporary, flags: 0x2 | 0x8 | 0x20)
            do {
                var offset: UInt64 = 0
                while let data = try input.read(upToCount: chunk), !data.isEmpty {
                    var payload = handle
                    payload.writeInteger(offset)
                    payload.putBytes(Array(data))
                    _ = try await client.request(.write, payload).unpack(.status)
                    offset += UInt64(data.count)
                }
                try await close(client, handle: handle)
                var paths = try pathPacket(temporary)
                paths.writeImmutableBuffer(destination)
                _ = try await client.request(.rename, paths).unpack(.status)
            } catch {
                _ = try? await client.request(.remove, pathPacket(temporary)).unpack(.status)
                throw error
            }
        }
    }
}
