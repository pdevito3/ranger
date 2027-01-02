import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

enum SSHConnection {
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    static let usualLimit = 512 * 1024
    static let timedOut = RangerError("The SSH request timed out.")
    static let tooLarge = RangerError("The SSH response exceeded the size limit.")
    static let notConfirmed = RangerError("The SSH server did not confirm the command completed successfully.")
    static let hostKeyMismatch = RangerError("SSH host key mismatch. Verify the fingerprint on the server.")
    static let passwordRefused = RangerError("SSH password authentication failed. Check the username and password.")
    static let connectionLost = RangerError("The connection to the server was lost.")
    private static let unreachable = RangerError("Could not reach the server. Check the address, the port, and that SSH is running.")

    /// A server can block a phone that repeats a refused password.
    static func needsNewSettings(_ error: Error) -> Bool {
        [hostKeyMismatch, passwordRefused].contains(error as? RangerError)
    }

    private static func inPlainWords(_ error: Error) -> Error {
        switch error {
        case is NIOSSHError, is ChannelError, is IOError: connectionLost
        default: error
        }
    }

    static func discoverFingerprint(url: URL) async throws -> String {
        guard url.scheme == "ssh", let address = url.host, !address.isEmpty else {
            throw RangerError("Enter an SSH hostname.")
        }
        let loop = group.next()
        let request = SSHRequest<String>(loop: loop)
        loop.execute {
            let timeout = loop.scheduleTask(in: .seconds(15)) {
                request.result.fail(RangerError("Timed out reading the SSH host key."))
            }
            request.result.futureResult.whenComplete { _ in
                timeout.cancel()
                request.close()
            }
            let bootstrap = ClientBootstrap(group: loop).connectTimeout(.seconds(10)).channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let discovery = HostKeyDiscovery(result: request.result)
                    let config = SSHClientConfiguration(userAuthDelegate: discovery, serverAuthDelegate: discovery)
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(role: .client(config),
                        allocator: channel.allocator, inboundChildChannelInitializer: nil))
                    try channel.pipeline.syncOperations.addHandler(SSHFailureHandler(request: request))
                }
            }
            bootstrap.connect(host: address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: url.port ?? 22)
                .whenComplete { connection in
                    switch connection {
                    case .success(let channel):
                        if request.finished { channel.close(promise: nil); return }
                        request.channel = channel
                        channel.closeFuture.whenComplete { _ in request.result.fail(RangerError("The server closed before providing its host key.")) }
                    case .failure: request.result.fail(unreachable)
                    }
                }
        }
        return try await withTaskCancellationHandler {
            do { return try await request.result.futureResult.get() } catch { throw inPlainWords(error) }
        } onCancel: {
            loop.execute { request.result.fail(CancellationError()) }
        }
    }

    static func run(_ command: String, url: URL, password: String, fingerprint: String, timeout: TimeAmount = .seconds(30),
                    limit: Int = usualLimit) async throws -> String {
        try await withSession(url: url, password: password, fingerprint: fingerprint, timeout: timeout) { child, result in
            child.eventLoop.makeCompletedFuture {
                try child.pipeline.syncOperations.addHandler(SSHOutput(command: command, limit: limit, result: result))
            }
        }
    }

    static func frames(of command: String, url: URL, password: String, fingerprint: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let session = Task {
                do {
                    try await withSession(url: url, password: password, fingerprint: fingerprint, timeout: nil) { child, result in
                        child.eventLoop.makeCompletedFuture {
                            try child.pipeline.syncOperations.addHandler(SSHFrames(command: command, result: result) { continuation.yield($0) })
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in session.cancel() }
        }
    }

    static func withSession<T: Sendable>(
        url: URL, password: String, fingerprint: String, timeout: TimeAmount? = .seconds(30),
        initialize: @escaping @Sendable (Channel, EventLoopPromise<T>) -> EventLoopFuture<Void>
    ) async throws -> T {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "ssh",
              let rawHost = parts.host, !rawHost.isEmpty, let user = parts.user, !user.isEmpty,
              parts.password == nil, (1...65535).contains(parts.port ?? 22), !password.isEmpty else {
            throw RangerError("Check the SSH address, port, username, and password.")
        }
        guard fingerprint.hasPrefix("SHA256:"), fingerprint.utf8.count == 50,
              let pin = Data(base64Encoded: String(fingerprint.dropFirst(7)) + "="), pin.count == 32 else {
            throw RangerError("Enter the server's SHA256 host key fingerprint.")
        }
        let loop = group.next()
        let request = SSHRequest<T>(loop: loop)
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        loop.execute {
            let negotiation = loop.scheduleTask(in: .seconds(15)) {
                request.result.fail(RangerError("SSH connection or authentication timed out."))
            }
            let deadline = timeout.map { duration in
                loop.scheduleTask(in: duration) {
                    request.result.fail(timedOut)
                }
            }
            request.result.futureResult.whenComplete { _ in
                negotiation.cancel()
                deadline?.cancel()
                request.close()
            }
            let bootstrap = ClientBootstrap(group: loop).connectTimeout(.seconds(10)).channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let auth = SSHAuthentication(user: user, password: password, pin: pin)
                    var config = SSHClientConfiguration(userAuthDelegate: auth, serverAuthDelegate: auth)
                    // The server can send 64 packets ahead. With 2 MB, as in OpenSSH, Ctrl+C stops a fast command soon.
                    config.maximumPacketSize = 32_768
                    let handler = NIOSSHHandler(role: .client(config),
                                                allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(SSHFailureHandler(request: request))
                }
            }
            bootstrap.connect(host: host, port: parts.port ?? 22).whenComplete { connection in
                switch connection {
                case .failure:
                    request.result.fail(unreachable)
                case .success(let channel):
                    guard !request.finished else { channel.close(promise: nil); return }
                    request.channel = channel
                    do {
                        let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                        let opened = loop.makePromise(of: Channel.self)
                        ssh.createChannel(opened) { child, _ in
                            child.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).flatMap {
                                initialize(child, request.result)
                            }
                        }
                        opened.futureResult.whenSuccess { _ in negotiation.cancel() }
                        opened.futureResult.whenFailure { request.result.fail($0) }
                    } catch {
                        request.result.fail(error)
                    }
                }
            }
        }
        return try await withTaskCancellationHandler {
            do { return try await request.result.futureResult.get() } catch { throw inPlainWords(error) }
        } onCancel: {
            loop.execute { request.result.fail(CancellationError()) }
        }
    }
}

