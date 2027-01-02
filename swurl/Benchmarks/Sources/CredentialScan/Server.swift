import BytesTestSupport
import Darwin
import Foundation

/// A server in a process of its own, so that what it has read of the requests isn't in the client's memory: this program again, with `--serve`.
enum Server {
    /// Starts one; the port it listens on. It ends with this process.
    static func start() -> UInt16 {
        let process = Process(), output = Pipe(), input = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--serve"]
        process.standardOutput = output
        process.standardInput = input
        try! process.run()
        // (Kept open until the end, which is how it knows of that.)
        held = input
        return UInt16(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .newlines))!
    }

    private nonisolated(unsafe) static var held: Pipe?

    /// What the other process does.
    static func serve() throws -> Never {
        let server = try LoopbackServer()
        server.start { connection, _ in answer(connection) }
        print(server.port)
        fflush(stdout)
        _ = FileHandle.standardInput.readDataToEndOfFile()
        exit(0)
    }

    /// Answers a connection's requests, a CONNECT among them, until it's closed: over HTTP/2 if that's how it begins.
    private static func answer(_ connection: Int32) {
        var bytes: [UInt8] = [], isHTTP2 = false
        let preface = Array("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
        while true {
            if !isHTTP2, bytes.starts(with: preface) {
                isHTTP2 = true
                bytes.removeFirst(preface.count)
                send([0, 0, 0, 4, 0, 0, 0, 0, 0], on: connection)
            }
            while let count = isHTTP2 ? answerFrame(bytes, on: connection) : answerRequest(bytes, preface, on: connection) { bytes.removeFirst(count) }
            guard receive(&bytes, from: connection) else { return }
        }
    }

    /// Answers the request at the start of `bytes`, if all of it is there; its size.
    private static func answerRequest(_ bytes: [UInt8], _ preface: [UInt8], on connection: Int32) -> Int? {
        guard !bytes.starts(with: preface.prefix(3)), let end = bytes.firstRange(of: Array("\r\n\r\n".utf8))?.upperBound else { return nil }
        let head = String(decoding: bytes[..<end], as: UTF8.self)
        let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
        guard bytes.count >= end + length else { return nil }
        send(Array((head.hasPrefix("CONNECT") ? "HTTP/1.1 200 OK\r\n\r\n" : "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok").utf8), on: connection)
        return end + length
    }

    /// Answers the frame at the start of `bytes`, if all of it is there: a request with 200 and nothing else.
    private static func answerFrame(_ bytes: [UInt8], on connection: Int32) -> Int? {
        guard bytes.count >= 9 else { return nil }
        let length = Int(bytes[0]) << 16 | Int(bytes[1]) << 8 | Int(bytes[2])
        guard bytes.count >= 9 + length else { return nil }
        switch (bytes[3], bytes[4]) {
        case (1, _): send([0, 0, 1, 1, 5] + bytes[5..<9] + [0x88], on: connection)
        case (4, 0): send([0, 0, 0, 4, 1, 0, 0, 0, 0], on: connection)
        case (6, 0): send([0, 0, 8, 6, 1, 0, 0, 0, 0] + bytes[9..<17], on: connection)
        default: break
        }
        return 9 + length
    }

    private static func send(_ bytes: [UInt8], on connection: Int32) { _ = write(connection, bytes, bytes.count) }

    private static func receive(_ bytes: inout [UInt8], from connection: Int32) -> Bool {
        var room = [UInt8](repeating: 0, count: 1 << 16)
        let count = read(connection, &room, room.count)
        guard count > 0 else { return false }
        bytes += room[..<count]
        return true
    }
}
