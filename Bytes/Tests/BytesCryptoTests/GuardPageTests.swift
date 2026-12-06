import Bytes
import BytesCrypto
import BytesTestSupport
import CryptoKit
import Darwin
import Testing

/// Three pages, the outer two inaccessible: a buffer placed flush against either guard page faults on any read or
/// write outside its bytes. That catches over-reads too, which a guard band of bytes in an array, compared after
/// the call, can't (review 2026-12-05).
private final class GuardedRegion {
    let page = Int(getpagesize())
    let base: UnsafeMutableRawPointer

    init() {
        let mapped = mmap(nil, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        precondition(mapped != MAP_FAILED, "mmap failed")
        // A three-page anonymous mapping: non-nil when not MAP_FAILED.
        base = mapped!
        precondition(mprotect(base, page, PROT_NONE) == 0 && mprotect(base + 2 * page, page, PROT_NONE) == 0, "mprotect failed")
    }

    deinit { munmap(base, 3 * page) }

    /// `count` (at most a page) bytes of the middle page, ending at its end or starting at its start.
    func buffer(_ count: Int, atEnd: Bool) -> UnsafeMutableRawBufferPointer {
        UnsafeMutableRawBufferPointer(start: atEnd ? base + 2 * page - count : base + page, count: count)
    }
}

/// The AEADs' and counter mode's partial blocks (padded loads, at most four stores, pending keystream) with every
/// message and AAD flush against a guard page on either side, in place and out of place: CryptoKit's results, and no
/// access past either end.
@Suite struct GuardPageTests {
    @Test(arguments: [16, 24, 32])
    func aesGCMAtPageEdges(keyLength: Int) throws {
        var rng = SplitMix64(seed: 0xB0B &+ UInt64(keyLength))
        let key = rng.bytes(keyLength)
        let aead = AESGCM(key: key.span.bytes)
        try checkAtPageEdges(lengths: 0...300, aadLengths: [0, 1, 3, 7, 13, 15, 17, 31], rng: &rng) { plaintext, nonce, aad in
            let sealed = try CryptoKit.AES.GCM.seal(
                plaintext, using: SymmetricKey(data: key), nonce: CryptoKit.AES.GCM.Nonce(data: nonce), authenticating: aad
            )
            return (Array(sealed.ciphertext), Array(sealed.tag))
        } seal: { message, nonce, aad in
            aead.seal(&message, nonce: nonce, authenticating: aad).array
        } open: { message, nonce, aad, tag throws(BytesError) in
            try aead.open(&message, nonce: nonce, authenticating: aad, tag: tag)
        }
    }

    @Test func chaCha20Poly1305AtPageEdges() throws {
        var rng = SplitMix64(seed: 0xC0C)
        let key = rng.bytes(32)
        let aead = ChaCha20Poly1305(key: key.span.bytes)
        try checkAtPageEdges(lengths: 0...600, aadLengths: [0, 1, 3, 7, 13, 15, 17], rng: &rng) { plaintext, nonce, aad in
            let sealed = try ChaChaPoly.seal(
                plaintext, using: SymmetricKey(data: key), nonce: ChaChaPoly.Nonce(data: nonce), authenticating: aad
            )
            return (Array(sealed.ciphertext), Array(sealed.tag))
        } seal: { message, nonce, aad in
            aead.seal(&message, nonce: nonce, authenticating: aad).array
        } open: { message, nonce, aad, tag throws(BytesError) in
            try aead.open(&message, nonce: nonce, authenticating: aad, tag: tag)
        }
    }

