internal import Bytes
internal import BytesBase64
package import BytesCrypto

/// The certificates a client trusts: roots, usually, and any other certificate trusted by itself (an intermediate, or a
/// server's own self-signed one), as curl trusts what its `--cacert` file holds.
///
/// ```swift
/// var store = try TrustStore(pem: bundle)      // the bytes of /etc/ssl/cert.pem, say
/// try store.add(pem: more)
/// ```
///
/// Adding a bundle decodes only the first few hundred bytes of each certificate, for its subject: a certificate is decoded
/// whole and parsed when a chain names it. So one malformed further on is found then, and isn't trusted.
public struct TrustStore: Sendable {
    /// Certificates as they were given: PEM text, or DER end to end.
    struct Bundle {
        var bytes: [UInt8]
        var isPEM: Bool
    }

    /// Where one certificate is: its Base64 or DER in a bundle, and a hash of its subject.
    struct Entry {
        var subjectHash: UInt64
        var bundle: Int
        var range: Range<Int>
    }

    private var bundles: [Bundle] = []
    private var entries: [Entry] = []

    /// An empty store: nothing is trusted.
    public init() {}

    /// The certificates of a PEM bundle, which is copied.
    ///
    /// - Parameter text: The text's bytes, as ``add(pem:)-(RawSpan)`` takes them.
    /// - Throws: What ``add(pem:)-(RawSpan)`` throws.
    public init(pem text: RawSpan) throws(CertificateError) { try add(pem: text) }

    /// The certificates of a PEM bundle, kept without a copy.
    ///
    /// - Parameter text: The text's bytes, as ``add(pem:)-(RawSpan)`` takes them.
    /// - Throws: What ``add(pem:)-(RawSpan)`` throws.
    // swiftformat:disable:next spaceAroundBrackets
    public init(pem text: consuming [UInt8]) throws(CertificateError) { try add(pem: text) }

    /// Certificates given as DER, one array each.
    ///
    /// - Parameter certificates: The certificates' DER.
    /// - Throws: ``CertificateError/malformed`` if one doesn't parse.
    public init(der certificates: [[UInt8]]) throws(CertificateError) { try add(der: certificates) }

    /// How many certificates the store holds, repeated ones included.
    public var count: Int { entries.count }

    /// Adds the certificates of a PEM bundle: every `CERTIFICATE` block, whatever text is between them. Blocks with other
    /// labels are skipped.
    ///
    /// - Parameter text: The text's bytes.
    /// - Throws: ``CertificateError/malformed`` if there's no certificate, or a block has no end line, or its start isn't a
    ///   certificate's. Nothing is added then.
    public mutating func add(pem text: RawSpan) throws(CertificateError) {
        try add(pem: [UInt8](copying: text))
    }

    /// Adds the certificates of a PEM bundle, kept without a copy, as ``add(pem:)-(RawSpan)``.
    ///
    /// - Parameter text: The text's bytes.
    /// - Throws: What ``add(pem:)-(RawSpan)`` throws.
    public mutating func add(pem text: consuming [UInt8]) throws(CertificateError) {
        let found = try Self.index(text.span.bytes, bundle: bundles.count)
        guard !found.isEmpty else { throw .malformed }
        entries.append(contentsOf: found)
        bundles.append(Bundle(bytes: text, isPEM: true))
    }

    /// Adds certificates given as DER, one array each.
    ///
    /// - Parameter certificates: The certificates' DER.
    /// - Throws: ``CertificateError/malformed`` if one doesn't parse. Nothing is added then.
    public mutating func add(der certificates: [[UInt8]]) throws(CertificateError) {
        var bytes: [UInt8] = [], added: [Entry] = []
        bytes.reserveCapacity(certificates.reduce(0) { $0 + $1.count })
        for certificate in certificates {
            let start = bytes.count
            do throws(BytesError) {
                let parsed = try X509Certificate(derEncoded: certificate.span.bytes)
                added.append(Entry(subjectHash: Self.hash(parsed.subject.der), bundle: bundles.count, range: start..<(start + certificate.count)))
            } catch {
                throw .malformed
            }
            bytes.append(contentsOf: certificate)
        }
        entries.append(contentsOf: added)
        bundles.append(Bundle(bytes: bytes, isPEM: false))
    }

