import Bytes
import BytesTesting
import BytesTestSupport
import NativeStuffIt
import Testing

/// Forks checked at once: classic StuffIt's and StuffIt 5's, whatever the workers.
@Suite(.ownThreads(timeLimit: .minutes(1))) struct VerificationTests {
    /// Two containers' archives of the same files, 1 MiB and more a fork, some of them damaged after they were made.
    static func archive(_ format: StuffItFormat) throws -> [UInt8] {
        let forks = (0..<16).map { index in [UInt8](repeating: UInt8(index + 1), count: 1 << 20 | (index * 7 % 16) << 10) }
        var bytes = if format == .classic {
            ClassicWriter.archive((0..<8).map { ClassicWriter.file("f\($0)", data: forks[2 * $0 + 1], resource: forks[2 * $0]) })
        } else {
            StuffIt5Writer.archive((0..<8).map { StuffIt5Writer.file("f\($0)", data: forks[2 * $0 + 1], resource: forks[2 * $0]) })
        }
        for index in damaged {
            // A byte in the middle of the fork's run of them.
            let run = [UInt8](repeating: UInt8(index + 1), count: 64)
            let start = try #require((0..<(bytes.count - 64)).first { bytes[$0] == run[0] && bytes[$0..<($0 + 64)].elementsEqual(run) })
            bytes[start + 1_000] = 0
        }
        return bytes
    }

    /// A file's resource fork is even, its data fork odd.
    static let damaged = [0, 5, 6, 7, 15]

    @Test(arguments: [StuffItFormat.classic, .stuffIt5]) func failuresComeInTheArchivesOrder(format: StuffItFormat) async throws {
        try await withArchive(Self.archive(format)) { archive in
            #expect(archive.format == format)
            for workers in [1, 2, 8] {
                let failures = try await archive.verify(workers: workers)
                #expect(failures.map(\.path) == Self.damaged.map { "f\($0 / 2)" }, "\(workers) workers")
                #expect(failures.map(\.fork) == Self.damaged.map { $0 % 2 == 0 ? .resource : .data }, "\(workers) workers")
                for failure in failures {
                    guard case .crcMismatch(failure.path, _, _) = failure.error else {
                        Issue.record("\(failure)")
                        continue
                    }
                }
            }
        }
    }

    /// Cancelled before it starts: thrown, not a list that looks clean.
    @Test(arguments: [StuffItFormat.classic, .stuffIt5], [1, 4]) func cancellation(format: StuffItFormat, workers: Int) async throws {
        try await withArchive(Self.archive(format)) { archive in
            await #expect(throws: StuffItError.cancelled) {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.cancelAll()
                    group.addTask { _ = try await archive.verify(workers: workers) }
                    try await group.waitForAll()
                }
            }
        }
    }
}
