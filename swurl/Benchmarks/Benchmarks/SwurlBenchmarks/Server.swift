import Darwin

/// A server for the benchmarks, in the process: a thread for each connection, answering by path from bytes made beforehand.
/// `/small` is 13 bytes, `/bytes/N` N of them with a length, `/chunked/N` the same in 4 KiB chunks; a POST's body is read and
/// `/small` answered, or with `countsBodies` how many bytes the body had. No HTTP library: it finds a head's end and a length, which
/// is all its own clients need. (`../servers` compiles this file too, as where uploads go.)
final class Server: Sendable {
    let port: UInt16
    /// By path, as bytes: a request is answered without allocating, so that what a benchmark counts is its client's.
    private let responses: [(path: [UInt8], response: [UInt8])]
    private let countsBodies: Bool

    init(_ paths: [String], port: UInt16 = 0, countsBodies: Bool = false) {
        self.countsBodies = countsBodies
        responses = paths.map { (Array($0.utf8), Self.response($0)) }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        address.sin_port = port.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(listener, $0, length) == 0 && listen(listener, 128) == 0 && getsockname(listener, $0, &length) == 0)
            }
        }
        self.port = UInt16(bigEndian: address.sin_port)
        Self.start { [self] in
            while case let connection = accept(listener, nil, nil), connection >= 0 { Self.start { self.serve(connection) } }
        }
    }

    private static func response(_ path: String) -> [UInt8] {
        let parts = path.split(separator: "/"), size = parts.count > 1 ? Int(parts[1])! : 13
        let body = [UInt8](unsafeUninitializedCapacity: size) { buffer, count in
            for index in 0..<size { buffer[index] = UInt8(truncatingIfNeeded: index &* 31) }
            count = size
        }
        let common = "HTTP/1.1 200 OK\r\nServer: bench\r\nDate: Wed, 23 Dec 2026 06:00:00 GMT\r\nContent-Type: application/octet-stream\r\n"
        guard parts[0] == "chunked" else { return Array("\(common)Content-Length: \(size)\r\nConnection: keep-alive\r\n\r\n".utf8) + body }
        var bytes = Array("\(common)Transfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n".utf8)
        for start in stride(from: 0, to: size, by: 4096) {
            let end = min(start + 4096, size)
            bytes += Array("\(String(end - start, radix: 16))\r\n".utf8) + body[start..<end] + [13, 10]
        }
        return bytes + Array("0\r\n\r\n".utf8)
    }

    private func serve(_ connection: Int32) {
        var on: Int32 = 1
        setsockopt(connection, IPPROTO_TCP, TCP_NODELAY, &on, 4)
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16)
        defer { buffer.deallocate(); close(connection) }
        var filled = 0
        while true {
            // A head, then as much body as it announces.
            var headEnd = 0
            while headEnd == 0 {
                if let end = memmem(buffer.baseAddress!, filled, "\r\n\r\n", 4) { headEnd = end - UnsafeMutableRawPointer(buffer.baseAddress!) + 4; break }
                let count = recv(connection, buffer.baseAddress! + filled, buffer.count - filled, 0)
                guard count > 0 else { return }
                filled += count
            }
            var remaining = 0
            // (Some clients write their fields' names in lowercase.)
            if let length = Self.find("ength: ", in: buffer, headEnd) {
                var index = length + 7
                while buffer[index] &- 0x30 < 10 {
                    remaining = remaining * 10 + Int(buffer[index] - 0x30)
                    index += 1
                }
            }
            if Self.find("xpect: 100-continue", in: buffer, headEnd) != nil { _ = "HTTP/1.1 100 Continue\r\n\r\n".withCString { send(connection, $0, 25, 0) } }
            let bodyByteCount = remaining, isCounted = countsBodies && buffer[0] == UInt8(ascii: "P")
            remaining -= filled - headEnd
            // A GET's path starts after its method; everything else is `/small`.
            var chosen = 0
            if buffer[0] == UInt8(ascii: "G") {
                for (index, entry) in responses.enumerated() where memcmp(buffer.baseAddress! + 4, entry.path, entry.path.count) == 0
                    && buffer[4 + entry.path.count] == 0x20 { chosen = index }
            }
            while remaining > 0 {
                let count = recv(connection, buffer.baseAddress!, min(buffer.count, remaining), 0)
                guard count > 0 else { return }
                remaining -= count
            }
            filled = 0
            if isCounted {
                let count = "\(bodyByteCount)\n", answer = "HTTP/1.1 200 OK\r\nContent-Length: \(count.utf8.count)\r\nContent-Type: text/plain\r\n\r\n\(count)"
                guard answer.withCString({ send(connection, $0, answer.utf8.count, 0) }) == answer.utf8.count else { return }
                continue
            }
            var sent = 0
            while sent < responses[chosen].response.count {
                let count = responses[chosen].response.withUnsafeBytes { send(connection, $0.baseAddress! + sent, $0.count - sent, 0) }
                guard count > 0 else { return }
                sent += count
            }
        }
    }

    private static func find(_ text: StaticString, in buffer: UnsafeMutableRawBufferPointer, _ count: Int) -> Int? {
        memmem(buffer.baseAddress!, count, text.utf8Start, text.utf8CodeUnitCount).map { $0 - UnsafeMutableRawPointer(buffer.baseAddress!) }
    }

    private final class Job: Sendable {
        let body: @Sendable () -> Void
        init(_ body: @escaping @Sendable () -> Void) { self.body = body }
    }

    private static func start(_ body: @escaping @Sendable () -> Void) {
        var thread: pthread_t?
        pthread_create(&thread, nil, {
            Unmanaged<Job>.fromOpaque($0).takeRetainedValue().body()
            return nil
        }, Unmanaged.passRetained(Job(body)).toOpaque())
        pthread_detach(thread!)
    }
}
