//
//  ProfileWriter.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

/// An ICC profile put together tag by tag, right or wrong, sharing no code with the reader.
public struct TestProfile: Sendable {
    public var major: UInt8 = 4
    public var kind = "mntr"
    public var space = "RGB "
    public var connection = "XYZ "
    public var tags: [(name: String, contents: [UInt8])] = []

    public init() {}

    public static func big(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
    public static func fixed(_ value: Double) -> [UInt8] { big(Int((value * 65536).rounded()), 4) }

    public static func xyz(_ x: Double, _ y: Double, _ z: Double) -> [UInt8] { Array("XYZ ".utf8) + big(0, 4) + fixed(x) + fixed(y) + fixed(z) }
    /// `curv`: none is light itself, one a power times 256, more a table.
    public static func curve(_ entries: [UInt16]) -> [UInt8] { Array("curv".utf8) + big(0, 4) + big(entries.count, 4) + entries.flatMap { big(Int($0), 2) } }
    public static func parametric(_ kind: Int, _ numbers: [Double]) -> [UInt8] { Array("para".utf8) + big(0, 4) + big(kind, 2) + big(0, 2) + numbers.flatMap(fixed) }

    /// `mft1` or `mft2`: tables for each input, a table of colors, and tables for each output, of numbers from 0 to 1.
    public static func table(isWide: Bool, points: Int, input: [Double], output: [Double], color: (Double, Double, Double) -> [Double]) -> [UInt8] {
        let size = isWide ? 2 : 1
        func number(_ value: Double) -> [UInt8] { big(Int((min(max(value, 0), 1) * (isWide ? 65535 : 255)).rounded()), size) }
        var bytes = Array((isWide ? "mft2" : "mft1").utf8) + big(0, 4) + [3, 3, UInt8(points), 0]
        for index in 0..<9 { bytes += fixed(index % 4 == 0 ? 1 : 0) }
        if isWide { bytes += big(input.count, 2) + big(output.count, 2) }
        for _ in 0..<3 { bytes += input.flatMap(number) }
        bytes += grid(points, color).flatMap(number)
        for _ in 0..<3 { bytes += output.flatMap(number) }
        return bytes
    }

    /// `mAB`: curves of each kind for all three channels, a matrix of twelve numbers, and a table of colors in 16 bits; what's `nil` is left out.
    public static func stages(
        first: [UInt8]?, points: Int, color: (Double, Double, Double) -> [Double], middle: [UInt8]?, matrix: [Double], last: [UInt8]
    ) -> [UInt8] {
        func three(_ curve: [UInt8]) -> [UInt8] {
            let padded = curve + [UInt8](repeating: 0, count: -curve.count & 3)
            return padded + padded + padded
        }
        var offsets = [0, 0, 0, 0, 0]
        var contents: [UInt8] = []
        func add(_ index: Int, _ bytes: [UInt8]) {
            offsets[index] = 32 + contents.count
            contents += bytes + [UInt8](repeating: 0, count: -bytes.count & 3)
        }
        add(0, three(last))
        if let middle {
            add(1, matrix.flatMap(fixed))
            add(2, three(middle))
        }
        if let first {
            add(3, [UInt8(points), UInt8(points), UInt8(points)] + [UInt8](repeating: 0, count: 13) + [2, 0, 0, 0]
                + grid(points, color).flatMap { big(Int((min(max($0, 0), 1) * 65535).rounded()), 2) })
            add(4, three(first))
        }
        return Array("mAB ".utf8) + big(0, 4) + [3, 3, 0, 0] + offsets.flatMap { big($0, 4) } + contents
    }

    private static func grid(_ points: Int, _ color: (Double, Double, Double) -> [Double]) -> [Double] {
        let most = Double(points - 1)
        return (0..<(points * points * points)).flatMap { index in
            color(Double(index / points / points) / most, Double(index / points % points) / most, Double(index % points) / most)
        }
    }

    /// A profile of a matrix, whose columns are colors relative to D50, and a curve.
    public static func matrix(_ columns: [[Double]], _ curves: [[UInt8]]) -> Self {
        var profile = Self()
        profile.tags = [("wtpt", xyz(0.9642, 1, 0.8249))]
        for (index, name) in ["r", "g", "b"].enumerated() {
            profile.tags.append((name + "XYZ", xyz(columns[index][0], columns[index][1], columns[index][2])))
            profile.tags.append((name + "TRC", curves[index % curves.count]))
        }
        return profile
    }

    public var bytes: [UInt8] {
        // ColorSync asks for a description and a copyright.
        func text(_ text: String) -> [UInt8] {
            Array("mluc".utf8) + Self.big(0, 4) + Self.big(1, 4) + Self.big(12, 4) + Array("enUS".utf8) + Self.big(text.utf8.count * 2, 4) + Self.big(28, 4) + text.utf8.flatMap { [0, $0] }
        }
        func oldText(_ text: String) -> [UInt8] {
            Array("desc".utf8) + Self.big(0, 4) + Self.big(text.utf8.count + 1, 4) + Array(text.utf8) + [UInt8](repeating: 0, count: 1 + 78)
        }
        let all = [("desc", major < 4 ? oldText("Test") : text("Test")), ("cprt", major < 4 ? Array("text".utf8) + Self.big(0, 4) + Array("None".utf8) + [0] : text("None"))] + tags
        var directory = Self.big(all.count, 4)
        var contents: [UInt8] = []
        for (name, content) in all {
            directory += Array(name.utf8) + Self.big(132 + all.count * 12 + contents.count, 4) + Self.big(content.count, 4)
            contents += content + [UInt8](repeating: 0, count: -content.count & 3)
        }
        var header = Self.big(128 + directory.count + contents.count, 4) + Self.big(0, 4) + [major, 0, 0, 0] + Array(kind.utf8) + Array(space.utf8) + Array(connection.utf8)
        header += Self.big(2026, 2) + Self.big(1, 2) + Self.big(1, 2) + Self.big(0, 6) + Array("acsp".utf8) + [UInt8](repeating: 0, count: 24) + Self.big(1, 4)
        header += Self.fixed(0.9642) + Self.fixed(1) + Self.fixed(0.8249)
        return header + [UInt8](repeating: 0, count: 128 - header.count) + directory + contents
    }
}

public extension TestImage {
    /// An `iCCP` chunk's contents.
    static func profileChunk(_ profile: [UInt8], name: String = "Test") -> [UInt8] { Array(name.utf8) + [0, 0] + compressed(profile, level: 6) }

    /// Exif data that says how an image is to be turned, after another tag.
    static func exif(_ orientation: Int, isLittle: Bool = false) -> [UInt8] {
        func number(_ value: Int, _ count: Int) -> [UInt8] { isLittle ? TestProfile.big(value, count).reversed() : TestProfile.big(value, count) }
        let header: [UInt8] = isLittle ? [0x49, 0x49, 0x2A, 0] : [0x4D, 0x4D, 0, 0x2A]
        let width = number(0x0100, 2) + number(3, 2) + number(1, 4) + number(77, 2) + [0, 0]
        let turn = number(0x0112, 2) + number(3, 2) + number(1, 4) + number(orientation, 2) + [0, 0]
        return header + number(8, 4) + number(2, 2) + width + turn + number(0, 4)
    }

    /// The image's own pixels, by numbers that are easy to follow: all colors in turn.
    init(width: Int, height: Int, colorType: Int, depth: Int, samples: [UInt16]) {
        var generator = SystemRandomNumberGenerator()
        self.init(width: 1, height: 1, colorType: colorType == 3 ? 0 : colorType, depth: depth, using: &generator)
        (self.width, self.height, self.colorType, self.samples) = (width, height, colorType, samples)
    }
}
