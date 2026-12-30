//
//  PixelFormat.swift
//
//  Copyright © 2026 Jon Shier. All rights reserved.
//

/// How a decoder writes pixels.
///
/// Unless decoding is given a ``ColorSpace``, colors aren't converted: a sample means what the file says it means (``PNGInfo/colorSpace(of:)``).
public enum PixelFormat: Hashable, Sendable, CaseIterable {
    /// As the file has them: its channels in its order, palette indexes, rows of less than 8 bits a pixel packed with the first pixel
    /// in the highest bits, samples of 16 bits with the high byte first.
    case native
    /// Red, green, blue, alpha, a byte each. Without transparency alpha is 255.
    case rgba8
    /// Blue, green, red, alpha, a byte each.
    case bgra8
    /// ``rgba8`` with the colors multiplied by alpha, rounded to the nearest.
    case premultipliedRGBA8
    /// ``bgra8`` with the colors multiplied by alpha, rounded to the nearest: what CoreGraphics and Metal draw fastest.
    case premultipliedBGRA8
    /// Red, green, blue, a byte each. Transparency is dropped.
    case rgb8
    /// Gray, a byte. Only for images without color; transparency is dropped.
    case gray8
    /// Red, green, blue, alpha, 16 bits each in the machine's byte order. Samples of fewer bits are scaled up.
    case rgba16
    /// Red, green, blue, alpha, half floats in the machine's byte order.
    ///
    /// In a color space they're light: linear whatever the space's curve is, of its primaries, and extended, so below 0 and above 1 for colors that the space doesn't have. 1 is white: 203 nits
    /// for PQ and HLG, which only this format keeps whole. Without a space they're the file's samples, 0 to 1.
    case rgba16Float

    /// Bytes of a pixel, or `nil` for ``native``, where the image decides.
    @inlinable
    public var bytesPerPixel: Int? {
        switch self {
        case .native: nil
        case .rgba8, .bgra8, .premultipliedRGBA8, .premultipliedBGRA8: 4
        case .rgb8: 3
        case .gray8: 1
        case .rgba16, .rgba16Float: 8
        }
    }
}
