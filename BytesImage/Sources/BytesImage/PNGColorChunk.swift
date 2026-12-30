//
//  PNGColorChunk.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

public import Bytes

/// The chunk that says in a PNG which space its colors are of: what an encoder writes, before the palette and the image's data.
///
/// ```swift
/// switch try PNGColorChunk(.displayP3) {
/// case .sRGB: …            // One byte: the rendering intent.
/// case let .cICP(points): … // Four bytes.
/// case let .iCCP(profile): … // A name, two zeros, and the profile as a zlib stream.
/// }
/// ```
///
/// Readers from before the third edition don't know `cICP`. For them an encoder can write the ``ICCProfile`` made from the space as `iCCP` beside it: whoever knows both goes by `cICP`.
public enum PNGColorChunk: Hashable, Sendable {
    /// `sRGB`: every reader knows it.
    case sRGB
    /// `cICP`, for the spaces that have code points: primaries, transfer function, matrix (0), and 1 for the full range.
    case cICP(SIMD4<UInt8>)
    /// `iCCP`, for all others: the profile, not compressed.
    case iCCP([UInt8])

    /// The shortest that says it all.
    ///
    /// - Parameters:
    ///   - space: The space of the image's colors.
    ///   - isGray: Whether the image has grays only. Its profile has to be one for grays then.
    /// - Throws: ``BytesError/unsupported`` for a profile that isn't for such an image, or a space that needs a profile where only one for RGB could be written.
    public init(_ space: ColorSpace, isGray: Bool = false) throws(BytesError) {
        if space == .sRGB {
            self = .sRGB
        } else if let points = space.codePoints {
            self = .cICP(points)
        } else {
            guard space.isGray == isGray else { throw .unsupported }
            self = try .iCCP(ICCProfile(space).bytes)
        }
    }
}
