import BytesTesting
import BytesTestSupport
import Disk
import DiskTesting
import DiskTestSupport
import Foundation
import NativeMacEncodings
import NativeMacEncodingsTestSupport
import System
import Testing

/// Damaged and hostile inputs: every cut, wrong CRCs, sizes no input can hold, names that would leave the destination.
enum Hostile {
    /// A sample of each format, with a resource fork where it has one.
    static func samples() -> [(name: String, bytes: [UInt8], data: [UInt8])] {
        var file = MacFile()
        file.name = Array("Sample".utf8)
        file.data = RoundTrip.contents(700, kind: 1, seed: 1) + Array("tail".utf8)
        file.resource = Array(repeating: 7, count: 40)
        var plain = file
        plain.resource = []
        return [
            ("in.bin", file.macBinary(version: 1), file.data), ("in2.bin", file.macBinary(version: 2), file.data),
            ("in3.bin", file.macBinary(version: 3), file.data), ("in.hqx", file.binHex(), file.data),
            ("in.uu", plain.uuencoded(), file.data), ("in64.uu", plain.base64(), file.data), ("in.as", file.appleSingle(), file.data),
        ]
    }

    /// Opens and extracts `bytes`: it must fail with this module's error, or extract exactly `data` (a cut that removes
    /// nothing the file needs, such as BinHex's closing colon or MacBinary's last padding).
    static func checkCut(_ bytes: [UInt8], data: [UInt8], name: String, in directory: TemporaryDirectory, label: String) async {
        do {
            let file = try open(bytes, named: name, in: directory)
            defer { file.close() }
            let extracted = try await extract(file, in: directory, out: label)
            #expect(extracted.items["Sample"]?.contents == data, "\(label): extracted something else")
        } catch is MacEncodingError {
            // Refused: what a cut should do.
        } catch {
            Issue.record("\(label): \(error)")
        }
    }
}

