import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

enum SSHConnection {
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    static func run(_ command: String, url: URL, password: String, fingerprint: String) async throws -> String {
        try await withSession(url: url, password: password, fingerprint: fingerprint) { child, result in
            child.eventLoop.makeCompletedFuture {
                try child.pipeline.syncOperations.addHandler(SSHOutput(command: command, result: result))
            }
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
                    request.result.fail(RangerError("The SSH request timed out."))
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
                    let handler = NIOSSHHandler(role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: auth)),
                                                allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(SSHFailureHandler(request: request))
                }
            }
            bootstrap.connect(host: host, port: parts.port ?? 22).whenComplete { connection in
                switch connection {
                case .failure(let error):
                    request.result.fail(error)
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
            try await request.result.futureResult.get()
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
        let fields = String(openSSHPublicKey: hostKey).split(separator: " ")
        guard fields.count >= 2, let blob = Data(base64Encoded: String(fields[1])),
              Data(SHA256.hash(data: blob)) == pin else {
            verified = false
            validationCompletePromise.fail(RangerError("SSH host key mismatch. Verify the fingerprint on the server."))
            return
        }
        verified = true
        validationCompletePromise.succeed(())
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard verified, availableMethods.contains(.password), let password else {
            nextChallengePromise.fail(RangerError("SSH password authentication failed. Check the username and password."))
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
    private let result: EventLoopPromise<String>
    private var output = Data()
    private var byteCount = 0
    private var exitStatus: Int?

    init(command: String, result: EventLoopPromise<String>) {
        self.command = command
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
        guard byteCount <= 512 * 1024 else {
            result.fail(RangerError("The SSH response exceeded the size limit."))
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
        guard exitStatus == 0, let text = String(data: output, encoding: .utf8) else {
            result.fail(RangerError("The SSH server did not confirm the command completed successfully."))
            return
        }
        result.succeed(text)
    }
}
