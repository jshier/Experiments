import Bytes
import Darwin
import WebSocket

// Receiving and sending in memory: the same bytes as in Rust/src/memory.rs, and a line for each `library, job, role, kind, size, ns, instructions` a message.

private func instructions() -> UInt64 {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
    return info.ri_instructions
}

private func payload(_ size: Int, isText: Bool) -> [UInt8] {
    if isText {
        let text = Array("the quick brown fox jumps over it; ".utf8)
        return (0..<size).map { text[$0 % 35] }
    }
    var x: UInt64 = 0x9E37_79B9_7F4A_7C15
    return (0..<size).map { _ in
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        return UInt8(truncatingIfNeeded: x)
    }
}

/// Frames as the other end sends them, always masked by the same key.
private func frames(_ payload: [UInt8], isText: Bool, masked: Bool, count: Int) -> [UInt8] {
    var sender = WebSocketConnection(role: masked ? .client : .server) { keys in
        for offset in stride(from: 0, to: keys.byteCount, by: 4) { keys.storeBytes(of: 0x3D21_FA37, toByteOffset: offset, as: UInt32.self) }
    }
    for _ in 0..<count { try! sender.send(payload.span.bytes, as: isText ? .text : .binary) }
    let segment = sender.segment(at: 0)
    return [UInt8](copying: segment.bytes)
}

@inline(never)
private func receive(_ connection: inout WebSocketConnection, _ all: RawSpan) -> Int {
    var bytes = all, total = 0
    while case let .message(part) = try! connection.next(in: &bytes) { total &+= part.bytes.byteCount }
    return total
}

@inline(never)
private func receive(_ connection: inout WebSocketConnection, _ all: inout MutableRawSpan) -> Int {
    var bytes = all._mutatingExtracting(...), total = 0
    while case let .message(part) = try! connection.next(in: &bytes) { total &+= part.bytes.byteCount }
    return total
}

@inline(never)
private func send(_ connection: inout WebSocketConnection, _ payload: RawSpan, _ kind: WebSocketMessageKind, _ count: Int) {
    for _ in 0..<count { try! connection.send(payload, as: kind) }
    connection.didSend(connection.outputByteCount)
}

/// A server's frames whose payloads stay where they are, as a socket's `writev` takes them: as those who queue a reference, or write header and payload in one call.
@inline(never)
private func sendInPlace(_ connection: inout WebSocketConnection, _ payload: RawSpan, _ kind: WebSocketMessageKind, _ count: Int) {
    for _ in 0..<count {
        while try! !connection.sendInPlace(byteCount: payload.byteCount, as: kind) { _ = connection.didSend(connection.outputByteCount) }
    }
    _ = connection.didSend(connection.outputByteCount)
}

private func measure(_ name: String, _ messages: Int, library: String = "HTTPBytes", setup: () -> Void = {}, _ work: () -> Void) {
    var ns = Double.infinity, count = Double.infinity
    for _ in 0..<4 {
        setup()
        let i = instructions(), start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        work()
        ns = min(ns, Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / Double(messages))
        count = min(count, Double(instructions() - i) / Double(messages))
    }
    let tenths = Int((ns * 10).rounded())
    print("\(library)\t\(name)\t\(tenths / 10).\(tenths % 10)\t\(Int(count.rounded()))")
}

func inMemory() {
    for size in [16, 125, 1024, 16384, 1 << 20] {
        let batch = max(1, 256 * 1024 / (size + 14)), `repeat` = min(max((16 << 20) / (size * batch), 4), 20), messages = batch * `repeat`
        for isText in [false, true] {
            let payload = payload(size, isText: isText), kind = isText ? "text" : "binary"
            let plain = frames(payload, isText: isText, masked: false, count: batch), masked = frames(payload, isText: isText, masked: true, count: batch)
            measure("receive\tclient\t\(kind)\t\(size)", messages) {
                var client = WebSocketConnection(role: .client), total = 0
                for _ in 0..<`repeat` { total += receive(&client, plain.span.bytes) }
                precondition(total == size * messages)
            }
            // (Unmasking changes them: fresh copies for each round.)
            var copies: [[UInt8]] = []
            let refresh = { copies = (0..<`repeat`).map { _ in Array(unsafeUninitializedCapacity: masked.count) { memcpy($0.baseAddress!, masked, masked.count); $1 = masked.count } } }
            measure("receive\tserver\t\(kind)\t\(size)", messages, setup: refresh) {
                var server = WebSocketConnection(role: .server), total = 0
                for index in 0..<`repeat` {
                    var span = copies[index].mutableSpan
                    var bytes = span.mutableBytes
                    total += receive(&server, &bytes)
                }
                precondition(total == size * messages)
            }
            for role in [WebSocketRole.client, .server] {
                var connection = WebSocketConnection(role: role)
                measure("send\t\(role)\t\(kind)\t\(size)", messages) { for _ in 0..<`repeat` { send(&connection, payload.span.bytes, isText ? .text : .binary, batch) } }
                guard role == .server, size >= 16384 else { continue }
                measure("send\t\(role)\t\(kind)\t\(size)", messages, library: "HTTPBytes, in place") {
                    for _ in 0..<`repeat` { sendInPlace(&connection, payload.span.bytes, isText ? .text : .binary, batch) }
                }
            }
        }
    }
}