@Suite(.diskLifetimes) struct HostileTests {
    /// Every 17th cut of every format (every cut in the bulk set).
    @Test func cuts() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for sample in Hostile.samples() {
            for cut in stride(from: 0, to: sample.bytes.count, by: 17) {
                await Hostile.checkCut(Array(sample.bytes[..<cut]), data: sample.data, name: sample.name, in: directory, label: "\(sample.name)-\(cut)")
            }
        }
    }

    /// BinHex's three CRCs and MacBinary II's: one changed byte in each part fails its check.
    @Test func wrongChecksums() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.name = Array("Sample".utf8)
        file.data = Array("The data fork.".utf8)
        // Large, its damage at its end: decoding it takes long enough for a data fork queued early to be written (a
        // job queued just before a failure is skipped, which hides the early queueing).
        file.resource = RoundTrip.contents(256 << 10, kind: 0, seed: 12)
        for part in ["header", "data fork", "resource fork"] {
            // A byte of the part changed, the CRCs the original's.
            var damaged = file
            switch part {
            case "header": damaged.type = Array("TEXU".utf8)
            case "data fork": damaged.data[3] ^= 1
            default: damaged.resource[damaged.resource.count - 3] ^= 1
            }
            let bytes = Self.withCRCs(of: file, in: damaged)
            let opened: MacEncodedFile
            do {
                opened = try open(bytes, named: "\(part).hqx", in: directory)
            } catch {
                #expect(part == "header", "\(part): \(error)")
                #expect(error as? MacEncodingError == .checksumMismatch("BinHex header", expected: MacFile.crc16(Self.header(of: file)), actual: MacFile.crc16(Self.header(of: damaged))))
                continue
            }
            defer { opened.close() }
            let failure = await #expect(throws: MacEncodingError.self) { _ = try await extract(opened, in: directory, out: part) }
            guard case let .checksumMismatch(what, _, _)? = failure else { Issue.record("\(part): \(String(describing: failure))"); continue }
            #expect(what == "BinHex \(part)")
            // Nothing is left: BinHex files are queued only once both forks check.
            #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path(part).path(percentEncoded: false))) == [])
        }
        // MacBinary II with a wrong CRC is no MacBinary (version I's checks fail on its version bytes).
        var macBinary = file.macBinary(version: 2)
        macBinary[125] ^= 1
        #expect(throws: MacEncodingError.notRecognized) { _ = try open(macBinary, named: "crc.bin", in: directory) }
    }

    /// `damaged`'s BinHex stream with `file`'s three CRCs.
    static func withCRCs(of file: MacFile, in damaged: MacFile) -> [UInt8] {
        func withCRC(_ bytes: [UInt8], of original: [UInt8]) -> [UInt8] {
            let crc = MacFile.crc16(original)
            return bytes + [UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)]
        }
        let stream = withCRC(header(of: damaged), of: header(of: file)) + withCRC(damaged.data, of: file.data) + withCRC(damaged.resource, of: file.resource)
        let text = [0x3A] + MacFile.sixBit(MacFile.runLengthEncoded(stream), alphabet: MacFile.binHexAlphabet) + [0x3A]
        return Array("(This file must be converted with BinHex 4.0)\n".utf8) + text + [0x0A]
    }

    static func header(of file: MacFile) -> [UInt8] {
        var header: [UInt8] = [UInt8(file.name.count)] + file.name + [0] + file.type + file.creator + [UInt8(file.flags >> 8), UInt8(truncatingIfNeeded: file.flags)]
        for value in [UInt32(file.data.count), UInt32(file.resource.count)] {
            header += [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        return header
    }

    /// Sizes no input can hold: refused when opened or extracted, before anything that size is allocated.
    @Test func absurdSizes() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = Array("small".utf8)
        // MacBinary II claiming 2 GiB less a byte of data: not in the file.
        var macBinary = file.macBinary(version: 2)
        macBinary.replaceSubrange(83..<87, with: [0x7F, 0xFF, 0xFF, 0xFF])
        let crc = MacFile.crc16(macBinary[0..<124])
        macBinary[124] = UInt8(crc >> 8)
        macBinary[125] = UInt8(truncatingIfNeeded: crc)
        #expect(throws: MacEncodingError.truncated("MacBinary data fork")) { _ = try open(macBinary, named: "big.bin", in: directory) }
        // BinHex claiming 4 GiB forks in a few characters: refused at its header.
        var big = file
        big.data = []
        let hqx = Self.withHeader(of: big, dataLength: 0xFFFF_FFFF, resourceLength: 0xFFFF_FFFF)
        #expect(throws: MacEncodingError.truncated("BinHex data (the forks it claims can't fit in what's left)")) {
            _ = try open(hqx, named: "big.hqx", in: directory)
        }
        // A resource fork over the limit, in every format that has one.
        file.resource = Array(repeating: 1, count: 5000)
        var options = MacEncodingOptions()
        options.maximumResourceForkSize = 4096
        let forks: [(String, [UInt8])] = [
            ("fork.hqx", file.binHex()), ("fork.bin", file.macBinary(version: 1)), ("fork2.bin", file.macBinary(version: 2)),
            ("fork3.bin", file.macBinary(version: 3)), ("fork.as", file.appleSingle()),
        ]
        for (name, bytes) in forks {
            let opened = try open(bytes, named: name, in: directory)
            defer { opened.close() }
            await #expect(throws: MacEncodingError.tooLarge("resource fork", limit: 4096), "\(name)") {
                _ = try await extract(opened, in: directory, out: "\(name)-out", options: options)
            }
            // Nothing was written.
            #expect((try? FileManager.default.contentsOfDirectory(atPath: directory.path("\(name)-out").path(percentEncoded: false))) ?? [] == [], "\(name)")
        }
        // AppleSingle's entry reaching past the file.
        var single = file.appleSingle()
        single.replaceSubrange(34..<38, with: [0x7F, 0xFF, 0xFF, 0xFF]) // the first entry's length
        #expect(throws: MacEncodingError.self) { _ = try open(single, named: "big.as", in: directory) }
    }

    /// A BinHex file whose header claims these lengths (its CRC right), with no forks after it.
    static func withHeader(of file: MacFile, dataLength: UInt32, resourceLength: UInt32) -> [UInt8] {
        var header: [UInt8] = [UInt8(file.name.count)] + file.name + [0] + file.type + file.creator + [0, 0]
        for value in [dataLength, resourceLength] {
            header += [UInt8(value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
        }
        let crc = MacFile.crc16(header)
        let stream = header + [UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)]
        return Array("(This file must be converted with BinHex 4.0)\n:".utf8) + MacFile.sixBit(stream, alphabet: MacFile.binHexAlphabet) + Array(":\n".utf8)
    }

    /// Names that would leave the destination or aren't one component: as Apple's tools write them (`/` as `:`, cut at a
    /// NUL), or (`.`, `..`, empty) the input's name less its extension, where Apple's tools fail.
    @Test(arguments: [
        ("..", "input"), (".", "input"), ("a\u{0}b", "a"), ("/", ":"), ("../x", "..:x"), ("a:b", "a:b"), ("\u{0}", "input"), (".hidden", ".hidden"),
    ])
    func macNames(stored: String, written: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.name = Array(stored.utf8)
        file.data = Array("x".utf8)
        for (index, bytes) in [file.macBinary(version: 3), file.binHex(), file.appleSingle()].enumerated() {
            let opened = try open(bytes, named: "input.\(["bin", "hqx", "as"][index])", in: directory)
            defer { opened.close() }
            #expect(opened.files.first?.name == written, "\(stored) in \(opened.format)")
            let extracted = try await extract(opened, in: directory, out: "out-\(index)")
            #expect(extracted.items.keys.sorted() == [written], "\(stored) in \(opened.format)")
        }
    }

    /// uuencode's names: their last component, cut at a NUL; none usable, the input's.
    @Test(arguments: [
        ("../../etc/passwd", "passwd"), ("/tmp/a", "a"), ("a/b/", "b"), ("/", "input"), ("..", "input"), ("Read Me.txt", "Read Me.txt"),
        ("caf\u{E9}", "caf\u{E9}"),
    ])
    func uuNames(stored: String, written: String) async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.name = Array(stored.utf8)
        file.data = Array("x".utf8)
        let opened = try open(file.uuencoded(), named: "input.uu", in: directory)
        defer { opened.close() }
        let extracted = try await extract(opened, in: directory)
        #expect(extracted.summary.names == [written])
        #expect(extracted.items[written]?.contents == file.data)
        #expect(extracted.items.count == 1)
    }

    /// Characters outside the alphabets, lines shorter than they say, and ends missing.
    @Test func malformedText() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = RoundTrip.contents(500, kind: 2, seed: 4)
        let cases: [(String, [UInt8])] = [
            // A lowercase letter in a uuencoded line.
            ("bad.uu", Array(String(decoding: file.uuencoded(), as: UTF8.self).replacingOccurrences(of: "\nM", with: "\nMa").utf8)),
            // A line shorter than its length character says.
            ("short.uu", Array("begin 644 x\nM86)C\n`\nend\n".utf8)),
            // No end line.
            ("noend.uu", Array("begin 644 x\n#86)C\n".utf8)),
            // No ==== line.
            ("noend64.uu", Array("begin-base64 644 x\nYWJj\n".utf8)),
            // A character outside BinHex's alphabet ("7" is one of its gaps).
            ("bad.hqx", Array(String(decoding: file.binHex(), as: UTF8.self).replacingOccurrences(of: "\n:", with: "\n:7").utf8)),
            // A `-` in Base64.
            ("bad64.uu", Array("begin-base64 644 x\nYW-j\n====\n".utf8)),
        ]
        for (name, bytes) in cases {
            do {
                let opened = try open(bytes, named: name, in: directory)
                defer { opened.close() }
                await #expect(throws: MacEncodingError.self, "\(name)") { _ = try await extract(opened, in: directory, out: "out-\(name)") }
            } catch {
                #expect(error is MacEncodingError, "\(name): \(error)")
            }
        }
    }

    /// Existing items: refused by default, replaced when asked.
    @Test func existingItems() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = Array("first".utf8)
        let opened = try open(file.binHex(), named: "in.hqx", in: directory)
        defer { opened.close() }
        _ = try await extract(opened, in: directory)
        let refused = await #expect(throws: MacEncodingError.self) { _ = try await extract(opened, in: directory) }
        guard case .disk(.exists)? = refused else { Issue.record("\(String(describing: refused))"); return }
        var options = MacEncodingOptions()
        options.existingItems = .replace
        let replaced = try await extract(opened, in: directory, options: options)
        #expect(replaced.items["Sample"]?.contents == file.data)
    }

    /// A closed file's operations throw ``MacEncodingError/closed``.
    @Test func closed() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        var file = MacFile()
        file.data = Array("x".utf8)
        let opened = try open(file.binHex(), named: "in.hqx", in: directory)
        opened.close()
        await #expect(throws: MacEncodingError.closed) { _ = try await opened.verify() }
        opened.close()
    }
}

@Suite(.bulk, .diskLifetimes) struct HostileBulkTests {
    /// Every cut of every format.
    @Test func everyCut() async throws {
        let directory = try TemporaryDirectory(prefix: "NativeMacEncodingsTests")
        defer { directory.remove() }
        for sample in Hostile.samples() {
            for cut in 0..<sample.bytes.count {
                await Hostile.checkCut(Array(sample.bytes[..<cut]), data: sample.data, name: sample.name, in: directory, label: "\(sample.name)-\(cut)")
            }
        }
    }
}
