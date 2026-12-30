//
//  PixelLayout.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

/// How pixels are in memory that a ``PNGEncoder`` reads: which channels, how deep, and whether alpha is multiplied into them.
///
/// ```swift
/// try encoder.encode(pixels, width: 640, height: 480, as: .premultipliedBGRA8, into: &output)   // As CoreGraphics and Metal have them.
/// ```
public struct PixelLayout: Hashable, Sendable {
    /// A pixel's samples, in the order in which they are in memory.
    public enum Channels: Hashable, Sendable, CaseIterable {
        case gray, grayAlpha, rgb, rgba, bgra

        /// Samples of a pixel.
        public var count: Int {
            switch self {
            case .gray: 1
            case .grayAlpha: 2
            case .rgb: 3
            case .rgba, .bgra: 4
            }
        }

        public var hasAlpha: Bool { self == .grayAlpha || count == 4 }
    }

    /// Bits of a sample.
    public enum Depth: Int, Hashable, Sendable, CaseIterable {
        case eight = 8
        /// In the machine's byte order.
        case sixteen = 16
    }

    /// (Without alpha nothing is premultiplied.)
    public var channels: Channels {
        didSet { if !channels.hasAlpha { isPremultiplied = false } }
    }

    public var depth: Depth
    /// Whether the colors are multiplied by alpha. PNG has them as they are, so the encoder divides: each sample is the nearest of `color * highest / alpha`, halves rounded up. A color
    /// greater than its alpha, which no multiplication makes, is the highest; where alpha is 0, nothing is left of the color, and it's 0. (Always false for channels without alpha.)
    public var isPremultiplied: Bool {
        didSet { if !channels.hasAlpha { isPremultiplied = false } }
    }

    public init(_ channels: Channels, depth: Depth = .eight, isPremultiplied: Bool = false) {
        self.channels = channels
        self.depth = depth
        self.isPremultiplied = isPremultiplied && channels.hasAlpha
    }

    public var bytesPerPixel: Int { channels.count * depth.rawValue / 8 }

    public static var gray8: Self { Self(.gray) }
    public static var rgb8: Self { Self(.rgb) }
    public static var rgba8: Self { Self(.rgba) }
    public static var bgra8: Self { Self(.bgra) }
    public static var premultipliedRGBA8: Self { Self(.rgba, isPremultiplied: true) }
    public static var premultipliedBGRA8: Self { Self(.bgra, isPremultiplied: true) }
    public static var rgba16: Self { Self(.rgba, depth: .sixteen) }

    /// The layout of what a decoder writes in a format; `nil` for those that aren't one: the file's own, and floats.
    public init?(_ format: PixelFormat) {
        switch format {
        case .rgba8: self = .rgba8
        case .bgra8: self = .bgra8
        case .premultipliedRGBA8: self = .premultipliedRGBA8
        case .premultipliedBGRA8: self = .premultipliedBGRA8
        case .rgb8: self = .rgb8
        case .gray8: self = .gray8
        case .rgba16: self = .rgba16
        case .native, .rgba16Float: return nil
        }
    }
}
