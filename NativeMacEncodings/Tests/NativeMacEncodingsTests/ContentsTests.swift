import Bytes
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import Testing

/// `MacEncodedFile.readContents`: every fork of every file, whole and in ranges, against what extraction and the sources
/// give; the bodies' answers; the order; damage.
@Suite(.diskLifetimes) struct ContentsTests {
    struct Key: Hashable, CustomStringConvertible {
        var file: Int
        var fork: MacFork
        var description: String { "\(file)/\(fork)" }
    }

    /// What one read gave.
    struct Reading {
        var events: [String] = []
        var data: [Key: [UInt8]] = [:]
        var pieceSizes: [Key: [Int]] = [:]
        var checks: [Key: String] = [:]
        var stopped = false
    }

    /// The bodies' answers, by event (default: continue).
    struct Answers {
        var begin: (Key) -> ContentFlow = { _ in .continue }
        /// With the key and the pieces given so far for it.
        var piece: (Key, Int) -> ContentFlow = { _, _ in .continue }
        var end: (Key, String) -> ContentFlow = { _, _ in .continue }
    }

    static func label(_ check: ContentCheck<MacEncodingError>) -> String {
        switch check {
        case .checked: "checked"
        case .noChecksum: "noChecksum"
        case .partialRange: "partialRange"
        case .skipped: "skipped"
        case .disabled: "disabled"
        case .noContents: "noContents"
        case .failed: "failed"
        }
    }

    static func read(
        _ file: MacEncodedFile, _ forks: [(file: Int, fork: MacFork)], range: Range<Int>? = nil, verifies: Bool = true, answers: Answers = .init()
    ) throws(MacEncodingError) -> Reading {
        var reading = Reading()
        var current = Key(file: -1, fork: .data)
        reading.stopped = try file.readContents(
            of: forks, range: range, verifies: verifies,
            begin: { index, fork in
                current = Key(file: index, fork: fork)
                reading.events.append("begin \(current)")
                reading.data[current] = []
                reading.pieceSizes[current] = []
                return answers.begin(current)
            },
            piece: { bytes in
                reading.data[current, default: []] += [UInt8](copying: bytes)
                reading.pieceSizes[current, default: []].append(bytes.byteCount)
                reading.events.append("piece \(current)")
                return answers.piece(current, reading.pieceSizes[current]?.count ?? 0)
            },
            end: { index, fork, check in
                let key = Key(file: index, fork: fork)
                #expect(key == current, "end for \(key) while \(current) is open")
                reading.checks[key] = label(check)
                reading.events.append("end \(key) \(label(check))")
                return answers.end(key, label(check))
            }
        )
        return reading
    }

    // MARK: Samples

    struct Sample {
        var name: String
        var bytes: [UInt8]
        var data: [UInt8]
        var resource: [UInt8]
        /// BinHex's forks have CRCs.
        var checksummed: Bool
        /// uuencode and Base64 hold a data fork only.
        var hasResource: Bool
    }

    static func samples(dataCount: Int, resourceCount: Int, seed: UInt64 = 5) -> [Sample] {
        var file = MacFile()
        file.name = Array("Sample".utf8)
        file.data = RoundTrip.contents(dataCount, kind: 1, seed: seed)
        file.resource = RoundTrip.contents(resourceCount, kind: 0, seed: seed &+ 1)
        var plain = file
        plain.resource = []
        let both = (file.data, file.resource)
        return [
            Sample(name: "in.bin", bytes: file.macBinary(version: 1), data: both.0, resource: both.1, checksummed: false, hasResource: true),
            Sample(name: "in2.bin", bytes: file.macBinary(version: 2), data: both.0, resource: both.1, checksummed: false, hasResource: true),
            Sample(name: "in3.bin", bytes: file.macBinary(version: 3), data: both.0, resource: both.1, checksummed: false, hasResource: true),
            Sample(name: "in.hqx", bytes: file.binHex(), data: both.0, resource: both.1, checksummed: true, hasResource: true),
            Sample(name: "in.as", bytes: file.appleSingle(), data: both.0, resource: both.1, checksummed: false, hasResource: true),
            Sample(name: "in.uu", bytes: plain.uuencoded(), data: both.0, resource: [], checksummed: false, hasResource: false),
            Sample(name: "in64.uu", bytes: plain.base64(), data: both.0, resource: [], checksummed: false, hasResource: false),
        ]
    }

