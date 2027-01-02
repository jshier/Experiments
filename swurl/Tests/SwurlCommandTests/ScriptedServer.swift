import BytesBase64
import BytesCrypto
import BytesSockets
import BytesTestSupport
import Darwin
import Synchronization

/// A TCP (or Unix-domain) server that follows a script, one list of steps for each connection in the order they come, and
/// keeps every byte each connection sent.
///
/// Plain blocking sockets and a thread for each connection (``LoopbackServer``). A connection past the script's last is closed at once, and counted. After its last
/// step a connection waits for the client to go.
final class ScriptedServer: Sendable {
    enum Step: Sendable {
        /// Reads a head and the body it announces (a length or chunks).
        case readRequest
        /// Reads up to the end of a head: what follows stays unread.
        case readHead
        /// Reads so many bytes, noted in hexadecimal digits as if they were a request's head.
        case read(Int)
        /// Reads a SOCKS5 greeting, whose second byte counts the rest, noted without GSSAPI (1): brew's curl has that, swurl hasn't.
        case readGreeting
        /// Reads the body the last head read announced.
        case readBody
        case send([UInt8])
        /// The same in writes of so many bytes.
        case sendInPieces([UInt8], Int)
        /// Answers the last head read, which asks for a WebSocket, with a 101, and sends these frames along with it: in writes of so many bytes, if it's not all at once.
        case openWebSocket([UInt8], pieces: Int = .max)
        /// Reads a client's frame, noted as if it were a request's head: its opcode, and its payload unmasked.
        case readFrame
        /// Reads the body, sending each piece back before reading the next.
        case echoBody
        /// Reads HTTP/2 frames (after the preface's head) up to the end of a request's stream.
        case readStream(UInt32)
        /// The same up to a WINDOW_UPDATE of a stream's.
        case readWindowUpdate(UInt32)
        /// The same up to some DATA of a stream's.
        case readData(UInt32)
        /// The same up to a stream's RST_STREAM.
        case readReset(UInt32)
        /// The same up to a PING, or the answer to one.
        case readPing(isAnswer: Bool = false)
        /// Sends no more, and reads until the client goes.
        case close
        /// Ends the connection with a reset.
        case reset
        /// From now on nothing comes from it any more, no acknowledgement either: as a network that's gone. (What it sends goes to an interface that's down.)
        case goSilent
        /// Goes on once the client's system has all that was sent, which takes a while on the loopback interface, too.
        case untilArrived
        /// Reads until the client goes.
        case waitForClose
        /// Lets every step waiting for the gate, in any connection of the same ``Gates``, go on.
        case open(Int)
        case wait(Int)
    }

    /// What connections (of several servers, too) wait for each other with.
    final class Gates: Sendable {
        private let opened = Mutex<Set<Int>>([])
        private let changed = Signal()

        func open(_ gate: Int) {
            opened.withLock { _ = $0.insert(gate) }
            changed.broadcast()
        }

        /// Every gate, for a test that's over: a script the client never finished mustn't hold its threads.
        func openAll() { open(-1) }

        func isOpen(_ gate: Int) -> Bool { opened.withLock { $0.contains(gate) } }

        func wait(_ gate: Int) { changed.wait { opened.withLock { $0.contains(gate) || $0.contains(-1) } } }
    }

    typealias Address = LoopbackServer.Address
    typealias Failure = LoopbackServer.Failure

    private let server: LoopbackServer
    private let gates: Gates
    private let records = Mutex<[[UInt8]]>([])

    /// The port it listens on; 0 for a Unix-domain socket.
    var port: UInt16 { server.port }

    init(_ address: Address = .ipv4, gates: Gates = Gates()) throws {
        self.gates = gates
        server = try LoopbackServer(address)
    }

    /// Starts answering. The scripts come now rather than at `init`, so that they can name the server's port.
    func start(_ scripts: [[Step]]) {
        server.start { [self] descriptor, index in
            var connection = Connection(descriptor: descriptor, gates: gates)
            if index < scripts.count { connection.run(scripts[index]) }
            records.withLock { records in
                while records.count <= index { records.append([]) }
                records[index] = connection.received
            }
        }
    }

    /// Waits for every connection to end, and gives what each sent.
    ///
    /// The clients must be gone: a connection ends when its client does.
    func stop() -> [[UInt8]] {
        gates.openAll()
        server.stop()
        return records.withLock { $0 }
    }

