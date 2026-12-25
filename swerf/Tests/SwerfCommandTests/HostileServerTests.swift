import BytesTesting
import BytesTestSupport
import Darwin
import SwerfTestSupport
import Testing

/// The program against a server that only says states, in an order that makes no test. (In a process of its own: one that crashes is an exit code.)
@Suite(.lightNetworkTurns, .ownThreads(timeLimit: .minutes(1)))
struct HostileServerTests {
    // 1 start, 2 running, 4 end, 9 parameters, 10 streams, 13 results, 14 display, 15 idle, 16 done.
    @Test(arguments: [[1], [1, 2], [2], [4], [13], [14], [16], [1, 13], [1, 14], [15], [9, 1], [9, 1, 2], [9, 13], [9, 14], [9, 16], [9, 9], [1, 1]] as [[UInt8]], [["-t", "1"], ["-n", "1"], ["-u"], ["-t", "1", "-J"]])
    func `states out of order`(states: [UInt8], arguments: [String]) throws {
        let listener = try #require(Socket.bound(SOCK_STREAM)), descriptor = listener.descriptor
        #expect(listen(descriptor, 8) == 0)
        let finish = try #require(startThread {
            let control = Socket(owning: accept(descriptor, nil, nil))
            _ = control.receive(37)
            control.send(states)
            shutdown(control.descriptor, SHUT_WR)
            _ = control.receive()
        })
        let result = try Program.run(#require(Programs.swerf), ["-c", "127.0.0.1", "-p", "\(listener.port)"] + arguments)
        finish()
        // (iperf3 takes a test for done when it's told so, whatever came before.)
        #expect(result.exitCode == 1, "\(result.exitCode): \(result.errors.prefix(300))")
        // Why is said where it's looked for.
        #expect(arguments.contains("-J") ? result.output.contains("\"error\"") : result.errors.contains("swerf: error - "))
        withExtendedLifetime(listener) {}
    }
}
