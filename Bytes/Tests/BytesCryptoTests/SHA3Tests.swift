import Bytes
import BytesCrypto
import BytesTesting
import BytesTestSupport
import Testing
#if canImport(CryptoKit)
import CryptoKit
#endif

// SHA-3 and SHAKE (FIPS 202): NIST's example values (as OpenSSL 4.1.1 prints them), a slow reference written here from the
// standard's formulas (its constants computed, not copied) at every length around each block, CryptoKit's SHA-3, the
// permutation on one state, on two, and without the instructions, and the two-stream SHAKE against the one-stream one.

/// FIPS 202 as its section 3.2 writes it, a lane at a time with everything computed.
private enum SlowKeccak {
    /// ι's constants, from the LFSR of algorithm 5.
    static let constants: [UInt64] = {
        var register = 1
        return (0..<24).map { _ in
            var constant: UInt64 = 0
            for j in 0..<7 {
                if register & 1 == 1 { constant |= 1 << UInt64((1 << j) - 1) }
                register <<= 1
                if register & 0x100 != 0 { register ^= 0x171 }
            }
            return constant
        }
    }()

    /// ρ's offsets, from algorithm 2's walk.
    static let offsets: [Int] = {
        var offsets = [Int](repeating: 0, count: 25), x = 1, y = 0
        for t in 0..<24 {
            offsets[x + 5 * y] = (t + 1) * (t + 2) / 2 % 64
            (x, y) = (y, (2 * x + 3 * y) % 5)
        }
        return offsets
    }()

    static func permute(_ a: inout [UInt64]) {
        for constant in constants {
            let c = (0..<5).map { x in (0..<5).reduce(UInt64(0)) { $0 ^ a[x + 5 * $1] } }
            var b = [UInt64](repeating: 0, count: 25)
            for x in 0..<5 {
                let d = c[(x + 4) % 5] ^ rotated(c[(x + 1) % 5], by: 1)
                for y in 0..<5 {
                    b[y + 5 * ((2 * x + 3 * y) % 5)] = rotated(a[x + 5 * y] ^ d, by: offsets[x + 5 * y])
                }
            }
            for x in 0..<5 {
                for y in 0..<5 {
                    a[x + 5 * y] = b[x + 5 * y] ^ (~b[(x + 1) % 5 + 5 * y] & b[(x + 2) % 5 + 5 * y])
                }
            }
            a[0] ^= constant
        }
    }

    static func rotated(_ word: UInt64, by count: Int) -> UInt64 {
        count == 0 ? word : word << UInt64(count) | word >> UInt64(64 - count)
    }

    static func sponge(_ message: [UInt8], rate: Int, suffix: UInt8, count: Int) -> [UInt8] {
        var padded = message + [suffix]
        while padded.count % rate != 0 {
            padded.append(0)
        }
        padded[padded.count - 1] ^= 0x80
        var state = [UInt64](repeating: 0, count: 25), output: [UInt8] = []
        for start in stride(from: 0, to: padded.count, by: rate) {
            for index in 0..<rate {
                state[index / 8] ^= UInt64(padded[start + index]) << UInt64(8 * (index % 8))
            }
            permute(&state)
        }
        while true {
            for index in 0..<rate {
                output.append(UInt8(truncatingIfNeeded: state[index / 8] >> UInt64(8 * (index % 8))))
                if output.count >= count { return Array(output.prefix(count)) }
            }
            permute(&state)
        }
    }
}

@Suite struct SHA3Tests {
    func shake(_ message: [UInt8], is128: Bool, pieces: [Int]) -> [UInt8] {
        var output: [UInt8] = []
        var shake128 = SHAKE128(), shake256 = SHAKE256()
        shake128.update(message.span.bytes)
        shake256.update(message.span.bytes)
        for piece in pieces {
            var part = [UInt8](repeating: 0, count: piece)
            var span = part.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            if is128 { shake128.squeeze(into: &raw) } else { shake256.squeeze(into: &raw) }
            output += part
        }
        return output
    }

