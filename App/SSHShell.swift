import Foundation
import NIOCore
import NIOSSH

/// The event loop receives terminal bytes while the view reads snapshots and submits input.
final class SSHShell: @unchecked Sendable {
    private let lock = NSLock()
    private var channel: Channel?
    private var transcript = Data()
    private var revision = 0
    private enum Escape { case text, introducer, csi, osc, oscEscape }
    private var escape = Escape.text

    func run(host: Host) async throws {
        try await SSHConnection.withSession(url: host.url, password: Credentials.read(host.credentialKey),
                                            fingerprint: host.fingerprint ?? "", timeout: nil) { child, result in
            child.eventLoop.makeCompletedFuture {
                try child.pipeline.syncOperations.addHandler(ShellHandler(shell: self, result: result))
            }
        }
    }

    func display(after previous: Int) -> (Int, String, Bool)? {
        lock.withLock {
            guard revision != previous else { return nil }
            return (revision, String(decoding: transcript, as: UTF8.self), channel != nil)
        }
    }

    func send(_ input: String) async throws {
        guard let channel = lock.withLock({ self.channel }) else { throw RangerError("Shell disconnected.") }
        let data = SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(string: input)))
        try await channel.writeAndFlush(data)
    }

    fileprivate func connected(_ child: Channel?) {
        lock.withLock {
            channel = child
            revision &+= 1
        }
    }

    fileprivate func append(_ bytes: ByteBufferView) {
        lock.withLock {
            for byte in bytes {
                switch escape {
                case .text:
                    if byte == 27 { escape = .introducer }
                    else if byte == 8 || byte == 127 {
                        if let last = transcript.last, last < 128, last != 10 { transcript.removeLast() }
                    } else if byte >= 32 || byte == 10 || byte == 9 { transcript.append(byte) }
                case .introducer:
                    escape = byte == 91 ? .csi : byte == 93 ? .osc : .text
                case .csi:
                    if (64...126).contains(byte) { escape = .text }
                case .osc:
                    if byte == 7 { escape = .text }
                    else if byte == 27 { escape = .oscEscape }
                case .oscEscape:
                    escape = byte == 92 ? .text : .osc
                }
            }
            if transcript.count > 65_536 { transcript.removeFirst(transcript.count - 65_536) }
            revision &+= 1
        }
    }
}

private final class ShellHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    let shell: SSHShell
    let result: EventLoopPromise<Void>

    init(shell: SSHShell, result: EventLoopPromise<Void>) {
        self.shell = shell
        self.result = result
    }

    private var startup: Scheduled<Void>?

    func channelActive(context: ChannelHandlerContext) {
        let deadline = context.eventLoop.scheduleTask(in: .seconds(15)) { [result] in
            result.fail(RangerError("The server did not start a shell in time."))
        }
        self.startup = deadline
        result.futureResult.whenComplete { _ in deadline.cancel() }
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(wantReply: false, term: "dumb",
            terminalCharacterWidth: 80, terminalRowHeight: 24, terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: .init([:]))
        context.triggerUserOutboundEvent(pty).whenFailure { [result] in result.fail($0) }
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true))
            .whenFailure { [result] in result.fail($0) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelSuccessEvent {
            startup?.cancel()
            shell.connected(context.channel)
        }
        else if event is ChannelFailureEvent { result.fail(RangerError("The server refused the shell request.")) }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .byteBuffer(let buffer) = unwrapInboundIn(data).data { shell.append(buffer.readableBytesView) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { result.fail(error) }
    func channelInactive(context: ChannelHandlerContext) {
        shell.connected(nil)
        result.succeed(())
    }
}
