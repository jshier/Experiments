import BytesSockets
import BytesTesting
import BytesTestSupport
import Darwin
import Foundation
import SwerfTestSupport
import Testing

/// A program whose output nobody reads any more.
@Suite(.lightNetworkTurns, .ownThreads(timeLimit: .minutes(1)))
struct StuckOutputTests {
    /// Its log is a pipe that's full, or has less room than it needs: it waits, but a signal ends it.
    @Test(arguments: [(SIGINT, []), (SIGTERM, ["-J"])] as [(Int32, [String])], [0, 1, 92, 511]) func `a signal ends it`(_ end: (signal: Int32, arguments: [String]), room: Int) throws {
        let directory = try TemporaryDirectory(prefix: "swerf")
        defer { directory.remove() }
        let path = directory.path("log").path
        #expect(mkfifo(path, 0o600) == 0)
        // (Open for both, it opens at once, and is never without a reader.)
        let pipe = Socket(owning: open(path, O_RDWR | O_NONBLOCK)), port = try #require(Socket.freePort())
        let server = try Program(#require(Programs.swerf), ["-s", "-p", "\(port)", "--logfile", path] + end.arguments)
        var connection: Socket?
        while connection == nil { connection = Socket.connected(SOCK_STREAM, to: UInt16(port)) }
        // It's there, and has taken the client. Whatever it said until now is thrown away, and there's no room for more.
        let control = try #require(connection)
        control.send([UInt8](repeating: 0x63, count: 36) + [0])
        #expect(control.receive(1) == [9])
        while true {
            let count = write(pipe.descriptor, [UInt8](repeating: 0, count: 512), 512)
            guard count > 0 else { break }
        }
        while write(pipe.descriptor, [0], 1) > 0 {}
        var bytes = [UInt8](repeating: 0, count: max(room, 1))
        #expect(room == 0 || read(pipe.descriptor, &bytes, room) == room)
        // Something that it has to say.
        control.send([99, 99, 99, 99])
        server.send(end.signal)
        // (Hung, it would be stopped after 20 seconds.)
        #expect(server.finish().exitCode == 0)
    }

    /// Started without standard output, it doesn't take what it opens, connections among it, for it.
    @Test func `no output at all`() throws {
        let port = try #require(Socket.freePort()), server = try Program("/bin/sh", ["-c", "exec '\(#require(Programs.swerf))' -s -B 127.0.0.1 -p \(port) <&- >&-"])
        var connection: Socket?
        while connection == nil { connection = Socket.connected(SOCK_STREAM, to: UInt16(port)) }
        let kinds = OpenSockets.kinds(in: server.identifier)
        #expect(kinds[STDIN_FILENO] == PROX_FDTYPE_VNODE && kinds[STDOUT_FILENO] == PROX_FDTYPE_VNODE && kinds.values.contains(PROX_FDTYPE_SOCKET))
        server.send(SIGTERM)
        #expect(server.finish().exitCode == 0)
    }
}
