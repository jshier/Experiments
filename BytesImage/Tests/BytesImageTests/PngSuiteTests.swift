//
//  PngSuiteTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesTestSupport
import Foundation
import Testing

/// Willem van Schaik's PngSuite against libpng, whose pixels' checksums `Tools/test-data`'s generator records.
struct PngSuiteTests {
    /// What's wrong with the files that are broken on purpose.
    private static let broken: [String: BytesError] = [
        // Signatures as bad transfers leave them.
        "xs1n0g01.png": .invalidValue, "xs2n0g01.png": .invalidValue, "xs4n0g01.png": .invalidValue, "xs7n0g01.png": .invalidValue,
        "xcrn0g04.png": .invalidValue, "xlfn0g04.png": .invalidValue,
        // Color types 1 and 9, depths 0, 3, and 99.
        "xc1n0g08.png": .invalidValue, "xc9n2c08.png": .invalidValue,
        "xd0n2c08.png": .invalidValue, "xd3n2c08.png": .invalidValue, "xd9n2c08.png": .invalidValue,
        // No image data; wrong checksums of the data and the header.
        "xdtn0g01.png": .invalidValue, "xcsn0g01.png": .checksumMismatch, "xhdn0g08.png": .checksumMismatch,
    ]

    @Test func sameAsLibpng() throws {
        let table = try String(contentsOf: TestData.file(set: "png-suite", name: "pixels.tsv"), encoding: .utf8)
        var decoder = PNGDecoder()
        var count = 0
        for line in table.split(separator: "\n") {
            let fields = line.split(separator: "\t").map(String.init)
            let file = try [UInt8](Data(contentsOf: TestData.file(set: "png-suite", name: fields[0])))
            count += 1
            if let error = Self.broken[fields[0]] {
                #expect(fields[3] == "error")
                #expect(throws: error, "\(fields[0])") { _ = try decoded(file, as: .native, with: &decoder) }
                continue
            }
            var (native, info) = try decoded(file, as: .native, with: &decoder)
            // The bits after a row's last pixel mean nothing.
            let row = info.rowByteCount(as: .native)
            let used = info.width * info.bitsPerPixel % 8
            if used > 0 {
                for y in 1...info.height { native[y * row - 1] &= UInt8(truncatingIfNeeded: 0xFF00 >> used) }
            }
            #expect([info.width, info.height] == [Int(fields[1]), Int(fields[2])])
            #expect(CRC32.checksum(native.span.bytes) == UInt32(fields[3], radix: 16), "\(fields[0])")
            let rgba = try decoded(file, as: .rgba8, with: &decoder).pixels
            #expect(CRC32.checksum(rgba.span.bytes) == UInt32(fields[4], radix: 16), "\(fields[0]) as RGBA")
        }
        #expect(count == 176)
    }
}
