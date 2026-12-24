import Benchmark
import Bytes
import BytesCrypto
import BytesTestSupport
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// Encryption against CryptoKit (where Apple's frameworks are: elsewhere only Bytes' rows): the AEADs, and TLS records
// sealed and opened. (The pipelines of compression and TLS records are BytesCompression's.)

/// Keys, nonces, and a message of one size, for each AEAD; and the message sealed by each, to open.
struct SealFixture {
    let nonce = [UInt8](repeating: 0x07, count: 12)
    let aad = [UInt8](repeating: 0x17, count: 5)
    let message: [UInt8]
    let data: Data
    let aead: ChaCha20Poly1305
    let gcm: AESGCM
    let gcm256: AESGCM
    #if canImport(CryptoKit)
    let chachaKey: SymmetricKey
    let gcmKey: SymmetricKey
    let gcm256Key: SymmetricKey
    let chachaNonce: ChaChaPoly.Nonce
    let gcmNonce: CryptoKit.AES.GCM.Nonce
    #endif
    /// The message sealed by Bytes (ciphertext, then tag) and by CryptoKit, with `nonce` and `aad`.
    let chachaSealed: (ciphertext: [UInt8], tag: [UInt8])
    let gcmSealed: (ciphertext: [UInt8], tag: [UInt8])
    #if canImport(CryptoKit)
    let chachaBox: ChaChaPoly.SealedBox
    let gcmBox: CryptoKit.AES.GCM.SealedBox
    #endif

    init(size: Int) {
        let key = [UInt8](repeating: 0x42, count: 32)
        message = (0..<size).map { UInt8(truncatingIfNeeded: $0) }
        data = Data(message)
        aead = ChaCha20Poly1305(key: key.span.bytes)
        let gcmKeyBytes = Array(key.prefix(16))
        gcm = AESGCM(key: gcmKeyBytes.span.bytes)
        gcm256 = AESGCM(key: key.span.bytes)
        #if canImport(CryptoKit)
        chachaKey = SymmetricKey(data: key)
        gcmKey = SymmetricKey(data: key.prefix(16))
        gcm256Key = SymmetricKey(data: key)
        chachaNonce = try! ChaChaPoly.Nonce(data: nonce)
        gcmNonce = try! CryptoKit.AES.GCM.Nonce(data: nonce)
        chachaBox = try! ChaChaPoly.seal(data, using: chachaKey, nonce: chachaNonce, authenticating: aad)
        gcmBox = try! CryptoKit.AES.GCM.seal(data, using: gcmKey, nonce: gcmNonce, authenticating: aad)
        #endif
        let (plaintext, aead, gcm, nonce, aad) = (message, aead, gcm, nonce, aad)
        let seal = { (body: (inout MutableRawSpan) -> InlineArray<16, UInt8>) -> (ciphertext: [UInt8], tag: [UInt8]) in
            var ciphertext = plaintext
            var span = ciphertext.mutableSpan
            var raw = MutableRawSpan(mutating: &span)
            let tag = body(&raw)
            return (ciphertext, (0..<16).map { tag[$0] })
        }
        chachaSealed = seal { aead.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }
        gcmSealed = seal { gcm.seal(&$0, nonce: nonce.span.bytes, authenticating: aad.span.bytes) }
        #if canImport(CryptoKit)
        // Bytes seals as CryptoKit does.
        precondition(chachaSealed.ciphertext + chachaSealed.tag == Array(chachaBox.ciphertext + chachaBox.tag))
        precondition(gcmSealed.ciphertext + gcmSealed.tag == Array(gcmBox.ciphertext + gcmBox.tag))
        #endif
    }
}

/// Opens `sealed` with `open` as a receiver does: the ciphertext copied into `buffer` (opening decrypts in place), then
/// checked and decrypted. Whether it opened.
@inline(__always)
func openCopy(
    _ sealed: (ciphertext: [UInt8], tag: [UInt8]), in buffer: inout [UInt8],
    _ open: (inout MutableRawSpan, RawSpan) throws(BytesError) -> Void
) -> Bool {
    var span = buffer.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    raw.copyBytes(from: sealed.ciphertext.span.bytes, toByteOffset: 0)
    return (try? open(&raw, sealed.tag.span.bytes)) != nil
}

