//
//  HostileProfileTests.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

import Bytes
import BytesImage
import BytesImageTestSupport
import BytesTesting
import BytesTestSupport
import Foundation
import Testing

/// Profiles that are wrong: refused or used, but never read beyond their end, waited for, or a crash.
struct HostileProfileTests {
    private static let columns = [[0.4361, 0.2225, 0.0139], [0.3851, 0.7169, 0.0971], [0.1431, 0.0606, 0.7139]]
    private static func lookup(_ tag: [UInt8], _ connection: String) -> [UInt8] {
        var profile = TestProfile()
        (profile.connection, profile.tags) = (connection, [("A2B0", tag)])
        return profile.bytes
    }

    private static func identity(_ red: Double, _ green: Double, _ blue: Double) -> [Double] { [red, green, blue] }
    /// One of each kind, small.
    static let profiles: [[UInt8]] = [
        TestProfile.matrix(columns, [TestProfile.curve([0, 3000, 20000, 65535]), TestProfile.curve([563]), TestProfile.parametric(4, [2.2, 0.9, 0.1, 0.2, 0.05, 0, 0.0043])]).bytes,
        lookup(TestProfile.table(isWide: false, points: 3, input: (0..<256).map { Double($0) / 255 }, output: (0..<256).map { Double($0) / 255 }, color: identity), "Lab "),
        lookup(TestProfile.table(isWide: true, points: 3, input: [0, 0.2, 1], output: [0, 1], color: identity), "XYZ "),
        lookup(TestProfile.stages(first: TestProfile.curve([300]), points: 3, color: identity, middle: TestProfile.parametric(3, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045]),
                                  matrix: [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0], last: TestProfile.curve([0, 65535])), "Lab "),
    ]

    private static let picture = TestImage(width: 32, height: 1, colorType: 2, depth: 8, samples: (0..<96).map { UInt16($0 * 37 % 256) })

    /// Reads a profile, and converts with it if it can be read.
    @discardableResult
    private static func use(_ profile: [UInt8], _ decoder: inout PNGDecoder, format: PixelFormat = .rgba8) -> Bool {
        do {
            _ = try ICCProfile(profile.span.bytes)
        } catch {
            return false
        }
        let file = picture.file(level: 0).inserting(("iCCP", TestImage.profileChunk(profile)))
        do throws(BytesError) {
            _ = try converted(file, as: format, in: .sRGB, with: &decoder)
        } catch {
            #expect(error == .unsupported)
        }
        return true
    }

    @Test(arguments: profiles.indices)
    func cutAnywhere(index: Int) {
        let profile = Self.profiles[index]
        var decoder = PNGDecoder()
        #expect(Self.use(profile, &decoder))
        for count in stride(from: 0, to: profile.count, by: profile.count > 1500 ? 7 : 1) {
            #expect(throws: BytesError.self, "\(count) of \(profile.count) bytes") {
                let cut = Array(profile.prefix(count))
                _ = try ICCProfile(cut.span.bytes)
            }
            // With a size that says so.
            var short = Array(profile.prefix(count))
            if count >= 4 { short.replaceSubrange(0..<4, with: TestProfile.big(count, 4)) }
            _ = try? ICCProfile(short.span.bytes)
        }
    }

    /// Each word of the header, the directory, and the tags' numbers another, and what can still be read used.
    fileprivate static func changeWords(_ index: Int, by step: Int, _ values: [Int]) {
        let profile = profiles[index]
        var decoder = PNGDecoder(verifiesChecksums: false)
        var used = 0
        for at in stride(from: 0, to: min(profile.count - 4, 1200), by: step) {
            for value in values + [profile.count, profile.count - 1] {
                var other = profile
                other.replaceSubrange(at..<(at + 4), with: TestProfile.big(value, 4))
                if use(other, &decoder, format: at % 8 == 0 ? .rgba8 : .rgba16Float) { used += 1 }
            }
        }
        #expect(used > 20)
    }

    @Test(arguments: profiles.indices)
    func wordsChanged(index: Int) { Self.changeWords(index, by: 12, [0, 0x7FFF_FFFF, 0xFFFF_FFFF]) }

    /// Bytes at random, several at once, with a seed that says which.
    fileprivate static func changeBytes(_ seeds: Range<Int>) {
        var decoder = PNGDecoder(verifiesChecksums: false)
        for seed in seeds {
            var generator = SplitMix64(seed: UInt64(seed))
            var profile = profiles[seed % profiles.count]
            for _ in 0..<Int.random(in: 1...6, using: &generator) { profile[Int.random(in: 128..<profile.count, using: &generator)] = .random(in: 0...255, using: &generator) }
            use(profile, &decoder, format: seed % 3 == 0 ? .rgba16 : .premultipliedRGBA8)
        }
    }

    @Test func bytesChanged() { Self.changeBytes(0..<150) }

    /// Matrices without an inverse, of huge numbers, of negative ones; curves with impossible powers; tables of one point or of none.
    @Test func numbers() throws {
        var decoder = PNGDecoder()
        let plain = TestProfile.curve([])
        for (columns, curve) in [
            ([[0, 0, 0], [0, 0, 0], [0, 0, 0]], plain), ([[0.3, 0.3, 0.3], [0.3, 0.3, 0.3], [0.3, 0.3, 0.3]], plain), ([[32767, 32767, 32767], [-32768, 1, 1], [1, 1, 32767]], plain),
            ([[-0.4, -0.2, 0], [-0.4, -0.7, -0.1], [-0.1, -0.1, -0.7]], plain), ([[40, 20, 1], [30, 70, 9], [14, 6, 71]], plain), (Self.columns, TestProfile.parametric(0, [-2])),
            (Self.columns, TestProfile.parametric(0, [0])), (Self.columns, TestProfile.parametric(0, [32767])), (Self.columns, TestProfile.parametric(3, [2.4, 0, 0, 0, 0])),
            (Self.columns, TestProfile.parametric(1, [2.4, 0, 1])), (Self.columns, TestProfile.parametric(4, [0.001, -32768, 32767, -5, 0.5, 32767, -32768])), (Self.columns, TestProfile.curve([0])),
            (Self.columns, TestProfile.curve([1])), (Self.columns, TestProfile.curve([65535, 0])), (Self.columns, TestProfile.parametric(5, [1, 1, 1, 1, 1, 1, 1])),
        ] as [([[Double]], [UInt8])] {
            let profile = TestProfile.matrix(columns, [curve]).bytes
            for format in [PixelFormat.rgba8, .rgba16, .rgba16Float] { Self.use(profile, &decoder, format: format) }
            // As a target too.
            guard let space = try? ColorSpace(ICCProfile(profile.span.bytes)) else { continue }
            for format in [PixelFormat.rgba8, .rgba16, .rgba16Float] {
                for (colorType, depth) in [(2, 8), (6, 16)] {
                    let file = TestImage(width: 2, height: 1, colorType: colorType, depth: depth, samples: (0..<8).prefix(colorType == 2 ? 6 : 8).map { UInt16($0 * 31) }).file()
                    do throws(BytesError) {
                        _ = try converted(file, as: format, in: space, with: &decoder)
                    } catch {
                        #expect(error == .unsupported || error == .invalidValue)
                    }
                }
            }
        }
        for points in [0, 1] {
            var tag = TestProfile.table(isWide: true, points: 2, input: [0, 1], output: [0, 1], color: Self.identity)
            tag[10] = UInt8(points)
            let profile = Self.lookup(tag, "XYZ ")
            #expect(throws: BytesError.self) { _ = try ICCProfile(profile.span.bytes) }
        }
        // 255 points a channel are 99 MB that aren't there.
        var tag = TestProfile.table(isWide: true, points: 2, input: [0, 1], output: [0, 1], color: Self.identity)
        tag[10] = 255
        let huge = Self.lookup(tag, "XYZ ")
        #expect(throws: BytesError.self) { _ = try ICCProfile(huge.span.bytes) }
    }

    /// The same table under another name is asked for first.
    @Test func whichTable() throws {
        var profile = TestProfile.matrix(Self.columns, [TestProfile.curve([563])])
        func tag(_ power: Double) -> [UInt8] { TestProfile.table(isWide: true, points: 5, input: [0, 1], output: [0, 0.5], color: { [pow($0, power), pow($1, power), pow($2, power)] }) }
        var decoder = PNGDecoder()
        func pixels() throws -> [UInt8] { try converted(Self.picture.file().inserting(("iCCP", TestImage.profileChunk(profile.bytes))), as: .rgba8, in: .sRGB, with: &decoder).pixels }
        let byMatrix = try pixels()
        profile.tags.append(("A2B0", tag(1)))
        let perceptual = try pixels()
        #expect(perceptual != byMatrix)
        profile.tags.append(("A2B1", tag(2)))
        let relative = try pixels()
        #expect(relative != perceptual)
        profile.tags.removeAll { $0.name == "A2B0" }
        #expect(try pixels() == relative)
    }

    /// Spaces that aren't converted to, and profiles of other things than RGB and gray.
    @Test func whatIsUnsupported() throws {
        let tableBytes = Self.profiles[2]
        let table = try ColorSpace(ICCProfile(tableBytes.span.bytes))
        var decoder = PNGDecoder()
        #expect(throws: BytesError.unsupported) { _ = try converted(Self.picture.file(), as: .rgba8, in: table, with: &decoder) }
        #expect(try ICCProfile(table).bytes == tableBytes, "A profile is its own")
        var gray = TestProfile()
        (gray.space, gray.tags) = ("GRAY", [("kTRC", TestProfile.curve([461]))])
        let grayBytes = gray.bytes
        let grays = try ColorSpace(ICCProfile(grayBytes.span.bytes))
        #expect(grays.isGray)
        #expect(throws: BytesError.unsupported) { _ = try converted(Self.picture.file(), as: .rgba8, in: grays, with: &decoder) }
        for space in ["CMYK", "Lab ", "YCbr"] {
            gray.space = space
            let other = gray.bytes
            #expect(throws: BytesError.unsupported) { _ = try ICCProfile(other.span.bytes) }
        }
        #expect(throws: BytesError.self) { _ = try ColorSpace(primaries: .sRGB, transfer: .table([1])) }
    }
}

@Suite(.bulk)
struct HostileProfileBulkTests {
    @Test(arguments: HostileProfileTests.profiles.indices)
    func everyWord(index: Int) {
        HostileProfileTests.changeWords(index, by: 2, [0, 1, 2, 0xFF, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0xFFFF_FFFC, 0x0001_0000])
    }

    @Test(arguments: 0..<16)
    func manyBytes(part: Int) { HostileProfileTests.changeBytes((1000 + part * 4000)..<(5000 + part * 4000)) }
}
