import Darwin
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

// SwiftNIO's WebSockets on one event loop, as its example servers and clients do them, flushed once for all that a read brought:
//   ws-nio echo PORT
//   ws-nio client PORT SIZE IN-FLIGHT CONNECTIONS

let arguments = CommandLine.arguments
func number(_ index: Int) -> Int { Int(arguments[index])! }
let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

final class Echo: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .binary, .text, .continuation:
            context.write(wrapOutboundOut(WebSocketFrame(fin: frame.fin, opcode: frame.opcode, data: frame.unmaskedData)), promise: nil)
        case .connectionClose: context.close(promise: nil)
        default: break
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) { context.flush() }
    func errorCaught(context: ChannelHandlerContext, error _: any Error) { context.close(promise: nil) }
}

final class Exchange: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    let payload: ByteBuffer, inFlight: Int

    init(_ payload: ByteBuffer, _ inFlight: Int) {
        self.payload = payload
        self.inFlight = inFlight
    }

    private func send(_ context: ChannelHandlerContext) {
        context.write(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(), data: payload)), promise: nil)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        for _ in 0..<inFlight { send(context) }
        context.flush()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        precondition(frame.data.readableBytes == payload.readableBytes)
        send(context)
    }

    func channelReadComplete(context: ChannelHandlerContext) { context.flush() }
}

if arguments[1] == "echo" {
    let upgrader = NIOWebSocketServerUpgrader(
        maxFrameSize: 64 << 20, shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
        upgradePipelineHandler: { channel, _ in channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Echo()) } }
    )
    let channel = try ServerBootstrap(group: group)
        .serverChannelOption(ChannelOptions.backlog, value: 1024)
        .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { $0.pipeline.configureHTTPServerPipeline(withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })) }
        .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
        .bind(host: "127.0.0.1", port: number(2)).wait()
    print("ready")
    fflush(stdout)
    try channel.closeFuture.wait()
} else {
    let payload = ByteBuffer(repeating: 0x61, count: number(3)), inFlight = number(4)
    for _ in 0..<number(5) {
        let upgrader = NIOWebSocketClientUpgrader(maxFrameSize: 64 << 20) { channel, _ in
            channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Exchange(payload, inFlight)) }
        }
        let channel = try ClientBootstrap(group: group)
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelInitializer { $0.pipeline.addHTTPClientHandlers(withClientUpgrade: (upgraders: [upgrader], completionHandler: { _ in })) }
            .connect(host: "127.0.0.1", port: number(2)).wait()
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/")
        head.headers.add(name: "Host", value: "127.0.0.1")
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        try channel.writeAndFlush(HTTPClientRequestPart.end(nil)).wait()
    }
    while true { sleep(1000) }
}
