import Foundation
import NIOCore
import NIOSSH

enum SFTPOp: UInt8 {
    case initialize = 1, version, open, close, read, write
    case openDirectory = 11, readDirectory, remove
    case rename = 18
    case status = 101, handle, data, names
}

extension ByteBuffer {
    mutating func sftpNumber<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        guard let value = readInteger(as: type) else { throw RangerError("Incomplete SFTP response.") }
        return value
    }

    mutating func sftpBytes() throws -> [UInt8] {
        let count = try sftpNumber(UInt32.self)
        guard let value = readBytes(length: Int(count)) else { throw RangerError("Invalid SFTP string.") }
        return value
    }

    mutating func putBytes(_ bytes: [UInt8]) {
        writeInteger(UInt32(bytes.count))
        writeBytes(bytes)
    }

    mutating func putPath(_ path: String) { putBytes(Array(path.utf8)) }
}

struct SFTPReply: Sendable {
    let type: SFTPOp
    var body: ByteBuffer

    func unpack(_ expected: SFTPOp, allowEnd: Bool = false) throws -> ByteBuffer? {
        if type == .status {
            var buffer = body
            let code = try buffer.sftpNumber(UInt32.self)
            if allowEnd && code == 1 { return nil }
            if code == 0 && expected == .status { return buffer }
            let message = String(decoding: try buffer.sftpBytes(), as: UTF8.self)
            throw RangerError(message.isEmpty ? "SFTP request failed (\(code))." : message)
        }
        guard type == expected else { throw RangerError("Unexpected SFTP response.") }
        return body
    }
}

// A session issues one request at a time. All channel state lives on its event loop.
final class SFTPChannel: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    private let channel: Channel
    private let ready: @Sendable (SFTPChannel) -> Void
    private let failed: @Sendable (Error) -> Void
    private var buffer = ByteBuffer()
    private var negotiated = false
    private var nextID: UInt32 = 0
    private var pending: EventLoopPromise<SFTPReply>?
    private var stopped = false
    private var timer: Scheduled<Void>?

    init(channel: Channel, ready: @escaping @Sendable (SFTPChannel) -> Void, failed: @escaping @Sendable (Error) -> Void) {
        self.channel = channel
        self.ready = ready
        self.failed = failed
    }

    func channelActive(context: ChannelHandlerContext) {
        let request = SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true)
        context.triggerUserOutboundEvent(request).whenFailure { self.stop($0) }
        var packet = ByteBuffer()
        packet.writeInteger(SFTPOp.initialize.rawValue)
        packet.writeInteger(UInt32(3))
        send(packet)
    }

    func request(_ op: SFTPOp, _ payload: ByteBuffer) async throws -> SFTPReply {
        try Task.checkCancellation()
        return try await channel.eventLoop.flatSubmit {
            guard !self.stopped, self.channel.isActive, self.pending == nil else {
                return self.channel.eventLoop.makeFailedFuture(RangerError("SFTP session is unavailable."))
            }
            self.nextID &+= 1
            let promise = self.channel.eventLoop.makePromise(of: SFTPReply.self)
            self.pending = promise
            var packet = ByteBuffer()
            packet.writeInteger(op.rawValue)
            packet.writeInteger(self.nextID)
            packet.writeImmutableBuffer(payload)
            self.send(packet)
            return promise.futureResult
        }.get()
    }

    private func send(_ packet: ByteBuffer) {
        var frame = ByteBuffer()
        frame.writeInteger(UInt32(packet.readableBytes))
        frame.writeImmutableBuffer(packet)
        timer?.cancel()
        timer = channel.eventLoop.scheduleTask(in: .seconds(25)) { self.stop(RangerError("SFTP request timed out.")) }
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(frame))).whenFailure { self.stop($0) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard !stopped, message.type == .channel, case .byteBuffer(let bytes) = message.data else { return }
        buffer.writeImmutableBuffer(bytes)
        do {
            while let size = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) {
                guard size >= 5 && size <= 1024 * 1024 else { throw RangerError("Invalid SFTP packet size.") }
                guard buffer.readableBytes >= 4 + Int(size) else { return }
                buffer.moveReaderIndex(forwardBy: 4)
                guard var body = buffer.readSlice(length: Int(size)),
                      let type = try SFTPOp(rawValue: body.sftpNumber(UInt8.self)) else {
                    throw RangerError("Unknown SFTP response.")
                }
                let id = try body.sftpNumber(UInt32.self)
                timer?.cancel()
                if !negotiated {
                    guard type == .version && id == 3 else { throw RangerError("The server must support SFTP version 3.") }
                    negotiated = true
                    ready(self)
                } else {
                    guard let promise = pending, id == nextID else { throw RangerError("Unexpected SFTP request identifier.") }
                    pending = nil
                    promise.succeed(SFTPReply(type: type, body: body))
                }
                buffer.discardReadBytes()
            }
        } catch { stop(error) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelFailureEvent { stop(RangerError("The server declined the SFTP subsystem.")) }
        else { context.fireUserInboundEventTriggered(event) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { stop(error) }

    func channelInactive(context: ChannelHandlerContext) {
        stop(RangerError("SFTP connection closed."))
        context.fireChannelInactive()
    }

    private func stop(_ error: Error) {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        pending?.fail(error)
        pending = nil
        failed(error)
    }
}
