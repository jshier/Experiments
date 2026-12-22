internal import Bytes

// The Huffman codes of RAR's LZ formats (RAR 2.0, 2.9–4.x, 5.0+): `PairedCodeTable`'s, with unrar's rules
// (`MakeDecodeTables`): codes of at most 15 bits, any lengths accepted.
//
// unrar derived from: `unpack.cpp` (`MakeDecodeTables`), `unpackinline.cpp` (`DecodeNumber`). The unRAR licence: "UnRAR
// source code may be used in any software to handle RAR archives without limitations free of charge, but cannot be used
// to develop RAR (WinRAR) compatible archiver and to re-create RAR compression algorithm, which is proprietary.
// Distribution of modified UnRAR source code in separate form or as a part of other software is permitted, provided
// that full text of this paragraph, starting from "UnRAR source code" words, is included in license, or in
// documentation if license is not available, and in source code comments of resulting package."

/// unrar's rules: any lengths decode exactly as its `MakeDecodeTables` and `DecodeNumber` decode them. A code's length is
/// the first whose left-aligned limit is above the next bits (15 if none below 15 is), a place past the used symbols
/// gives symbol 0, and one past the alphabet the first place (its zero-filled `DecodeNum`). Archives exist whose content
/// depends on it: libarchive's `test_read_format_rar5_bad_tables.rar` decodes to its CRC through an over-subscribed
/// table.
enum RARCodeRules: CodeRules {
    @inline(__always) static var maximumLength: Int { 15 }
    @inline(__always) static var outOfRange: HuffmanTable.OutOfRangeCodes { .firstPlace }
}

typealias RARCodeTable = PairedCodeTable<RARCodeRules>
