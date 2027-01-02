import Foundation
import NIOCore
import NIOSSH

final class TerminalLink: @unchecked Sendable {
    struct Size: Equatable, Sendable {
        let columns: Int
        let rows: Int
    }

    private let lock = NSLock()
    private var channel: Channel?
    private var size = Size(columns: 80, rows: 24)

    func run(host: Host, connected: @escaping @Sendable () -> Void, receive: @escaping @Sendable (ArraySlice<UInt8>) -> Void) async throws {
        try await SSHConnection.withSession(url: host.url, password: Credentials.read(host.credentialKey),
                                            fingerprint: host.fingerprint ?? "", timeout: nil) { child, result in
            child.setOption(ChannelOptions.autoRead, value: false).flatMapThrowing {
                try child.pipeline.syncOperations.addHandler(TerminalHandler(link: self, result: result, connected: connected, receive: receive))
            }
        }
    }

    func send(_ bytes: ArraySlice<UInt8>) {
        guard let channel = lock.withLock({ self.channel }) else { return }
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(bytes: bytes))), promise: nil)
    }

    func resize(to size: Size) {
        let channel = lock.withLock {
            self.size = size
            return self.channel
        }
        channel?.triggerUserOutboundEvent(SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: size.columns, terminalRowHeight: size.rows, terminalPixelWidth: 0, terminalPixelHeight: 0), promise: nil)
    }

    fileprivate func attach(_ channel: Channel) -> Size {
        lock.withLock {
            self.channel = channel
            return size
        }
    }

    fileprivate func detach() { lock.withLock { channel = nil } }
}

private final class TerminalHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    /// The emulator is locked while it reads a part, and the screen waits for it.
    private static let partLength = 16_384
    private let link: TerminalLink
    private let result: EventLoopPromise<Void>
    private let connected: @Sendable () -> Void
    private let receive: @Sendable (ArraySlice<UInt8>) -> Void
    private var output: [UInt8] = []
    private var reading: Task<Void, Never>?
    private var startup: Scheduled<Void>?
    private var hasShellEnded = false

    init(link: TerminalLink, result: EventLoopPromise<Void>, connected: @escaping @Sendable () -> Void,
         receive: @escaping @Sendable (ArraySlice<UInt8>) -> Void) {
        self.link = link
        self.result = result
        self.connected = connected
        self.receive = receive
    }

    func channelActive(context: ChannelHandlerContext) {
        let deadline = context.eventLoop.scheduleTask(in: .seconds(15)) { [result] in
            result.fail(RangerError("The server did not start a shell in time."))
        }
        startup = deadline
        result.futureResult.whenComplete { _ in deadline.cancel() }
        let size = link.attach(context.channel)
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(wantReply: false, term: "xterm-256color",
            terminalCharacterWidth: size.columns, terminalRowHeight: size.rows, terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: .init([:]))
        context.triggerUserOutboundEvent(pty).whenFailure { [result] in result.fail($0) }
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true))
            .whenFailure { [result] in result.fail($0) }
        context.read()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            startup?.cancel()
            connected()
        case is ChannelFailureEvent: result.fail(RangerError("The server refused the shell request."))
        case is SSHChannelRequestEvent.ExitStatus, is SSHChannelRequestEvent.ExitSignal: hasShellEnded = true
        default: break
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .byteBuffer(let buffer) = unwrapInboundIn(data).data { output.append(contentsOf: buffer.readableBytesView) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        let bytes = output
        output = []
        readMore(from: context.channel, after: bytes)
    }

    private func readMore(from channel: Channel, after bytes: [UInt8]) {
        reading = Task { [reading, receive] in
            await reading?.value
            for start in stride(from: 0, to: bytes.count, by: Self.partLength) {
                autoreleasepool { receive(bytes[start..<min(start + Self.partLength, bytes.count)]) }
            }
            channel.read()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { result.fail(error) }

    func channelInactive(context: ChannelHandlerContext) {
        link.detach()
        Task { [reading, result, hasShellEnded] in
            await reading?.value
            if hasShellEnded { result.succeed(()) } else { result.fail(SSHConnection.connectionLost) }
        }
    }
}