    /// Counter mode in three pieces (the pending keystream carried between them), each piece flush against a guard
    /// page, in place and out of place, with each of the three counter layouts about to wrap: the one-shot output.
    @Test(arguments: [16, 24, 32])
    func counterModeAtPageEdges(keyLength: Int) {
        var rng = SplitMix64(seed: 0xD0D &+ UInt64(keyLength))
        let key = rng.bytes(keyLength)
        let aes = BytesCrypto.AES(key: key.span.bytes)
        let inputs = GuardedRegion(), outputs = GuardedRegion()
        let message = rng.bytes(400)
        let prefix8 = rng.bytes(8), prefix12 = rng.bytes(12)
        let counters: [() -> BytesCrypto.AES.Counter] = [
            { BytesCrypto.AES.Counter(littleEndianFrom: UInt64.max - 3) },
            { BytesCrypto.AES.Counter(bigEndian64BitCounterIn: (prefix8 + [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFD]).span.bytes) },
            { BytesCrypto.AES.Counter(bigEndian32BitCounterIn: (prefix12 + [0xFF, 0xFF, 0xFF, 0xFE]).span.bytes) },
        ]
        for makeCounter in counters {
            var expected = message
            do {
                var counter = makeCounter()
                var span = expected.mutableSpan
                var raw = MutableRawSpan(mutating: &span)
                aes.counterMode(&raw, counter: &counter)
            }
            for first in [0, 1, 5, 8, 15, 16, 17, 31, 127, 128, 129, 200] {
                for second in [0, 1, 2, 3, 4, 7, 8, 9, 12, 15, 16, 17, 33, 100, 129] {
                    for inPlace in [false, true] {
                        for atEnd in [true, false] {
                            var counter = makeCounter()
                            var output: [UInt8] = []
                            let cuts = [0, first, first + second, message.count]
                            for index in 0..<3 {
                                let piece = Array(message[cuts[index]..<cuts[index + 1]])
                                let target = outputs.buffer(piece.count, atEnd: atEnd)
                                var raw = MutableRawSpan(_unsafeBytes: target)
                                if inPlace {
                                    if !piece.isEmpty { target.copyBytes(from: piece) }
                                    aes.counterMode(&raw, counter: &counter)
                                } else {
                                    let source = inputs.buffer(piece.count, atEnd: !atEnd)
                                    if !piece.isEmpty { source.copyBytes(from: piece) }
                                    aes.counterMode(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(source)), into: &raw, counter: &counter)
                                }
                                output += Array(UnsafeRawBufferPointer(target))
                            }
                            #expect(output == expected, "pieces \(first), \(second); in place \(inPlace); at end \(atEnd)")
                        }
                    }
                }
            }
        }
    }

    /// Seals and opens in place every length in `lengths` with each of `aadLengths`, both against the end and the start
    /// of a page.
    private func checkAtPageEdges(
        lengths: ClosedRange<Int>, aadLengths: [Int], rng: inout SplitMix64,
        reference: ([UInt8], [UInt8], [UInt8]) throws -> (ciphertext: [UInt8], tag: [UInt8]),
        seal: (inout MutableRawSpan, RawSpan, RawSpan) -> [UInt8],
        open: (inout MutableRawSpan, RawSpan, RawSpan, RawSpan) throws(BytesError) -> Void
    ) throws {
        let messages = GuardedRegion(), aads = GuardedRegion()
        for length in lengths {
            for aadLength in aadLengths {
                for atEnd in [true, false] {
                    let nonce = rng.bytes(12), aad = rng.bytes(aadLength), plaintext = rng.bytes(length)
                    let expected = try reference(plaintext, nonce, aad)
                    let message = messages.buffer(length, atEnd: atEnd), aadBuffer = aads.buffer(aadLength, atEnd: atEnd)
                    if length > 0 { message.copyBytes(from: plaintext) }
                    if aadLength > 0 { aadBuffer.copyBytes(from: aad) }
                    var span = MutableRawSpan(_unsafeBytes: message)
                    let aadSpan = RawSpan(_unsafeBytes: UnsafeRawBufferPointer(aadBuffer))
                    let tag = seal(&span, nonce.span.bytes, aadSpan)
                    let label = "length \(length), AAD \(aadLength), at end \(atEnd)"
                    #expect(Array(UnsafeRawBufferPointer(message)) == expected.ciphertext, "\(label)")
                    #expect(tag == expected.tag, "\(label): tag")
                    try open(&span, nonce.span.bytes, aadSpan, expected.tag.span.bytes)
                    #expect(Array(UnsafeRawBufferPointer(message)) == plaintext, "\(label): opened")
                }
            }
        }
    }
}