func registerAEADBenchmarks() {
    // 1,500 bytes: an Ethernet frame's payload, a size that's no multiple of a block.
    for size in [64, 1_024, 1_500, 16_384, 1 << 20] {
        let label = size >= 1 << 20 ? "1 MB" : size % 1024 == 0 ? "\(size / 1024) KB" : size >= 1000 ? "1,500 B" : "\(size) B"
        let fixture = Lazy { SealFixture(size: size) }
        // Sealed in place, again each time; made by setup.
        var message: [UInt8] = []
        // 1 MB per iteration, in messages of `size`: per-call costs show for short messages.
        let repeats = max(1, (1 << 20) / size)
        #if canImport(CryptoKit)
        let references = size != 1_500 // The odd size: Bytes' tail handling, no comparison.
        #endif
        Benchmark("ChaCha20-Poly1305 seal \(label) (x\(repeats)): Bytes") { benchmark in
            let f = fixture.value
            let aead = f.aead, nonce = f.nonce, aad = f.aad
            for _ in benchmark.scaledIterations {
                for _ in 0..<repeats {
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    blackHole(aead.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes))
                }
            }
        } setup: { message = fixture.value.message }
        #if canImport(CryptoKit)
        if references {
            Benchmark("ChaCha20-Poly1305 seal \(label) (x\(repeats)): CryptoKit") { benchmark in
                let f = fixture.value
                let data = f.data, chachaKey = f.chachaKey, chachaNonce = f.chachaNonce, aad = f.aad
                for _ in benchmark.scaledIterations {
                    for _ in 0..<repeats {
                        blackHole(try! ChaChaPoly.seal(data, using: chachaKey, nonce: chachaNonce, authenticating: aad))
                    }
                }
            } setup: { _ = fixture.value }
        }
        #endif
        Benchmark("AES-128-GCM seal \(label) (x\(repeats)): Bytes") { benchmark in
            let f = fixture.value
            let gcm = f.gcm, nonce = f.nonce, aad = f.aad
            for _ in benchmark.scaledIterations {
                for _ in 0..<repeats {
                    var span = message.mutableSpan
                    var raw = MutableRawSpan(mutating: &span)
                    blackHole(gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes))
                }
            }
        } setup: { message = fixture.value.message }
        #if canImport(CryptoKit)
        if references {
            Benchmark("AES-128-GCM seal \(label) (x\(repeats)): CryptoKit") { benchmark in
                let f = fixture.value
                let data = f.data, gcmKey = f.gcmKey, gcmNonce = f.gcmNonce, aad = f.aad
                for _ in benchmark.scaledIterations {
                    for _ in 0..<repeats {
                        blackHole(try! CryptoKit.AES.GCM.seal(data, using: gcmKey, nonce: gcmNonce, authenticating: aad))
                    }
                }
            } setup: { _ = fixture.value }
        }
        #endif

        // AES-256 (14 rounds against 10), at one size.
        if size == 16_384 {
            Benchmark("AES-256-GCM seal \(label) (x\(repeats)): Bytes") { benchmark in
                let f = fixture.value
                let gcm = f.gcm256, nonce = f.nonce, aad = f.aad
                for _ in benchmark.scaledIterations {
                    for _ in 0..<repeats {
                        var span = message.mutableSpan
                        var raw = MutableRawSpan(mutating: &span)
                        blackHole(gcm.seal(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes))
                    }
                }
            } setup: { message = fixture.value.message }
            #if canImport(CryptoKit)
            Benchmark("AES-256-GCM seal \(label) (x\(repeats)): CryptoKit") { benchmark in
                let f = fixture.value
                let data = f.data, key = f.gcm256Key, gcmNonce = f.gcmNonce, aad = f.aad
                for _ in benchmark.scaledIterations {
                    for _ in 0..<repeats {
                        blackHole(try! CryptoKit.AES.GCM.seal(data, using: key, nonce: gcmNonce, authenticating: aad))
                    }
                }
            } setup: { _ = fixture.value }
            #endif
        }

        // Opening: the tag checked over the ciphertext, then decrypted. Bytes opens in place, so each message is copied
        // into the buffer first (as a receiver's bytes land in it); CryptoKit returns a new `Data`.
        guard size == 1_024 || size == 16_384 else { continue }
        Benchmark("ChaCha20-Poly1305 open \(label) (x\(repeats)): Bytes") { benchmark in
            let f = fixture.value
            let aead = f.aead, nonce = f.nonce, aad = f.aad, sealed = f.chachaSealed
            for _ in benchmark.scaledIterations {
                for _ in 0..<repeats {
                    blackHole(openCopy(sealed, in: &message) { raw, tag throws(BytesError) in
                        try aead.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag)
                    })
                }
            }
        } setup: {
            let f = fixture.value
            message = f.message
            precondition(openCopy(f.chachaSealed, in: &message) { raw, tag throws(BytesError) in
                try f.aead.open(&raw, nonce: f.nonce.span.bytes, authenticating: f.aad.span.bytes, tag: tag)
            } && message == f.message)
        }
        #if canImport(CryptoKit)
        Benchmark("ChaCha20-Poly1305 open \(label) (x\(repeats)): CryptoKit") { benchmark in
            let f = fixture.value
            let box = f.chachaBox, key = f.chachaKey, aad = f.aad
            for _ in benchmark.scaledIterations {
                for _ in 0..<repeats {
                    blackHole(try! ChaChaPoly.open(box, using: key, authenticating: aad))
                }
            }
        } setup: { _ = fixture.value }
        #endif
        Benchmark("AES-128-GCM open \(label) (x\(repeats)): Bytes") { benchmark in
            let f = fixture.value
            let gcm = f.gcm, nonce = f.nonce, aad = f.aad, sealed = f.gcmSealed
            for _ in benchmark.scaledIterations {
                for _ in 0..<repeats {
                    blackHole(openCopy(sealed, in: &message) { raw, tag throws(BytesError) in
                        try gcm.open(&raw, nonce: nonce.span.bytes, authenticating: aad.span.bytes, tag: tag)
                    })
                }
            }
        } setup: {
            let f = fixture.value
            message = f.message
            precondition(openCopy(f.gcmSealed, in: &message) { raw, tag throws(BytesError) in
                try f.gcm.open(&raw, nonce: f.nonce.span.bytes, authenticating: f.aad.span.bytes, tag: tag)
            } && message == f.message)
        }
        #if canImport(CryptoKit)
        Benchmark("AES-128-GCM open \(label) (x\(repeats)): CryptoKit") { benchmark in
            let f = fixture.value
            let box = f.gcmBox, key = f.gcmKey, aad = f.aad
            for _ in benchmark.scaledIterations {
                for _ in 0..<repeats {
                    blackHole(try! CryptoKit.AES.GCM.open(box, using: key, authenticating: aad))
                }
            }
        } setup: { _ = fixture.value }
        #endif
    }

    // TLS records from 4 MB handed to the sealer at once (as a socket writer with a large buffer does): one lane,
    // then several, each record sealed straight into its place in the output. 4 MB per iteration.
    final class TLSSealFixture {
        let plaintext = (0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        var records = [UInt8](repeating: 0, count: (4 << 20) + (4 << 20) / 128)
        var sealer: TLSRecordSealer
        let keys: TLSTrafficKeys

        init(suite: TLSCipherSuite, lanes: Int) {
            keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes, suite: suite).server
            sealer = TLSRecordSealer(keys: keys)
            sealer.sealingLanes = lanes
        }

        /// For setup's check: whether a fresh sealer's records open back to the plaintext.
        func roundTrips() -> Bool {
            var sealer = TLSRecordSealer(keys: keys)
            sealer.sealingLanes = self.sealer.sealingLanes
            var records = [UInt8](repeating: 0, count: records.count)
            let plaintext = plaintext
            let count = records.withOutputRawSpan { span in
                _ = try! sealer.transform(plaintext.span.bytes, into: &span, flush: .flush)
                return span.byteCount
            }
            var opener = TLSRecordOpener(keys: keys)
            var output = [UInt8](repeating: 0, count: plaintext.count + (64 << 10))
            let opened = output.withOutputRawSpan { span in
                _ = try! opener.transform(records.span.bytes.extracting(first: count), into: &span, flush: .finish)
                return span.byteCount
            }
            return opened == plaintext.count && output.prefix(opened).elementsEqual(plaintext)
        }
    }
    // Records as small requests and answers are sent in: 10,000 sealed or opened, one at a time.
    for size in [16, 40, 100, 200] {
        for suite in [TLSCipherSuite.aes128GCMSHA256, .aes256GCMSHA384] {
            let name = "\(size) B AES-\(suite == .aes128GCMSHA256 ? 128 : 256)-GCM (x10000): Bytes"
            let fixture = Lazy { SmallRecordFixture(suite: suite, size: size) }
            register("TLS seal \(name)", fixture, check: { _, count in count == size + 22 }) { f in f.seal() }
            register("TLS open \(name)", fixture, check: { _, count in count == size }) { f in f.open() }
        }
    }
    for suite in [TLSCipherSuite.aes128GCMSHA256, .chaCha20Poly1305SHA256] {
        let name = suite == .aes128GCMSHA256 ? "AES-128-GCM" : "ChaCha20-Poly1305"
        for lanes in [1, 4, 8] {
            let fixture = Lazy { TLSSealFixture(suite: suite, lanes: lanes) }
            Benchmark("TLS seal 4 MB \(name) (\(lanes) lanes): Bytes") { benchmark in
                let f = fixture.value
                let plaintext = f.plaintext
                for _ in benchmark.scaledIterations {
                    blackHole(f.records.withOutputRawSpan { span in
                        try! f.sealer.transform(plaintext.span.bytes, into: &span, flush: .flush)
                    })
                }
            } setup: { precondition(fixture.value.roundTrips(), "TLS seal: wrong result") }
        }

        // Opening the same 4 MB of records (sealed by setup), one call: records are opened one after another, each
        // straight into the output. The opener goes back to sequence 0 each time.
        let open = Lazy { TLSOpenFixture(suite: suite) }
        register("TLS open 4 MB \(name) (1 lane): Bytes", configuration: Fixtures.largeConfiguration, open, check: { f, count in
            count == f.plaintext.count && f.output.prefix(count).elementsEqual(f.plaintext)
        }) { f in
            tlsOpenAll(f)
        }
    }
}

