import Bytes
public import BytesCrypto

/// One record of a few bytes, sealed and opened again and again.
public final class SmallRecordFixture {
    let content: [UInt8], sealed: [UInt8]
    let output = [UInt8](repeating: 0, count: 512)
    let sealer: TLSRecordProtection, opener: TLSRecordProtection

    public init(suite: TLSCipherSuite, size: Int) {
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes, suite: suite).server
        let content = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        self.content = content
        sealer = TLSRecordProtection(keys: keys)
        opener = TLSRecordProtection(keys: keys)
        var record = [UInt8](repeating: 0, count: size + 22), first = sealer
        var raw = record.mutableBytes
        _ = try! first.seal(content.span.bytes, type: .applicationData, into: &raw)
        sealed = record
    }

    @inline(never)
    public func seal() -> Int {
        var protection = sealer, count = 0, output = output
        let content = content
        var raw = output.mutableBytes
        for _ in 0..<10000 { count = try! protection.seal(content.span.bytes, type: .applicationData, into: &raw) }
        return count
    }

    @inline(never)
    public func open() -> Int {
        var count = 0, output = output
        let sealed = sealed
        let record = sealed.span.bytes
        var raw = output.mutableBytes
        for _ in 0..<10000 {
            // (Always the first record: a copy with its number.)
            var protection = opener
            count = try! protection.open(header: record.extracting(first: 5), body: record.extracting(droppingFirst: 5), into: &raw).count
        }
        return count
    }
}

/// 4 MB of records, sealed once, and an opener for them.
public final class TLSOpenFixture {
    public let plaintext = (0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    let records: [UInt8]
    public var output: [UInt8]
    var opener: TLSRecordOpener

    public init(suite: TLSCipherSuite) {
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
public func tlsOpenAll(_ f: TLSOpenFixture) -> Int {
    f.opener.reset(sequence: 0)
    let records = f.records
    return f.output.withOutputRawSpan { span in
        let progress = try! f.opener.transform(records.span.bytes, into: &span, flush: .finish)
        precondition(progress.consumed == records.count)
        return span.byteCount
    }
}

/// TLS records sealed and opened again, each iteration: the gates' content, in records.
public final class TLSRoundTripFixture {
    public let plaintext: [UInt8]
    var records: [UInt8]
    public var output: [UInt8]
    var sealer: TLSRecordSealer
    var opener: TLSRecordOpener

    public init(plaintext: [UInt8]) {
        self.plaintext = plaintext
        let keys = TLSKeySchedule.applicationKeys(sharedSecret: [UInt8](repeating: 3, count: 32).span.bytes, suite: .aes128GCMSHA256).server
        sealer = TLSRecordSealer(keys: keys)
        opener = TLSRecordOpener(keys: keys)
        records = [UInt8](repeating: 0, count: plaintext.count + plaintext.count / 128 + 1024)
        output = [UInt8](repeating: 0, count: plaintext.count + (64 << 10))
    }
}

/// Seals the plaintext into records (one lane), then opens them from the sealer's sequence number: the bytes opened.
@inline(never)
public func tlsRoundTrip(_ f: TLSRoundTripFixture) -> Int {
    let start = f.sealer.sequence
    let plaintext = f.plaintext
    let sealed = f.records.withOutputRawSpan { span in
        _ = try! f.sealer.transform(plaintext.span.bytes, into: &span, flush: .flush)
        return span.byteCount
    }
    f.opener.reset(sequence: start)
    let records = f.records
    return f.output.withOutputRawSpan { span in
        _ = try! f.opener.transform(records.span.bytes.extracting(first: sealed), into: &span, flush: .finish)
        return span.byteCount
    }
}
