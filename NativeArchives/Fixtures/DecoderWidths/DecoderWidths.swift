// decoder-widths: what verifying or extracting archives takes by the number of decoders, against the number the formats
// choose themselves (`default`): the sweep behind `SystemResources.decoders(decodingAt:into:)`, for checking it on
// another Mac (NativeArchives/RESULTS.md, "The sweeps behind the rules"). Widths take turns, so a drift in the machine's speed falls
// on them all; `Tools/compare-runs` compares whole processes instead.
import ArgumentParser
import ArgumentParserMacros
import BytesAsync
import Darwin
import Disk
import Foundation
import NativeArchives
import System

/// libproc's, which Darwin's module leaves out: the footprint's maximum starts again from here.
@_extern(c, "proc_reset_footprint_interval") private func proc_reset_footprint_interval(_ process: Int32) -> Int32

/// One run's cost: seconds, instructions, and bytes.
private struct Sample {
    var wall = 0.0, processor = 0.0, instructions = 0.0, footprint = 0.0
}

/// The process's counters so far.
private func usage() -> rusage_info_v6 {
    var info = rusage_info_v6()
    // Unsafe: a pointer to `info` rebound to the type `proc_pid_rusage` is declared with. Safe: it writes a
    // `rusage_info_v6` there, as the flavor says, during the call.
    _ = withUnsafeMutablePointer(to: &info) { pointer in
        unsafe pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { unsafe proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
    }
    return info
}

/// Seconds a tick of the counters' clock takes.
private let secondsPerTick: Double = {
    var timebase = mach_timebase_info_data_t()
    // Unsafe: a pointer to `timebase`. Safe: written during the call.
    unsafe mach_timebase_info(&timebase)
    return Double(timebase.numer) / Double(timebase.denom) / 1e9
}()

private enum Mode: String, CaseIterable, ExpressibleByArgument {
    case verify, extract
}

/// A number of decoders, or the formats' own choice.
private enum Width: Hashable, ExpressibleByArgument, CustomStringConvertible {
    case automatic
    case count(Int)

    init?(argument: String) {
        if argument == "default" {
            self = .automatic
        } else if let count = Int(argument), count > 0 {
            self = .count(count)
        } else {
            return nil
        }
    }

    var description: String {
        switch self {
        case .automatic: "default"
        case let .count(count): "\(count)"
        }
    }
}

@DirectParsing
@main
struct DecoderWidths: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "decoder-widths", abstract: "Measures verifying or extracting archives by the number of decoders."
    )

    @Option(name: .customLong("width"), parsing: .upToNextOption, help: "Decoders, or \"default\" for the formats' choice.")
    private var widths: [Width] = [.automatic, .count(4), .count(8), .count(16), .count(32)]

    @Option(help: "Rounds after one that isn't counted.")
    private var rounds = 5

    @Option(help: "What to do with each archive: \(Mode.allCases.map(\.rawValue).joined(separator: " or ")).")
    private var mode = Mode.verify

    @Option(help: "The directory extractions go in, a new one each, deleted after it.")
    private var scratch = NSTemporaryDirectory() + "decoder-widths.noindex"

    @Option(help: "Tells the formats the disk writes this many bytes a second, rather than what this process finds.")
    private var writeRate: Double?

    @Option(help: "Seconds an archive's rounds may take: the round under way then is the last.")
    private var limit = 20.0

    @Argument(help: "The archives.")
    private var archives: [String]

    func run() async throws {
        print("archive\tmode\twidth\tmedian_ms\tmin_ms\tcpu_ms\tG_instructions\tpeak_MB\truns")
        for path in archives {
            var samples: [Width: [Sample]] = [:]
            let start = ContinuousClock.now
            for round in 0...max(1, rounds) {
                for width in round.isMultiple(of: 2) ? widths : widths.reversed() {
                    let sample = try await measure(path, width)
                    if round > 0 { samples[width, default: []].append(sample) }
                }
                if round > 0, (ContinuousClock.now - start) / .seconds(1) > limit { break }
            }
            for width in widths {
                guard let all = samples[width]?.sorted(by: { $0.wall < $1.wall }) else { continue }
                let median = all[all.count / 2]
                func text(_ value: Double, _ digits: Int) -> String { value.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX"))) }
                let columns = [
                    FilePath(path).lastComponent?.string ?? path, mode.rawValue, width.description, text(median.wall * 1e3, 2), text(all[0].wall * 1e3, 2),
                    text(median.processor * 1e3, 1), text(median.instructions / 1e9, 3), text(median.footprint / 1e6, 0), "\(all.count)",
                ]
                print(columns.joined(separator: "\t"))
            }
        }
    }

    private func measure(_ path: String, _ width: Width) async throws -> Sample {
        var resources = SystemResources.current
        if let writeRate { resources.storage = .init(writeRate: writeRate) }
        var options = ArchiveOptions(resources: resources)
        if case let .count(count) = width {
            options.read.decodeThreads = count
            options.decoders = count
        }
        let archive = try Archive.open(FilePath(path))
        defer { archive.close() }
        let output = FilePath(scratch).appending(UUID().uuidString)
        if mode == .extract { try FileManager.default.createDirectory(atPath: output.string, withIntermediateDirectories: true) }

        _ = proc_reset_footprint_interval(getpid())
        let before = usage(), start = ContinuousClock.now
        switch mode {
        case .extract: _ = try await archive.extract(to: output, options: options)
        case .verify: if let failure = try await archive.verify(options: options).first { throw failure.error }
        }
        let wall = (ContinuousClock.now - start) / .seconds(1), after = usage()
        // This run's own directory, made above.
        if mode == .extract { try FileManager.default.removeItem(atPath: output.string) }
        return Sample(
            wall: wall,
            processor: Double(after.ri_user_time + after.ri_system_time - before.ri_user_time - before.ri_system_time) * secondsPerTick,
            instructions: Double(after.ri_instructions - before.ri_instructions), footprint: Double(after.ri_interval_max_phys_footprint)
        )
    }
}