/// One record of a few bytes, sealed and opened again and again.
final class SmallRecordFixture {
    let content: [UInt8], sealed: [UInt8]
    let output = [UInt8](repeating: 0, count: 512)
    let sealer: TLSRecordProtection, opener: TLSRecordProtection

    init(suite: TLSCipherSuite, size: Int) {
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes, suite: suite).server
        let content = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        self.content = content
        sealer = TLSRecordProtection(keys: keys)
        opener = TLSRecordProtection(keys: keys)
        var record = [UInt8](repeating: 0, count: size + 22), first = sealer
        var span = record.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        _ = try! first.seal(content.span.bytes, type: .applicationData, into: &raw)
        sealed = record
    }

    @inline(never)
    func seal() -> Int {
        var protection = sealer, count = 0, output = output
        let content = content
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        for _ in 0..<10000 { count = try! protection.seal(content.span.bytes, type: .applicationData, into: &raw) }
        return count
    }

    @inline(never)
    func open() -> Int {
        var count = 0, output = output
        let sealed = sealed
        let record = sealed.span.bytes
        var span = output.mutableSpan
        var raw = MutableRawSpan(mutating: &span)
        for _ in 0..<10000 {
            // (Always the first record: a copy with its number.)
            var protection = opener
            count = try! protection.open(header: record.extracting(first: 5), body: record.extracting(droppingFirst: 5), into: &raw).count
        }
        return count
    }
}