    // MARK: - Finding certificates

    /// The DER of the next certificate whose subject may be `subject` (a `Name` element), searching from entry `index`,
    /// which moves past it; nil after the last. The hashes are equal: the caller compares the names.
    func nextCertificate(subjectHash: UInt64, from index: inout Int) -> [UInt8]? {
        while index < entries.count {
            let entry = entries[index]
            index += 1
            if entry.subjectHash == subjectHash, let der = der(entry) { return der }
        }
        return nil
    }

    /// The DER of entry `index`, one ``nextCertificate(subjectHash:from:)`` moved past; nil if it doesn't decode.
    func certificate(at index: Int) -> [UInt8]? { der(entries[index]) }

    /// Whether the store holds exactly this certificate.
    package func contains(_ certificate: borrowing X509Certificate) -> Bool {
        let hash = Self.hash(certificate.subject.der)
        var index = 0
        while let der = nextCertificate(subjectHash: hash, from: &index) {
            if der.span.bytes.bytesEqual(certificate.der) { return true }
        }
        return false
    }

    /// An entry's DER; nil if its Base64 is malformed.
    private func der(_ entry: Entry) -> [UInt8]? {
        let bundle = bundles[entry.bundle]
        let bytes = bundle.bytes.span.bytes.extracting(entry.range)
        if bundle.isPEM { return try? PEM.decodeBase64(bytes) }
        return [UInt8](copying: bytes)
    }

    /// A hash of a name's DER, to choose which certificates to decode: names are compared after it, so it needs no secret.
    static func hash(_ name: RawSpan) -> UInt64 {
        var value = UInt64(truncatingIfNeeded: name.byteCount)
        var offset = 0
        while offset < name.byteCount {
            let count = min(8, name.byteCount &- offset)
            let product = (value ^ name.integer(at: offset, byteCount: count, .littleEndian)).multipliedFullWidth(by: 0x9E37_79B9_7F4A_7C15)
            value = product.high ^ product.low &+ 1
            offset &+= 8
        }
        return value
    }

    // MARK: - Indexing PEM

    /// The certificates in `text`, each block's place and its subject's hash.
    private static func index(_ text: RawSpan, bundle: Int) throws(CertificateError) -> [Entry] {
        let begin: Byte11 = "-----BEGIN ", label: Byte16 = "CERTIFICATE-----"
        var entries: [Entry] = []
        entries.reserveCapacity(text.byteCount / 2048)
        var head = InlineArray<384, UInt8>(repeating: 0)
        var offset = 0
        while let start = text.firstByteOffset(of: begin, from: offset) {
            offset = start + Byte11.byteCount
            guard text.hasBytes(label, at: offset) else { continue } // Another label.
            offset += Byte16.byteCount
            let body = offset
            // The first eight lines of 64 characters hold most certificates' subjects.
            var hash: UInt64?
            var end = body
            if text.byteCount - body >= 1 + 8 * 65, let count = Self.decode(text.extracting(body..<(body + 1 + 8 * 65)), into: &head) {
                let der = head.span.bytes.extracting(first: count)
                if let subject = Self.subject(in: der) { hash = Self.hash(der.extracting(subject)) }
                // The certificate's own length says where its Base64 in such lines ends.
                if let certificate = Self.header(der, at: 0) {
                    let characters = Base64.encodedByteCount(of: certificate.end)
                    end = body + 1 + characters + (characters + 63) / 64
                }
            }
            if !text.hasEndLine(at: end) {
                // Lines of another length, or something else: the next end line, which must be a certificate's.
                guard let next = text.firstByteOffset(of: "-----END " as Byte9, from: body), text.hasEndLine(at: next) else { throw .malformed }
                end = next
            }
            if hash == nil {
                guard let der = try? PEM.decodeBase64(text.extracting(body..<end)), let subject = Self.subject(in: der.span.bytes) else {
                    throw .malformed
                }
                hash = Self.hash(der.span.bytes.extracting(subject))
            }
            guard let hash else { throw .malformed }
            entries.append(Entry(subjectHash: hash, bundle: bundle, range: body..<end))
            offset = end + 25 // "-----END CERTIFICATE-----"
        }
        return entries
    }