    static let everyFork: [(file: Int, fork: MacFork)] = [(0, .data), (0, .resource)]

    // MARK: Whole forks

    /// Every fork of every fixture, as extraction writes it.
    @Test(.needs(.extendedAttributes, .creationTimes), .enabled(if: Fixtures.available, "run Tools/test-data fetch mac-encodings"),
          arguments: FixtureTests.fixtures + ["appledouble2"])
    func fixturesMatchExtraction(fixture: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let file = try MacEncodedFile(path: Fixtures.path(fixture))
        defer { file.close() }
        let extracted = try await extract(file, in: directory)
        let forks = file.files.indices.flatMap { [(file: $0, fork: MacFork.data), (file: $0, fork: MacFork.resource)] }
        let reading = try Self.read(file, forks)
        #expect(!reading.stopped)
        for (index, item) in file.files.enumerated() {
            let written = try #require(extracted.items[item.name], "\(fixture): no \(readable(item.name)) written")
            #expect(reading.data[Key(file: index, fork: .data)] == written.contents, "\(fixture) \(index): data")
            #expect(reading.data[Key(file: index, fork: .resource)] == (written.attributes?["com.apple.ResourceFork"] ?? []), "\(fixture) \(index): resource")
            for fork in [MacFork.data, .resource] {
                let check = reading.checks[Key(file: index, fork: fork)]
                #expect(check != "failed" && check != "partialRange" && check != "skipped", "\(fixture) \(index) \(fork): \(check ?? "none")")
                if file.format == .binHex { #expect(check == "checked", "\(fixture) \(fork)") }
            }
        }
        // Begins and ends, in file order.
        #expect(reading.events.filter { $0.hasPrefix("begin") } == forks.map { "begin \(Key(file: $0.file, fork: $0.fork))" })
    }

    /// Every format, forks of several sizes (empty, one byte, a few KB, past a piece), against the sources.
    @Test(arguments: [(0, 0), (1, 1), (700, 40), (3000, 0), (0, 500), ((1 << 20) + 777, 2500)])
    func matchesTheSources(sizes: (Int, Int)) throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for sample in Self.samples(dataCount: sizes.0, resourceCount: sizes.1) {
            // Nothing for uuencode to hold, and MacBinary I's detection needs a fork: not files.
            if sample.data.isEmpty, !sample.hasResource || (sample.resource.isEmpty && sample.name == "in.bin") { continue }
            let file = try #require(try? open(sample.bytes, named: sample.name, in: directory), "\(sample.name)")
            defer { file.close() }
            let reading = try Self.read(file, Self.everyFork)
            let data = Key(file: 0, fork: .data), resource = Key(file: 0, fork: .resource)
            #expect(reading.data[data] == sample.data, "\(sample.name): data")
            #expect(reading.data[resource] == sample.resource, "\(sample.name): resource")
            #expect(reading.pieceSizes[data]?.allSatisfy { $0 <= 1 << 20 && $0 > 0 } == true, "\(sample.name): piece sizes")
            if !sample.data.isEmpty {
                #expect(reading.checks[data] == (sample.checksummed ? "checked" : "noChecksum"), "\(sample.name): \(reading.checks[data] ?? "")")
            }
            if !sample.resource.isEmpty {
                #expect(reading.checks[resource] == (sample.checksummed ? "checked" : "noChecksum"), "\(sample.name)")
            } else if !sample.hasResource {
                #expect(reading.checks[resource] == "noContents", "\(sample.name)")
            }
            #expect(reading.events.first == "begin 0/data" && reading.events.last?.hasPrefix("end 0/resource") == true)
            // Without verification, the decoded and sliced forks are `disabled`.
            let unverified = try Self.read(file, Self.everyFork, verifies: false)
            #expect(unverified.data == reading.data, "\(sample.name): unverified bytes")
            for (key, check) in unverified.checks where !(key.fork == .resource ? sample.resource : sample.data).isEmpty {
                #expect(check == "disabled", "\(sample.name) \(key): \(check)")
            }
        }
    }

