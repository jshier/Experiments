import Bytes
import Foundation

/// Names folded for case-insensitive matching (`-i`): the canonical caseless form NFD(casefold(NFD(x))), so two names
/// match when they're equal up to case and normalization.
///
/// The case folding is Foundation's (`folding(options: .caseInsensitive, locale: nil)`): Unicode's full case folding
/// (CaseFolding.txt's C and F mappings), no locale's rules. So `ß`, `ẞ`, `ss`, and `SS` are one name; `Σ`, `σ`, and
/// final `ς` are one; the Kelvin sign `K` is `k`. Turkish: no Turkic mappings, so the dotless `ı` matches only itself,
/// and the dotted `İ` (its NFD: `I` and U+0307) folds to `i` with U+0307, matching `i̇`, not `i`. A name that isn't
/// UTF-8 folds only its ASCII letters.
///
/// ASCII names, nearly all, fold sixteen bytes at a time into memory the matcher lends (the stack up to 1,024 bytes):
/// no allocation per name. Other names go through Foundation (a few allocations each).
enum CaseFolding {
    /// The longest ASCII name folded on the stack (`withUnsafeTemporaryAllocation`'s stack limit).
    static let stackLimit = 1024

    /// `buffer`'s canonical caseless form.
    static func folded(_ buffer: UnsafeRawBufferPointer) -> [UInt8] {
        // Unsafe: the bytes, read within the call.
        if unsafe RawSpan(_unsafeBytes: buffer).isASCII || String(validating: buffer, as: UTF8.self) == nil {
            var bytes = [UInt8](repeating: 0, count: buffer.count)
            // Unsafe: `buffer.count` bytes each way.
            bytes.withUnsafeMutableBytes { unsafe lowercaseASCII(buffer, into: $0.baseAddress!) }
            return bytes
        }
        // Unsafe: as above (valid UTF-8, checked).
        let text = unsafe String(decoding: buffer, as: UTF8.self)
        return Array(text.decomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil).decomposedStringWithCanonicalMapping.utf8)
    }

    /// Calls `body` with `buffer`'s canonical caseless form, valid for the call, and whether `buffer` had bytes past
    /// ASCII (only such a name's folded form can have a precomposed form that differs: ``precomposed(_:)``).
    @inline(__always)
    static func withFolded<Result>(_ buffer: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer, _ isASCII: Bool) -> Result) -> Result {
        // Unsafe: the name's bytes, read within the call.
        guard buffer.count > 0, unsafe RawSpan(_unsafeBytes: buffer).isASCII else {
            // Unsafe: the folded bytes, valid within the call.
            return unsafe folded(buffer).withUnsafeBytes { unsafe body($0, buffer.count == 0) }
        }
        if buffer.count <= stackLimit {
            return withUnsafeTemporaryAllocation(byteCount: buffer.count, alignment: 16) { room in
                // Unsafe: `buffer.count` bytes each way; `room` lives for the closure.
                unsafe lowercaseASCII(buffer, into: room.baseAddress!)
                return unsafe body(UnsafeRawBufferPointer(room), true)
            }
        }
        // Unsafe: the folded bytes, valid within the call.
        return unsafe folded(buffer).withUnsafeBytes { unsafe body($0, true) }
    }

    /// A folded name's (``folded(_:)``, NFD) precomposed form (NFC), where it's UTF-8 and differs; else `nil`. Globs
    /// under `-i` are compiled in both forms of their caseless pattern, as case-sensitive globs are in both forms of
    /// theirs, and a folded name is tried in both: `?` and `[é]` then match a precomposed letter, as they do
    /// case-sensitively.
    static func precomposed(_ folded: UnsafeRawBufferPointer) -> [UInt8]? {
        // Unsafe: the bytes, read within the call.
        guard let text = unsafe String(validating: folded, as: UTF8.self) else { return nil }
        let composed = Array(text.precomposedStringWithCanonicalMapping.utf8)
        // Unsafe: as above.
        return unsafe composed.elementsEqual(folded) ? nil : composed
    }

    /// `source`'s bytes with ASCII `A`–`Z` made lowercase, written to `destination` (`source.count` bytes): sixteen
    /// lanes at a time (Bytes' `ByteLanes.asciiLowercased`), the last load overlapping the one before; a name shorter
    /// than sixteen bytes byte by byte (`UInt8.asciiLowercased`).
    @inline(__always)
    static func lowercaseASCII(_ source: UnsafeRawBufferPointer, into destination: UnsafeMutableRawPointer) {
        let count = source.count
        guard let base = source.baseAddress, count > 0 else { return }
        guard count >= 16 else {
            for offset in 0..<count {
                // Unsafe: a byte within both buffers.
                let byte = unsafe base.load(fromByteOffset: offset, as: UInt8.self)
                unsafe destination.storeBytes(of: byte.asciiLowercased, toByteOffset: offset, as: UInt8.self)
            }
            return
        }
        var offset = 0
        while true {
            let start = Swift.min(offset, count &- 16)
            // Unsafe: sixteen bytes at `start` ≤ count - 16, within both buffers.
            let lanes = unsafe base.loadUnaligned(fromByteOffset: start, as: SIMD16<UInt8>.self)
            unsafe destination.storeBytes(of: ByteLanes(lanes).asciiLowercased.vector, toByteOffset: start, as: SIMD16<UInt8>.self)
            offset = start &+ 16
            if offset >= count { break }
        }
    }
}