    /// Decodes eight lines of 64 characters, which `text` holds after a line feed, into `head`: how many bytes, or nil if
    /// they aren't that. (Gathered here first: Base64's own skipping of whitespace, for lines of any length, took twice the
    /// instructions.)
    private static func decode(_ text: RawSpan, into head: inout InlineArray<384, UInt8>) -> Int? {
        var characters = InlineArray<512, UInt8>(repeating: 0)
        var gathered = characters.mutableSpan
        guard text.byte(at: 0) == UInt8(ascii: "\n") else { return nil }
        for line in 0..<8 {
            let start = 1 + 65 * line
            guard text.byte(at: start + 64) == UInt8(ascii: "\n") else { return nil }
            gathered.copyBytes(from: text.extracting(start..<(start + 64)), toByteOffset: 64 * line)
        }
        var span = head.mutableSpan
        var writer = AlignedBytesWriter(&span)
        do throws(LocatedBytesError) {
            try Base64.decode(characters.span.bytes, into: &writer)
        } catch {
            return nil
        }
        return writer.byteCount
    }

    /// Where the element at `offset` has its contents and its end, which may be past `der`'s; nil if its header is malformed
    /// or not all there.
    private static func header(_ der: RawSpan, at offset: Int) -> (tag: UInt8, contents: Int, end: Int)? {
        guard offset >= 0, offset < der.byteCount else { return nil }
        let (length, count) = DERLength().decode(der, at: offset + 1)
        guard count > 0 else { return nil }
        let contents = offset + 1 + count
        return (der.byte(at: offset), contents, contents + Int(length)) // A length is below 2³².
    }

    /// The subject's place in a certificate, which may be cut short after it: the `Name` element. Nil if it isn't all there,
    /// or what comes before it isn't a certificate's. (Only finds a certificate: whatever is found is parsed strictly.)
    static func subject(in der: RawSpan) -> Range<Int>? {
        guard let certificate = header(der, at: 0), certificate.tag == ASN1Tag.sequence.rawValue,
              let fields = header(der, at: certificate.contents), fields.tag == ASN1Tag.sequence.rawValue,
              var field = header(der, at: fields.contents) else { return nil }
        var start = fields.contents
        if field.tag == ASN1Tag.contextSpecific(0, constructed: true).rawValue {
            start = field.end
            guard let serial = header(der, at: start) else { return nil }
            field = serial
        }
        // The serial number, then the signature algorithm, issuer, and validity before the subject.
        guard field.tag == ASN1Tag.integer.rawValue else { return nil }
        for _ in 0..<4 {
            start = field.end
            guard let next = header(der, at: start), next.tag == ASN1Tag.sequence.rawValue else { return nil }
            field = next
        }
        guard field.end <= der.byteCount else { return nil }
        return start..<field.end
    }
}

private extension RawSpan {
    /// Whether the bytes at `offset` are `bytes`; false if they'd go past the end.
    func hasBytes(_ bytes: Byte16, at offset: Int) -> Bool {
        guard offset >= 0, byteCount - offset >= Byte16.byteCount else { return false }
        return extracting(offset..<(offset + Byte16.byteCount)).hasPrefix(bytes)
    }

    /// Whether a certificate's end line starts at `offset`.
    func hasEndLine(at offset: Int) -> Bool {
        hasBytes("-----END CERTIFI", at: offset) && hasBytes("CERTIFICATE-----", at: offset + 9)
    }
}