/// 4 MB of records, sealed once, and an opener for them.
final class TLSOpenFixture {
    let plaintext = (0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    let records: [UInt8]
    var output: [UInt8]
    var opener: TLSRecordOpener

    init(suite: TLSCipherSuite) {
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes, suite: suite).server
        var sealer = TLSRecordSealer(keys: keys)
        var records = [UInt8](repeating: 0, count: (4 << 20) + (4 << 20) / 128)
        let plaintext = plaintext
        let count = records.withOutputRawSpan { span in
            _ = try! sealer.transform(plaintext.span.bytes, into: &span, flush: .flush)
            return span.byteCount
        }
        self.records = Array(records.prefix(count))
        output = [UInt8](repeating: 0, count: plaintext.count + (64 << 10))
        opener = TLSRecordOpener(keys: keys)
    }
}

/// Opens every record in `f.records` into `f.output` from sequence 0: the bytes opened.
@inline(never)
func tlsOpenAll(_ f: TLSOpenFixture) -> Int {
    f.opener.reset(sequence: 0)
    let records = f.records
    return f.output.withOutputRawSpan { span in
        let progress = try! f.opener.transform(records.span.bytes, into: &span, flush: .finish)
        precondition(progress.consumed == records.count)
        return span.byteCount
    }
}