// All mutable request and handler state belongs to the connection's event loop.
private final class SSHRequest<T: Sendable>: @unchecked Sendable {
    let result: EventLoopPromise<T>
    var channel: Channel?
    private(set) var finished = false

    init(loop: EventLoop) {
        result = loop.makePromise(of: T.self)
    }

    func close() {
        guard !finished else { return }
        finished = true
        channel?.close(promise: nil)
        channel = nil
    }
}

private func hostKeyDigest(_ key: NIOSSHPublicKey) -> Data? {
    let fields = String(openSSHPublicKey: key).split(separator: " ")
    guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])) else { return nil }
    return Data(SHA256.hash(data: blob))
}

private final class HostKeyDiscovery: NIOSSHClientServerAuthenticationDelegate, NIOSSHClientUserAuthenticationDelegate {
    let result: EventLoopPromise<String>
    init(result: EventLoopPromise<String>) { self.result = result }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        if let digest = hostKeyDigest(hostKey) {
            result.succeed("SHA256:" + digest.base64EncodedString().dropLast())
        } else {
            result.fail(RangerError("Could not read the server’s host key."))
        }
        validationCompletePromise.fail(CancellationError())
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        nextChallengePromise.succeed(nil)
    }
}

private final class SSHAuthentication: NIOSSHClientServerAuthenticationDelegate, NIOSSHClientUserAuthenticationDelegate {
    private let user: String
    private var password: String?
    private let pin: Data
    private var verified = false

