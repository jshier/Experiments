@unsafe @preconcurrency import Benchmark // Its registry is unannotated; read once, after registration.
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// `maxDuration` bounds the measured loop and nothing else: a slow setup, one long iteration, or a hang runs on. This bounds
// all of it.

/// The longest a benchmark may take, its setup and teardown included: ``enforce(seconds:)``, called last in a suite's
/// `benchmarks` closure.
///
/// ```swift
/// let benchmarks: @Sendable () -> Void = {
///     Benchmark("Decode") { … }
///     BenchmarkLimit.enforce()
/// }
/// ```
public enum BenchmarkLimit {
    /// The environment variable that turns the limit off, to profile a benchmark for longer: any value.
    public static let offSwitch = "BENCHMARK_NO_LIMIT"

    /// Gives every benchmark registered so far `seconds` from the start of its setup to the end of its teardown. One still
    /// running then ends the process with a message naming it, and the run fails.
    ///
    /// Each benchmark's `maxDuration` must be at most 2 seconds less, room for setup and an iteration that overruns:
    /// more is a programming error, stopped here.
    ///
    /// An `alarm`, so no thread, no allocation, and no system call while a benchmark is measured.
    ///
    /// - Parameter inherentlyLong: Seconds for those whose work can't be made shorter, by name: a single large file's expansion, say. Not for what's
    ///   merely slow to set up or repeated too often. A name that isn't registered is a programming error too, so none outlives its benchmark.
    public static func enforce(seconds: UInt32 = 5, inherentlyLong: [String: UInt32] = [:]) {
        for name in inherentlyLong.keys {
            precondition(Benchmark.benchmarks.contains { $0.name == name }, "No benchmark is named \(name)")
        }
        // Unsafe: `getenv`'s string, only tested for presence. Safe: nothing changes the environment.
        guard unsafe getenv(offSwitch) == nil else { return }
        for benchmark in Benchmark.benchmarks {
            let seconds = inherentlyLong[benchmark.name] ?? seconds
            precondition(
                benchmark.configuration.maxDuration <= .seconds(Int(seconds) - 2),
                "\(benchmark.name): maxDuration \(benchmark.configuration.maxDuration) leaves no room under the \(seconds)-second limit"
            )
            let name = benchmark.name, setup = benchmark.configuration.setup, teardown = benchmark.configuration.teardown
            benchmark.configuration.setup = {
                Alarm.start(name, seconds: seconds)
                try await setup?()
            }
            // (Runs after the benchmark's own teardown.)
            benchmark.configuration.teardown = {
                try await teardown?()
                alarm(0)
            }
        }
    }
}

/// What the signal handler reads: made before the alarm is set, since a handler may only write and exit.
private enum Alarm {
    /// The message's address and length, and standard error as it was before a quiet run sent it to `/dev/null`.
    private static let message = Atomic<UInt>(0)
    private static let length = Atomic<Int>(0)
    private static let output = Atomic<Int32>(-1)

    static func start(_ name: String, seconds: UInt32) {
        let text = "\nBenchmark '\(name)' was still running after \(seconds) seconds, setup included: stopped (BenchmarkLimit).\n"
        // Unsafe: a C string never freed. Safe: one a benchmark, in a process that runs one, and the handler may read it to the end.
        let copy = unsafe strdup(text)
        if output.load(ordering: .relaxed) < 0 { output.store(dup(STDERR_FILENO), ordering: .relaxed) }
        length.store(text.utf8.count, ordering: .relaxed)
        message.store(UInt(bitPattern: copy), ordering: .releasing)
        // It only loads atomics, writes, and exits, which a handler may.
        signal(SIGALRM) { _ in
            if let text = unsafe UnsafePointer<CChar>(bitPattern: Alarm.message.load(ordering: .acquiring)) {
                _ = unsafe write(Alarm.output.load(ordering: .relaxed), text, Alarm.length.load(ordering: .relaxed))
            }
            _exit(1)
        }
        alarm(seconds)
    }
}