    /// An empty fork is `begin` then `end`, nothing between.
    @Test func emptyForksGiveNoPieces() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for sample in Self.samples(dataCount: 0, resourceCount: 0) where sample.hasResource && sample.name != "in.bin" {
            let file = try #require(try? open(sample.bytes, named: sample.name, in: directory), "\(sample.name)")
            defer { file.close() }
            let reading = try Self.read(file, Self.everyFork)
            #expect(reading.events.filter { $0.hasPrefix("piece") }.isEmpty, "\(sample.name)")
            #expect(reading.events.count == 4, "\(sample.name): \(reading.events)")
        }
    }

    /// A StuffIt split file reads as MacBinary does.
    @Test func splitFile() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let paths = try StuffItSplitTests.write(StuffItSplitTests.parts(pieces: [4000, 4000]), in: directory)
        let file = try MacEncodedFile(path: paths[1])
        defer { file.close() }
        let reading = try Self.read(file, Self.everyFork)
        #expect(reading.data[Key(file: 0, fork: .data)] == StuffItSplitTests.data)
        #expect(reading.data[Key(file: 0, fork: .resource)] == StuffItSplitTests.resource)
        let part = try Self.read(file, [(0, .data)], range: 5000..<5010)
        #expect(part.data[Key(file: 0, fork: .data)] == Array(StuffItSplitTests.data[5000..<5010]))
    }

    // MARK: Ranges

    /// The expected bytes and check of a range on a fork of `fork`'s size.
    static func expected(_ fork: [UInt8], range: Range<Int>, hasChecks: Bool, decodedWhole: Bool) -> (bytes: [UInt8], check: String) {
        let lower = min(range.lowerBound, fork.count), upper = min(range.upperBound, fork.count)
        let bytes = Array(fork[lower..<max(lower, upper)])
        if bytes.isEmpty, !fork.isEmpty { return ([], "partialRange") }
        let wholeEnd = range.upperBound >= fork.count || decodedWhole
        return (bytes, wholeEnd ? (hasChecks ? "checked" : "noChecksum") : "partialRange")
    }

    /// Ranges at every boundary on a small fork, in a mapped format and in a decoded one (and AppleSingle, Base64).
    @Test func rangesAtTheBoundaries() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let offsets = [0, 1, 2, 49, 50, 51, 98, 99, 100, 101, 150]
        for sample in Self.samples(dataCount: 100, resourceCount: 40) {
            let file = try open(sample.bytes, named: sample.name, in: directory)
            defer { file.close() }
            for lower in offsets {
                for upper in offsets where upper >= lower {
                    let range = lower..<upper
                    let reading = try Self.read(file, Self.everyFork, range: range)
                    for (fork, source) in [(MacFork.data, sample.data), (.resource, sample.resource)] {
                        if fork == .resource, !sample.hasResource { continue }
                        let key = Key(file: 0, fork: fork)
                        let (bytes, check) = Self.expected(source, range: range, hasChecks: sample.checksummed, decodedWhole: sample.checksummed)
                        #expect(reading.data[key] == bytes, "\(sample.name) \(fork) \(range)")
                        // uuencode's size is known only decoded: a range ending at the end is stopped like any other.
                        if sample.name.hasSuffix(".uu") {
                            #expect(["noChecksum", "partialRange"].contains(reading.checks[key]), "\(sample.name) \(range)")
                        } else {
                            #expect(reading.checks[key] == check, "\(sample.name) \(fork) \(range): \(reading.checks[key] ?? "")")
                        }
                    }
                }
            }
            // The data fork alone, then the resource fork alone (BinHex decodes past the data fork for it).
            let resourceOnly = try Self.read(file, [(0, .resource)], range: 3..<20)
            if sample.hasResource {
                #expect(resourceOnly.data[Key(file: 0, fork: .resource)] == Array(sample.resource[3..<20]), "\(sample.name)")
            }
        }
    }

    /// A range inside a fork larger than a piece stops the decoding: `partialRange`; a range to the end is checked.
    @Test func rangesInLargeForks() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let size = 3 << 20
        for sample in Self.samples(dataCount: size, resourceCount: 100) where sample.name != "in64.uu" {
            let file = try open(sample.bytes, named: sample.name, in: directory)
            defer { file.close() }
            let key = Key(file: 0, fork: .data)
            for range in [10..<20, (2 << 20) + 5..<(2 << 20) + 5000, (1 << 20) - 3..<(1 << 20) + 3, size - 10..<size, size - 10..<(size + 10)] {
                let reading = try Self.read(file, [(0, .data)], range: range)
                #expect(reading.data[key] == Array(sample.data[range.lowerBound..<min(range.upperBound, size)]), "\(sample.name) \(range)")
                // A BinHex fork's last piece is checked whole (decoding reached the fork's end with it): a range inside it too.
                let reachesEnd = range.upperBound >= size || (sample.checksummed && range.upperBound > size - (1 << 20))
                if !sample.name.hasSuffix(".uu") {
                    #expect(reading.checks[key] == (reachesEnd ? (sample.checksummed ? "checked" : "noChecksum") : "partialRange"), "\(sample.name) \(range)")
                }
            }
        }
    }

    /// A damaged BinHex data fork fails its CRC without hiding the resource fork.
    @Test func checksFailures() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = (0..<700).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) }
        file.resource = (0..<40).map { UInt8(truncatingIfNeeded: $0 &+ 3) }
        var bytes = file.binHex()
        // A character in the middle of the data fork's text, changed to another of the alphabet.
        let position = bytes.count / 2
        bytes[position] = bytes[position] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
        let opened = try open(bytes, in: directory)
        defer { opened.close() }
        let both = try Self.read(opened, Self.everyFork)
        #expect(both.checks[Key(file: 0, fork: .data)] == "failed")
        // The resource fork alone doesn't mind: it has its own CRC.
        let resource = try Self.read(opened, [(0, .resource)])
        #expect(resource.data[Key(file: 0, fork: .resource)] == file.resource || resource.checks[Key(file: 0, fork: .resource)] == "failed")
        // A fork that fits one decoded piece is checked whatever the range.
        let partial = try Self.read(opened, [(0, .data)], range: 0..<10)
        #expect(partial.checks[Key(file: 0, fork: .data)] == "failed")
    }

    // MARK: Bodies' answers

    /// A body's `.skipEntry` ends that fork only; `.stop` ends the read.
    @Test func skipAndStop() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        // More than a piece, so a skip after the first piece leaves bytes unread.
        for sample in Self.samples(dataCount: (1 << 20) + (1 << 19), resourceCount: 300) {
            let file = try open(sample.bytes, named: sample.name, in: directory)
            defer { file.close() }
            let data = Key(file: 0, fork: .data), resource = Key(file: 0, fork: .resource)
            let tag = sample.name

            var skipBegin = Answers()
            skipBegin.begin = { $0 == data ? .skipEntry : .continue }
            var reading = try Self.read(file, Self.everyFork, answers: skipBegin)
            #expect(reading.checks[data] == "skipped" && reading.pieceSizes[data]?.isEmpty == true, "\(tag): skip in begin")
            #expect(reading.data[resource] == sample.resource && !reading.stopped, "\(tag): the resource fork after a skipped data fork")

            var skipPiece = Answers()
            skipPiece.piece = { _, _ in .skipEntry }
            reading = try Self.read(file, Self.everyFork, answers: skipPiece)
            #expect(reading.checks[data] == "skipped" && reading.pieceSizes[data]?.count == 1, "\(tag): skip in a piece")
            if sample.hasResource {
                // Its one piece is skipped too, after it: the resource fork's own.
                #expect(reading.checks[resource] == "skipped" && reading.data[resource] == sample.resource, "\(tag): the resource fork's skip")
            }

            var skipEnd = Answers()
            skipEnd.end = { _, _ in .skipEntry }
            reading = try Self.read(file, Self.everyFork, answers: skipEnd)
            #expect(reading.data[data] == sample.data && reading.data[resource] == sample.resource && !reading.stopped, "\(tag): skip in an end")

            var stopBegin = Answers()
            stopBegin.begin = { _ in .stop }
            reading = try Self.read(file, Self.everyFork, answers: stopBegin)
            #expect(reading.stopped && reading.events == ["begin 0/data"], "\(tag): stop in begin: \(reading.events)")

            var stopPiece = Answers()
            stopPiece.piece = { _, _ in .stop }
            reading = try Self.read(file, Self.everyFork, answers: stopPiece)
            #expect(reading.stopped && reading.events == ["begin 0/data", "piece 0/data"], "\(tag): stop in a piece: \(reading.events)")

            var stopEnd = Answers()
            stopEnd.end = { _, _ in .stop }
            reading = try Self.read(file, Self.everyFork, answers: stopEnd)
            #expect(reading.stopped && reading.events.last?.hasPrefix("end 0/data") == true && reading.data[resource] == nil, "\(tag): stop in an end")
        }
    }

    // MARK: Order

    @Test func selectionIsReadInFileOrder() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for sample in Self.samples(dataCount: 300, resourceCount: 20) where sample.hasResource {
            let file = try open(sample.bytes, named: sample.name, in: directory)
            defer { file.close() }
            let reversed = try Self.read(file, [(0, .resource), (0, .data), (0, .resource)])
            #expect(reversed.events.filter { $0.hasPrefix("begin") } == ["begin 0/data", "begin 0/resource"], "\(sample.name)")
            #expect(reversed.data[Key(file: 0, fork: .data)] == sample.data && reversed.data[Key(file: 0, fork: .resource)] == sample.resource)
        }
    }

    /// Several `begin` lines (with text between them): files by index, a skipped file never decoded, damage in a file
    /// that isn't read doesn't matter.
    @Test func severalUUEncodedFiles() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var contents: [[UInt8]] = []
        var text: [UInt8] = Array("From: someone\n\n".utf8)
        for (index, base64) in [false, true, false].enumerated() {
            var file = MacFile()
            file.name = Array("file\(index).txt".utf8)
            file.data = RoundTrip.contents(100 + 400 * index, kind: index, seed: UInt64(index))
            contents.append(file.data)
            text += base64 ? file.base64() : file.uuencoded()
            text += Array("\nsome text between\n".utf8)
        }
        let file = try open(text, named: "multi.uu", in: directory)
        defer { file.close() }
        #expect(file.files.count == 3)
        let reading = try Self.read(file, [(2, .data), (0, .data), (1, .data), (0, .data)])
        #expect(reading.events.filter { $0.hasPrefix("begin") } == ["begin 0/data", "begin 1/data", "begin 2/data"])
        for index in 0..<3 {
            #expect(reading.data[Key(file: index, fork: .data)] == contents[index], "file \(index)")
        }
        let range = try Self.read(file, [(1, .data)], range: 10..<30)
        #expect(range.data[Key(file: 1, fork: .data)] == Array(contents[1][10..<30]))
        // The resource fork of a uuencoded file isn't there.
        let resource = try Self.read(file, [(1, .resource)])
        #expect(resource.events == ["begin 1/resource", "end 1/resource noContents"])
    }

    // MARK: Damage

    /// Cut and changed inputs: a MacEncodingError or bytes, never a trap.
    @Test func damagedInputs() throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for sample in Self.samples(dataCount: 900, resourceCount: 60) {
            var tried = 0
            for cut in stride(from: 0, to: sample.bytes.count, by: 11) {
                tried += 1
                let bytes = Array(sample.bytes[..<cut])
                do {
                    let file = try open(bytes, named: "cut-\(tried)-\(sample.name)", in: directory)
                    defer { file.close() }
                    _ = try Self.read(file, Self.everyFork)
                    _ = try Self.read(file, Self.everyFork, range: 100..<400)
                } catch {
                    // Refused: what damage should do.
                }
            }
            var generator = SplitMix64(seed: 9)
            for attempt in 0..<40 {
                var bytes = sample.bytes
                bytes[Int(generator.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: generator.next())
                do {
                    let file = try open(bytes, named: "flip-\(attempt)-\(sample.name)", in: directory)
                    defer { file.close() }
                    _ = try Self.read(file, Self.everyFork)
                    _ = try Self.read(file, [(0, .resource)], range: 5..<30)
                } catch {
                    // Refused, or a check that failed.
                }
            }
        }
    }

    /// A cancelled task's read throws `.cancelled` before anything is given.
    @Test func cancellation() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        let sample = try #require(Self.samples(dataCount: 300, resourceCount: 20).first { $0.name == "in.hqx" })
        let file = try open(sample.bytes, named: sample.name, in: directory)
        defer { file.close() }
        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(MacEncodingError) {
                _ = try Self.read(file, Self.everyFork)
                return "read"
            } catch {
                return error == .cancelled ? "cancelled" : "\(error)"
            }
        }.value
        #expect(outcome == "cancelled")
        file.close()
        #expect(throws: MacEncodingError.self) { _ = try Self.read(file, Self.everyFork) }
    }
}