    @Test func publishedVectors() {
        let abc = Array("abc".utf8)
        #expect(SHA3_224.hash([UInt8]().span.bytes).array == hex("6b4e03423667dbb73b6e15454f0eb1abd4597f9a1b078e3f5b5a6bc7"))
        #expect(SHA3_224.hash(abc.span.bytes).array == hex("e642824c3f8cf24ad09234ee7d3c766fc9a3a5168d0c94ad73b46fdf"))
        #expect(BytesCrypto.SHA3_256.hash([UInt8]().span.bytes).array == hex("a7ffc6f8bf1ed76651c14756a061d662f580ff4de43b49fa82d80a4b80f8434a"))
        #expect(BytesCrypto.SHA3_256.hash(abc.span.bytes).array == hex("3a985da74fe225b2045c172d6bd390bd855f086e3e9d525b46bfe24511431532"))
        #expect(BytesCrypto.SHA3_384.hash(abc.span.bytes).array
            == hex("ec01498288516fc926459f58e2c6ad8df9b473cb0fc08c2596da7cf0e49be4b298d88cea927ac7f539f1edf228376d25"))
        #expect(BytesCrypto.SHA3_512.hash(abc.span.bytes).array
            == hex("b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0"))
        #expect(shake([], is128: true, pieces: [32]) == hex("7f9c2ba4e88f827d616045507605853ed73b8093f6efbc88eb1a6eacfa66ef26"))
        #expect(shake(abc, is128: true, pieces: [32]) == hex("5881092dd818bf5cf8a3ddb793fbcba74097d5c526a6d35f97b83351940f2cc8"))
        #expect(shake([], is128: false, pieces: [64])
            == hex("46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762fd75dc4ddd8c0f200cb05019d67b592f6fc821c49479ab48640292eacb3b7c4be"))
        #expect(shake(abc, is128: false, pieces: [32]) == hex("483366601360a8771c6863080cc4114d8db44530f8f1e1ee4f94ea37e78b5739"))
    }

    /// Every length through two blocks and a bit, whole and in two pieces (the split moves with the length).
    @Test func matchesTheReferenceAtEveryLength() {
        var rng = SplitMix64(seed: 202)
        let bytes = rng.bytes(345)
        for length in 0...bytes.count {
            let message = Array(bytes.prefix(length))
            let splits = [length * 7 % (length + 1)]
            func check<H: BytesCrypto.HashFunction>(_: H.Type) {
                let expected = SlowKeccak.sponge(message, rate: H.blockByteCount, suffix: 0x06, count: H.digestByteCount)
                #expect(hashed(H.self, message, splits: []) == expected, "\(H.self), \(length) bytes")
                #expect(hashed(H.self, message, splits: splits) == expected, "\(H.self), \(length) bytes split at \(splits)")
            }
            check(SHA3_224.self)
            check(BytesCrypto.SHA3_256.self)
            check(BytesCrypto.SHA3_384.self)
            check(BytesCrypto.SHA3_512.self)
            #expect(shake(message, is128: true, pieces: [16]) == SlowKeccak.sponge(message, rate: 168, suffix: 0x1F, count: 16))
            #expect(shake(message, is128: false, pieces: [16]) == SlowKeccak.sponge(message, rate: 136, suffix: 0x1F, count: 16))
        }
    }

    /// Output past several blocks, however it is read.
    @Test func shakeOutputInPieces() {
        let message = Array("squeeze".utf8)
        for is128 in [true, false] {
            let expected = SlowKeccak.sponge(message, rate: is128 ? 168 : 136, suffix: 0x1F, count: 700)
            for pieces in [[700], [1, 699], [0, 168, 168, 364], [136, 136, 428], [167, 2, 531], [350, 350]] {
                #expect(shake(message, is128: is128, pieces: pieces) == expected, "\(pieces)")
            }
        }
    }

    /// A few bytes at a time: every position in a lane and a block.
    @Test func trickledInput() {
        var rng = SplitMix64(seed: 203)
        let message = rng.bytes(500)
        for size in [1, 3, 7, 9, 13] {
            var hash = BytesCrypto.SHA3_256(), other = BytesCrypto.SHA3_512()
            for start in stride(from: 0, to: message.count, by: size) {
                let piece = Array(message[start..<min(start + size, message.count)])
                hash.update(piece.span.bytes)
                other.update(piece.span.bytes)
            }
            #expect(hash.finalize().array == SlowKeccak.sponge(message, rate: 136, suffix: 0x06, count: 32))
            #expect(other.finalize().array == SlowKeccak.sponge(message, rate: 72, suffix: 0x06, count: 64))
        }
    }

    @Test(.appleReference("CryptoKit's SHA-3"))
    func matchesCryptoKitOnALargeMessage() {
        #if canImport(CryptoKit)
        var rng = SplitMix64(seed: 204)
        let bytes = rng.bytes((1 << 18) + 77)
        for splits in [[], [1], [135, 136 * 1000 + 3], [bytes.count - 1]] {
            #expect(hashed(BytesCrypto.SHA3_256.self, bytes, splits: splits) == Array(CryptoKit.SHA3_256.hash(data: bytes)))
            #expect(hashed(BytesCrypto.SHA3_384.self, bytes, splits: splits) == Array(CryptoKit.SHA3_384.hash(data: bytes)))
            #expect(hashed(BytesCrypto.SHA3_512.self, bytes, splits: splits) == Array(CryptoKit.SHA3_512.hash(data: bytes)))
        }
        #endif
    }

    /// HMAC over the largest block (SHA3-224's 144 bytes), keys around it; the inner and outer hashes by the reference.
    @Test(arguments: [0, 1, 128, 143, 144, 145, 300])
    func hmacAroundTheBlock(keyLength: Int) {
        var rng = SplitMix64(seed: UInt64(keyLength) + 205)
        let key = rng.bytes(keyLength), message = rng.bytes(200)
        func check<H: BytesCrypto.HashFunction>(_: H.Type) {
            func slow(_ bytes: [UInt8]) -> [UInt8] {
                SlowKeccak.sponge(bytes, rate: H.blockByteCount, suffix: 0x06, count: H.digestByteCount)
            }
            var block = key.count > H.blockByteCount ? slow(key) : key
            block += [UInt8](repeating: 0, count: H.blockByteCount - block.count)
            let expected = slow(block.map { $0 ^ 0x5C } + slow(block.map { $0 ^ 0x36 } + message))
            var mac = BytesCrypto.HMAC<H>(key: key.span.bytes)
            mac.update(message.span.bytes)
            #expect(mac.finalize() == expected, "\(H.self)")
        }
        check(SHA3_224.self)
        check(BytesCrypto.SHA3_256.self)
        check(BytesCrypto.SHA3_512.self)
    }

    /// One state, two at once, and both without the instructions, against the reference, on states that differ.
    @Test func permutations() {
        var rng = SplitMix64(seed: 206)
        for _ in 0..<20 {
            let first = (0..<25).map { _ in rng.next() }, second = (0..<25).map { _ in rng.next() }
            var expected = (first, second)
            SlowKeccak.permute(&expected.0)
            SlowKeccak.permute(&expected.1)
            var one = Keccak.State { first[$0] }, portable = one
            Keccak.permute(&one)
            Keccak.absorbPortably(RawSpan(), rate: 0, into: &portable)
            #expect((0..<25).map { one[$0] } == expected.0)
            #expect((0..<25).map { portable[$0] } == expected.0)
            var pair = Keccak.PairState { SIMD2(first[$0], second[$0]) }, portablePair = pair
            Keccak.permute(&pair)
            Keccak.permutePortably(&portablePair)
            #expect((0..<25).map { pair[$0][0] } == expected.0)
            #expect((0..<25).map { pair[$0][1] } == expected.1)
            #expect((0..<25).map { portablePair[$0] } == (0..<25).map { pair[$0] })
        }
    }

    /// Absorbing with and without the instructions, at every rate, one to three blocks from an unaligned start.
    @Test(arguments: [72, 104, 136, 144, 168])
    func absorbAtEveryRate(rate: Int) {
        var rng = SplitMix64(seed: UInt64(rate))
        let bytes = rng.bytes(3 * rate + 1)
        for blocks in 1...3 {
            var state = Keccak.State(repeating: 7), portable = state, expected = [UInt64](repeating: 7, count: 25)
            let message = bytes.span.bytes.extracting(1..<(1 + blocks * rate))
            Keccak.absorb(message, rate: rate, into: &state)
            Keccak.absorbPortably(message, rate: rate, into: &portable)
            for block in 0..<blocks {
                for index in 0..<rate {
                    expected[index / 8] ^= UInt64(bytes[1 + block * rate + index]) << UInt64(8 * (index % 8))
                }
                SlowKeccak.permute(&expected)
            }
            #expect((0..<25).map { state[$0] } == expected)
            #expect((0..<25).map { portable[$0] } == expected)
        }
    }
}
