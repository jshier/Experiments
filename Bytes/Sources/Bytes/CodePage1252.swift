// Code page 1252 (Windows' Western European code page): Latin-1 with 27 printable characters where Latin-1 has the C1
// control codes. What the formats of the 1990s hold when a Western Windows made them (cabinets, LHA with a code page
// header), and how text called Latin-1 is read in practice.
//
// Out of line, not `@inlinable`, as `CodePage437`.

/// Code page 1252, Western Windows': Latin-1 with printable characters at 0x80–0x9F.
///
/// Five bytes (0x81, 0x8D, 0x8F, 0x90, 0x9D) have no character. They convert to the control codes of the same number, as
/// Windows' own `MultiByteToWideChar` converts them (its published table, `bestfit1252.txt`) and as the web's
/// `windows-1252` does, so every byte converts and no name is refused.
public enum CodePage1252 {
    /// The scalars of 0x80–0x9F; the bytes from 0xA0 are Latin-1's, whose scalars are their own numbers.
    static let controls: [UInt16] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    /// The character `byte` stands for.
    public static func scalar(_ byte: UInt8) -> Unicode.Scalar {
        guard (0x80...0x9F).contains(byte) else { return Unicode.Scalar(byte) }
        // Every entry is a BMP scalar outside the surrogates.
        return Unicode.Scalar(controls[Int(byte &- 0x80)])!
    }

    /// `bytes` read as code page 1252.
    public static func string(_ bytes: Span<UInt8>) -> String {
        var scalars = String.UnicodeScalarView()
        for index in bytes.indices {
            scalars.append(scalar(bytes[index]))
        }
        return String(scalars)
    }

    /// Appends `bytes`, read as code page 1252, to `output` as UTF-8 (one to three bytes each).
    public static func appendUTF8(of bytes: Span<UInt8>, to output: inout [UInt8]) {
        for index in bytes.indices {
            let byte = bytes[index]
            if byte < 0x80 {
                output.append(byte)
            } else {
                output.append(contentsOf: UTF8.encode(scalar(byte))!)
            }
        }
    }
}