    init(user: String, password: String, pin: Data) {
        self.user = user
        self.password = password
        self.pin = pin
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard hostKeyDigest(hostKey) == pin else {
            verified = false
            validationCompletePromise.fail(SSHConnection.hostKeyMismatch)
            return
        }
        verified = true
        validationCompletePromise.succeed(())
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard verified, availableMethods.contains(.password), let password else {
            nextChallengePromise.fail(SSHConnection.passwordRefused)
            return
        }
        self.password = nil
        nextChallengePromise.succeed(.init(username: user, serviceName: "", offer: .password(.init(password: password))))
    }
}

private final class SSHFailureHandler<T: Sendable>: ChannelInboundHandler {
    typealias InboundIn = Any
    let request: SSHRequest<T>
    init(request: SSHRequest<T>) { self.request = request }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        request.result.fail(error)
        context.close(promise: nil)
    }
}

private final class SSHOutput: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private let command: String
    private let limit: Int
    private let result: EventLoopPromise<String>
    private var output = Data()
    private var byteCount = 0
    private var exitStatus: Int?

    init(command: String, limit: Int, result: EventLoopPromise<String>) {
        self.command = command
        self.limit = limit
        self.result = result
    }

    func channelActive(context: ChannelHandlerContext) {
        let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false)
        context.triggerUserOutboundEvent(exec).whenFailure { [result] in result.fail($0) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        byteCount += buffer.readableBytes
        guard byteCount <= limit else {
            result.fail(SSHConnection.tooLarge)
            return
        }
        if message.type == .channel { output.append(contentsOf: buffer.readableBytesView) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let status = event as? SSHChannelRequestEvent.ExitStatus { exitStatus = status.exitStatus }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        result.fail(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        guard exitStatus == 0 else {
            result.fail(SSHConnection.notConfirmed)
            return
        }
        result.succeed(String(decoding: output, as: UTF8.self))
    }
}

struct FrameSplitter {
    static let largestFrame = 512 * 1024
    private static let end = Data("\nframe=end\n".utf8)
    private var pending = Data()

    mutating func append(_ bytes: some Sequence<UInt8>) throws -> [String] {
        pending.append(contentsOf: bytes)
        var frames: [String] = []
        while let end = pending.range(of: Self.end) {
            frames.append(String(decoding: pending[..<end.lowerBound], as: UTF8.self))
            pending = Data(pending[end.upperBound...])
        }
        guard pending.count <= Self.largestFrame else { throw SSHConnection.tooLarge }
        return frames
    }
}

private final class SSHFrames: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    private static let longestPause = TimeAmount.seconds(30)
    private let command: String
    private let result: EventLoopPromise<Void>
    private let receive: @Sendable (String) -> Void
    private var splitter = FrameSplitter()
    private var idle: Scheduled<Void>?
    private var exitStatus: Int?

    init(command: String, result: EventLoopPromise<Void>, receive: @escaping @Sendable (String) -> Void) {
        self.command = command
        self.result = result
        self.receive = receive
    }

    func channelActive(context: ChannelHandlerContext) {
        waitForFrame(on: context.eventLoop)
        let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false)
        context.triggerUserOutboundEvent(exec).whenFailure { [result] in result.fail($0) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard message.type == .channel, case .byteBuffer(let buffer) = message.data else { return }
        do {
            let frames = try splitter.append(buffer.readableBytesView)
            if !frames.isEmpty { waitForFrame(on: context.eventLoop) }
            frames.forEach(receive)
        } catch {
            result.fail(error)
        }
    }

    private func waitForFrame(on loop: EventLoop) {
        idle?.cancel()
        idle = loop.scheduleTask(in: Self.longestPause) { [result] in
            result.fail(RangerError("The server stopped answering."))
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let status = event as? SSHChannelRequestEvent.ExitStatus { exitStatus = status.exitStatus }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        result.fail(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        idle?.cancel()
        result.fail((exitStatus ?? 0) == 0 ? SSHConnection.connectionLost : SSHConnection.notConfirmed)
    }
}
