import BytesTestSupport
import Foundation
import Testing
import Workloads

/// A test file: from the package's Data/, or from the repository's TestData/ (swift-binary-parsing's samples and
/// swift-help.lz4, made by `Tools/test-data fetch swift-binary-parsing swift-help-lz4`).
func dataFile(_ name: String) throws -> [UInt8] {
    let local = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Data/\(name)")
    for url in [local] + ["swift-binary-parsing", "swift-help-lz4"].map({ TestData.directory(set: $0).appending(path: name) }) {
        if let data = try? Data(contentsOf: url) { return Array(data) }
    }
    throw MissingTestFile(name: name)
}

struct MissingTestFile: Error, CustomStringConvertible {
    let name: String
    var description: String { "\(name) is missing: run Tools/test-data fetch swift-binary-parsing swift-help-lz4" }
}

/// Every variant of a workload produces the same result, so the benchmarks compare equal work.
@Suite struct EquivalenceTests {
    @Test func centralDirectory() throws {
        let directory = makeCentralDirectory(count: 2_000)
        let span = directory.span.bytes
        let expected = try CentralDirectory.parseWithBytes(span)
        #expect(try CentralDirectory.parseWithBytesRecords(span) == expected)
        #expect(try CentralDirectory.parseWithParserSpan(span) == expected)
        #expect(try CentralDirectory.parseWithParserSpanRecords(span) == expected)
        #expect(try CentralDirectory.parseWithParserSpanPrechecked(span) == expected)
    }

    /// The checked-once parser still rejects a cut-short header, a bad signature, and an extra field past its block.
    @Test func centralDirectoryPrecheckedRejects() throws {
        let entry = makeCentralDirectory(count: 1)
        var badSignature = entry
        badSignature[0] = 0
        var longField = entry
        longField[entry.count - 7] = 6 // The timestamp field's size, past the 9-byte extra block.
        for bad in [Array(entry.prefix(45)), Array(entry.dropLast()), badSignature, longField] {
            #expect(throws: (any Error).self) { _ = try CentralDirectory.parseWithParserSpanPrechecked(bad.span.bytes) }
            #expect(throws: (any Error).self) { _ = try CentralDirectory.parseWithBytes(bad.span.bytes) }
        }
    }

    @Test func mqttPublish() throws {
        let stream = makeMQTTPublishStream(packetCount: 1_000)
        let span = stream.span.bytes
        let expected = try MQTTPublish.parseWithBytes(span)
        #expect(expected != 0)
        #expect(try MQTTPublish.parseWithParserSpan(span) == expected)
    }

    /// Both reject QoS 3, another packet type, and a packet cut short.
    @Test(arguments: [[0x36, 0x03, 0x00, 0x01, 0x61], [0x20, 0x03, 0x00, 0x01, 0x61], [0x30, 0x05, 0x00, 0x01, 0x61]] as [[UInt8]])
    func mqttPublishRejects(packet: [UInt8]) throws {
        #expect(throws: (any Error).self) { _ = try MQTTPublish.parseWithBytes(packet.span.bytes) }
        #expect(throws: (any Error).self) { _ = try MQTTPublish.parseWithParserSpan(packet.span.bytes) }
    }

    @Test func integers() throws {
        let data = (0..<(3 * 4 * 1_000)).map { UInt8(truncatingIfNeeded: $0 &* 37) }
        let span = data.span.bytes
        let sum32 = try Integers.sum32Bytes(span)
        #expect(Integers.sum32BytesForEach(span) == sum32)
        #expect(try Integers.sum32ParserSpan(span) == sum32)
        let array32 = Integers.array32BytesForEach(span)
        #expect(array32.count == 3_000)
        #expect(array32.reduce(0) { $0 &+ UInt64($1) } == sum32)
        #expect(try Integers.array32ParserSpan(span) == array32)
        #expect(try Integers.array32Bytes(span) == array32)
        let sum24 = try Integers.sum24Bytes(span)
        #expect(Integers.sum24BytesForEach(span) == sum24)
        #expect(try Integers.sum24ParserSpan(span) == sum24)
    }

    @Test(arguments: ["tricolor.qoi", "antelope.qoi"])
    func qoi(file: String) throws {
        let data = try dataFile(file)
        let expected = try ExampleQOI(parsing: data).decodedImage
        #expect(expected.pixels.count == expected.width * expected.height * expected.channels)
        #expect(try QOI.decodeWithBytes(data.span.bytes) == expected)
        #expect(try QOI.decodeWithBytesPixelRuns(data.span.bytes) == expected)
        #expect(try QOI.decodeWithParserSpan(data.span.bytes) == expected)
    }

    @Test func lz4MatchesOriginal() throws {
        let original = try dataFile("tricolor.qoi")
        let compressed = try dataFile("tricolor.qoi.lz4")
        #expect(try [UInt8](ExampleLZ4(parsing: compressed).data) == original)
        #expect(try LZ4.decodeWithBytes(compressed.span.bytes) == original)
        #expect(try LZ4.decodeWithBytesExactLiterals(compressed.span.bytes) == original)
        #expect(try LZ4.decodeWithParserSpan(compressed.span.bytes) == original)
    }

    @Test func lz4Large() throws {
        let compressed = try dataFile("swift-help.lz4")
        let expected = try [UInt8](ExampleLZ4(parsing: compressed).data)
        #expect(expected.count == 10_640_904)
        #expect(try LZ4.decodeWithBytes(compressed.span.bytes) == expected)
        #expect(try LZ4.decodeWithBytesExactLiterals(compressed.span.bytes) == expected)
        #expect(try LZ4.decodeWithParserSpan(compressed.span.bytes) == expected)
    }
}
