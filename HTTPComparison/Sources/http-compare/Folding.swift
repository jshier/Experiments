import Foundation

/// CReferences.h's `http_fold`.
@inline(__always)
func fold(_ hash: UInt64, _ value: UInt64) -> UInt64 { (hash << 13 | hash >> 51) ^ value }

/// CReferences.h's `http_fold_decoded`.
@inline(__always)
func foldDecoded(_ hash: UInt64, _ name: RawSpan, _ value: RawSpan) -> UInt64 {
    // Field names are never empty.
    let first = unsafe name.unsafeLoad(fromUncheckedByteOffset: 0, as: UInt8.self)
    return fold(hash, UInt64(first) ^ UInt64(name.byteCount) << 8 ^ UInt64(value.byteCount) << 32)
}

/// Where a span's bytes are.
@inline(__always)
func address(_ bytes: RawSpan) -> UInt64 {
    bytes.withUnsafeBytes { UInt64(UInt(bitPattern: $0.baseAddress)) }
}

/// Memory for the whole run, at an address that stays: what the C functions are given.
struct Fixed<Element: BitwiseCopyable>: @unchecked Sendable {
    let memory: UnsafeMutableBufferPointer<Element>
    let count: Int

    /// `padding` more elements are readable after the last (cursed-http reads up to 64 bytes further).
    init(_ elements: [Element], padding: Int = 0) where Element: FixedWidthInteger {
        // Never freed; written whole before it's read.
        unsafe memory = .allocate(capacity: max(1, elements.count + padding))
        unsafe memory.initialize(repeating: 0)
        for (index, element) in elements.enumerated() { unsafe memory[index] = element }
        count = elements.count
    }

    init(repeating element: Element, count: Int) {
        unsafe memory = .allocate(capacity: count)
        unsafe memory.initialize(repeating: element)
        self.count = count
    }

    var start: UnsafeMutablePointer<Element> { unsafe memory.baseAddress! }

    var elements: [Element] { unsafe Array(memory[..<count]) }

    var bytes: RawSpan {
        @_lifetime(immortal) get {
            // The memory is never freed.
            let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(memory.baseAddress!), byteCount: count * MemoryLayout<Element>.stride)
            return unsafe _overrideLifetime(span, copying: ())
        }
    }
}

extension Fixed<UInt8> {
    var characters: UnsafePointer<CChar> { unsafe UnsafeRawPointer(start).assumingMemoryBound(to: CChar.self) }
}
