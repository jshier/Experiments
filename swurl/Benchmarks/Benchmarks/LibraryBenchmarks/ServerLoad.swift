import Darwin
import Foundation

/// How busy the servers' processes are while a row is measured, for `../turns`: a client that waits for a server that can't do more isn't told from another by time.
///
/// `SWURL_SERVER_PIDS` names them, by comma. Without it nothing is looked at.
enum ServerLoad {
    private static let servers = (ProcessInfo.processInfo.environment["SWURL_SERVER_PIDS"] ?? "").split(separator: ",").compactMap { pid_t($0) }
    // Written by one benchmark's setup, read by its teardown.
    private nonisolated(unsafe) static var before: [UInt64] = [], began: UInt64 = 0

    private static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Nanoseconds of CPU time each has used.
    private static func spent() -> [UInt64] {
        var base = mach_timebase_info()
        mach_timebase_info(&base)
        return servers.map { server in
            var info = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(server, RUSAGE_INFO_V4, $0) } }
            precondition(result == 0, "no server \(server)")
            return (info.ri_user_time + info.ri_system_time) * UInt64(base.numer) / UInt64(base.denom)
        }
    }

    static func start() {
        guard !servers.isEmpty else { return }
        (before, began) = (spent(), now())
    }

    /// Prints the cores that the busiest used, and all together.
    static func stop() {
        guard !servers.isEmpty else { return }
        let wall = Double(now() - began), used = zip(spent(), before).map { Double($0 - $1) / wall }
        print("servers: \(used.max()!) \(used.reduce(0, +))")
    }
}