    // MARK: A connection

    private struct Connection {
        let descriptor: Int32
        let gates: Gates
        /// Everything the client sent, and how much of it the steps have used.
        var received: [UInt8] = []
        var used = 0
        /// The last head read.
        var head = ArraySlice<UInt8>()

        init(descriptor: Int32, gates: Gates) {
            self.descriptor = descriptor
            self.gates = gates
        }

        mutating func run(_ steps: [Step]) {
            for step in steps {
                switch step {
                case .readRequest: if readHead() { readBody() }
                case .readHead: readHead()
                case .readBody: readBody()
                case let .read(count): read(count)
                case .readGreeting:
                    while received.count - used < 2 || received.count - used < 2 + Int(received[used + 1]) { guard receive() else { return } }
                    let end = used + 2 + Int(received[used + 1]), methods = received[(used + 2)..<end].filter { $0 != 1 }
                    received.replaceSubrange((used + 1)..<end, with: [UInt8(methods.count)] + methods)
                    read(2 + methods.count)
                case let .send(bytes): send(bytes[...])
                case let .sendInPieces(bytes, size): sendInPieces(bytes, size)
                case let .openWebSocket(frames, size):
                    let key = RecordedHead(head).value("sec-websocket-key") ?? "", text = Array((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
                    let answer = Base64.encodedString(HashAlgorithm.sha1.hash(text.span.bytes).bytes)
                    sendInPieces([UInt8]("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(answer)\r\n\r\n".utf8) + frames, size)
                case .readFrame: readFrame()
                case .echoBody: readBody(echoing: true)
                // (DATA or HEADERS, with END_STREAM.)
                case let .readStream(stream): readFrames { $0 < 2 && $1 & 1 != 0 && $2 == stream }
                case let .readWindowUpdate(stream): readFrames { type, _, number in type == 8 && number == stream }
                case let .readData(stream): readFrames { type, _, number in type == 0 && number == stream }
                case let .readReset(stream): readFrames { type, _, number in type == 3 && number == stream }
                case let .readPing(isAnswer): readFrames { type, flags, _ in type == 6 && flags & 1 == (isAnswer ? 1 : 0) }
                case .close:
                    shutdown(descriptor, SHUT_WR)
                    readToEnd()
                    return
                case .reset:
                    var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
                    setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
                    return
                case .goSilent: SocketOptions.bind(descriptor, AF_INET, toInterface: if_nametoindex("gif0"))
                case .untilArrived:
                    var count: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
                    while getsockopt(descriptor, SOL_SOCKET, SO_NWRITE, &count, &size) == 0, count > 0 { sched_yield() }
                case .waitForClose:
                    readToEnd()
                    return
                case let .open(gate): gates.open(gate)
                case let .wait(gate): gates.wait(gate)
                }
            }
            readToEnd()
        }

        /// One `recv`: `false` at the end, or when the client reset the connection.
        private mutating func receive() -> Bool {
            let room = 64 << 10
            var isOpen = false
            received += [UInt8](unsafeUninitializedCapacity: room) { buffer, count in
                count = max(recv(descriptor, buffer.baseAddress, room, 0), 0)
                isOpen = count > 0
            }
            return isOpen
        }

        private mutating func readToEnd() { while receive() {} }

        @discardableResult private mutating func readHead() -> Bool {
            var searched = used
            while true {
                if let end = received.offset(of: [0x0D, 0x0A, 0x0D, 0x0A], from: searched) {
                    head = received[used..<(end + 4)]
                    used = end + 4
                    return true
                }
                searched = max(used, received.count - 3)
                guard receive() else { return false }
            }
        }

        /// Reads frames up to the first whose type, flags, and stream are what's waited for.
        private mutating func readFrames(until isLast: (UInt8, UInt8, UInt32) -> Bool) {
            let preface = [UInt8]("SM\r\n\r\n".utf8)
            while true {
                while received.count - used < 9 { guard receive() else { return } }
                if received[used...].starts(with: preface) { used += preface.count }
                while received.count - used < 9 { guard receive() else { return } }
                let header = Array(received[used..<used + 9]), size = header[..<3].reduce(0) { $0 << 8 | Int($1) }
                while received.count - used < 9 + size { guard receive() else { return } }
                used += 9 + size
                if isLast(header[3], header[4], header[5...].reduce(0) { $0 << 8 | UInt32($1) }) { return }
            }
        }

        private mutating func read(_ count: Int) {
            while received.count - used < count { guard receive() else { return } }
            let digits = received[used..<(used + count)].map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
            let note = [UInt8]("BYTES \(digits)\r\n\r\n".utf8)
            received.replaceSubrange(used..<(used + count), with: note)
            used += note.count
        }

        private mutating func readFrame() {
            while received.count - used < 2 { guard receive() else { return } }
            let first = received[used], short = Int(received[used + 1] & 0x7F), mask = used + (short < 126 ? 2 : short == 126 ? 4 : 10)
            while received.count < mask + 4 { guard receive() else { return } }
            let count = short < 126 ? short : received[(used + 2)..<mask].reduce(0) { $0 << 8 | Int($1) }
            while received.count < mask + 4 + count { guard receive() else { return } }
            let payload = (0..<count).map { received[mask + 4 + $0] ^ received[mask + $0 & 3] }
            let note = [UInt8]("FRAME \(first >> 7):\(first & 15) ".utf8) + (count > 1000 ? [UInt8]("\(count) bytes".utf8) : payload) + [0x0D, 0x0A, 0x0D, 0x0A]
            received.replaceSubrange(used..<(mask + 4 + count), with: note)
            used += note.count
        }

        private func sendInPieces(_ bytes: [UInt8], _ size: Int) {
            for start in stride(from: 0, to: bytes.count, by: Swift.min(size, bytes.count)) {
                guard send(bytes[start..<(start + Swift.min(size, bytes.count - start))]) else { break }
            }
        }

        @discardableResult private mutating func readBody(echoing: Bool = false) -> Bool {
            let head = RecordedHead(head)
            guard !head.isChunked else { return readChunks(echoing: echoing) }
            var left = head.contentLength
            while left > 0 {
                if used == received.count, !receive() { return false }
                let count = min(left, received.count - used)
                if echoing, !send(received[used..<(used + count)]) { return false }
                used += count
                left -= count
            }
            return true
        }

        private mutating func readChunks(echoing: Bool) -> Bool {
            while true {
                guard let line = readLine(), let size = Int(line.prefix { $0 != ";" }, radix: 16) else { return false }
                guard size > 0 else { break }
                while received.count - used < size + 2 { guard receive() else { return false } }
                if echoing, !send(received[used..<(used + size)]) { return false }
                used += size + 2
            }
            // Trailers, up to the empty line.
            while let line = readLine() { if line.isEmpty { return true } }
            return false
        }

        private mutating func readLine() -> String? {
            var searched = used
            while true {
                if let end = received.offset(of: [0x0D, 0x0A], from: searched) {
                    defer { used = end + 2 }
                    return String(decoding: received[used..<end], as: UTF8.self)
                }
                searched = max(used, received.count - 1)
                guard receive() else { return nil }
            }
        }

        @discardableResult private func send(_ bytes: ArraySlice<UInt8>) -> Bool {
            bytes.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                    guard count > 0 else { return false }
                    sent += count
                }
                return true
            }
        }
    }
}

extension [UInt8] {
    /// Where `bytes` are first found, by `memmem`: the standard library's searches are unspecialized, and very slow, in a debug build.
    func offset(of bytes: [UInt8], from start: Int) -> Int? {
        withUnsafeBytes { all in
            guard start < all.count, let found = memmem(all.baseAddress! + start, all.count - start, bytes, bytes.count) else { return nil }
            return UnsafeRawPointer(found) - all.baseAddress!
        }
    }
}

/// What a request's head says about its body.
struct RecordedHead {
    var lines: [String]

    init(_ bytes: ArraySlice<UInt8>) {
        lines = String(decoding: bytes, as: UTF8.self).split(separator: "\r\n", omittingEmptySubsequences: true).map(String.init)
    }

    func value(_ name: String) -> String? {
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == name else { continue }
            return String(line[line.index(after: colon)...].drop { $0 == " " })
        }
        return nil
    }

    var contentLength: Int { value("content-length").flatMap { Int($0) } ?? 0 }
    var isChunked: Bool { value("transfer-encoding")?.lowercased().hasSuffix("chunked") ?? false }
}
