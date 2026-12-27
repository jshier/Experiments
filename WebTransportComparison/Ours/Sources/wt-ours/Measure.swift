import BytesSockets
import Darwin

/// One line a measurement: ../../../README.md.
struct Measure {
    private let before = Self.usage(), start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

    private static func usage() -> rusage_info_v4 {
        var info = rusage_info_v4()
        withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
        return info
    }

    /// - Parameter last: When the last of it happened, if that isn't now.
    func end(_ name: String, _ scenario: String, _ operations: Int, last: UInt64? = nil, trips: [UInt64] = [], lost: Int? = nil) {
        let seconds = Double((last ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) - start) / 1e9, after = Self.usage()
        var base = mach_timebase_info()
        mach_timebase_info(&base)
        let ticks = after.ri_user_time + after.ri_system_time - before.ri_user_time - before.ri_system_time
        let cpu = Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9, trips = trips.sorted()
        func at(_ part: Double) -> String { trips.isEmpty ? "-" : "\(Double(trips[Int(Double(trips.count - 1) * part)] / 100) / 10)" }
        print([
            name, scenario, "\(operations)", "\(seconds)", "\(cpu)", "\(after.ri_instructions - before.ri_instructions)", "\(after.ri_cycles - before.ri_cycles)",
            "\(after.ri_lifetime_max_phys_footprint)", at(0.5), at(0.99), lost.map(String.init) ?? "-",
        ].joined(separator: "\t"))
    }
}
