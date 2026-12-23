import Bytes
import BytesCrypto
import BytesQUIC
import BytesQUICTestSupport
import BytesTestSupport
import BytesTLSTestSupport
import Testing

private func expand(_ secret: TLSSecret, _ label: StaticString, _ count: Int) -> String {
    var output = [UInt8](repeating: 0, count: count)
    var span = output.mutableSpan
    var raw = MutableRawSpan(mutating: &span)
    secret.expandLabel(label, context: RawSpan(), into: &raw)
    return hex(output)
}

/// RFC 9001's Appendix A.
struct PacketProtectionTests {
    static let connectionID = hex("8394c8f03e515708")

    @Test func initialKeys() {
        let (client, server) = QUICInitialProtection.secrets(connectionID: Self.connectionID.span.bytes)
        #expect(hex([UInt8](copying: client.bytes)) == "c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea")
        #expect(expand(client, "quic key", 16) == "1f369613dd76d5467730efcbe3b1a22d")
        #expect(expand(client, "quic iv", 12) == "fa044b2f42a3fd3b46fb255c")
        #expect(expand(client, "quic hp", 16) == "9f50449e04a0e810283a1e9933adedd2")
        #expect(hex([UInt8](copying: server.bytes)) == "3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b")
        #expect(expand(server, "quic key", 16) == "cf3a5331653c364c88f0f379b6067e37")
        #expect(expand(server, "quic iv", 12) == "0ac1493ca1905853b0bba03e")
        #expect(expand(server, "quic hp", 16) == "c206b8d9b9f0f37644430b490eeaa314")
    }

    @Test func clientInitial() throws {
        let (client, _) = QUICInitialProtection.secrets(connectionID: Self.connectionID.span.bytes)
        var keys = QUICPacketKeys(secret: client), protection = QUICHeaderProtection(secret: client)
        let crypto = hex("060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e86804fe3a47f06a2b69484c00000413011302010000c000000010000e0000"
            + "0b6578616d706c652e636f6dff01000100000a00080006001d0017001800100007000504616c706e000500050100000000003300260024001d0020"
            + "9370b2c9caa47fbabaf4559fedba753de171fa71f50f1ce15d43e994ec74d748002b0003020304000d0010000e0403050306030203080408050806"
            + "002d00020101001c00024001003900320408ffffffffffffffff05048000ffff07048000ffff0801100104800075300901100f088394c8f03e5157"
            + "0806048000ffff")
        let payload = crypto + [UInt8](repeating: 0, count: 1162 - crypto.count)
        let header = hex("c300000001088394c8f03e5157080000449e")
        var packet = QUICTestServer.seal(payload, header: header, number: 2, keys: &keys, protection: &protection)
        #expect(packet.count == 1200)
        #expect(hex(packet.prefix(22 + 16)) == "c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11d242b123dc9b")
        #expect(hex(packet.suffix(16)) == "e221af44860018ab0856972e194cd934")
        #expect(protection.mask(sample: hex("d1b1c98dd7689fb8ec11d242b123dc9b").span.bytes) & 0xFF_FFFF_FFFF == 0x36EC_9A7B_43)
        // And back.
        let read = try #require(QUICTestServer.header(packet))
        #expect(read.type == .initial && read.numberOffset == 18 && read.end == 1200 && read.token.isEmpty)
        let first = QUICTestServer.unmask(&packet, numberOffset: read.numberOffset, expected: 0, protection: &protection)
        let opened = try #require(first)
        #expect(opened.number == 2 && opened.payload == 22)
        let whole = QUICTestServer.open(packet, header: 22, number: 2, keys: &keys)
        #expect(whole == payload)
        packet[600] ^= 1
        let damaged = QUICTestServer.open(packet, header: 22, number: 2, keys: &keys)
        #expect(damaged == nil)
    }

    @Test func serverInitial() throws {
        let (_, server) = QUICInitialProtection.secrets(connectionID: Self.connectionID.span.bytes)
        var keys = QUICPacketKeys(secret: server), protection = QUICHeaderProtection(secret: server)
        var packet = hex("cf000000010008f067a5502a4262b5004075c0d95a482cd0991cd25b0aac406a5816b6394100f37a1c69797554780bb38cc5a99f5ede4cf73c3ec2"
            + "493a1839b3dbcba3f6ea46c5b7684df3548e7ddeb9c3bf9c73cc3f3bded74b562bfb19fb84022f8ef4cdd93795d77d06edbb7aaf2f58891850abbd"
            + "ca3d20398c276456cbc42158407dd074ee")
        let header = try #require(QUICTestServer.header(packet))
        #expect(header.type == .initial && header.destination.isEmpty && header.end == packet.count)
        #expect(hex(header.source) == "f067a5502a4262b5")
        let first = QUICTestServer.unmask(&packet, numberOffset: header.numberOffset, expected: 0, protection: &protection)
        let opened = try #require(first)
        #expect(opened.number == 1 && hex(packet.prefix(opened.payload)) == "c1000000010008f067a5502a4262b50040750001")
        let decrypted = QUICTestServer.open(packet, header: opened.payload, number: 1, keys: &keys)
        let payload = try #require(decrypted)
        #expect(hex(payload.prefix(12)) == "02000000000600405a020000" && payload.count == 99)
    }

    @Test func retryTag() {
        let packet = QUICTestServer.retry(originalDestination: Self.connectionID, source: hex("f067a5502a4262b5"), token: Array("token".utf8))
        // (The document's packet has the unused bits set: 0xff.)
        let pseudo = [8] + Self.connectionID + hex("ff000000010008f067a5502a4262b5746f6b656e")
        #expect(hex(QUICInitialProtection.retryTag(pseudoPacket: pseudo.span.bytes).bytes) == "04a265ba2eff4d829058fb3f0f2496ba")
        #expect(packet.count == 20 + 16)
    }

    @Test func chaCha20ShortHeader() {
        let secret = TLSSecret(hex("9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b").span.bytes, suite: .chaCha20Poly1305SHA256)
        #expect(expand(secret, "quic key", 32) == "c6d98ff3441c3fe1b2182094f69caa2ed4b716b65488960a7a984979fb23e1c8")
        #expect(expand(secret, "quic iv", 12) == "e0459b3474bdd0e44a41c144")
        #expect(expand(secret, "quic hp", 32) == "25a282b9e82f06f21f488917a4fc8f1b73573685608597d0efcb076b0ab7a7a4")
        #expect(hex([UInt8](copying: secret.quicUpdated.bytes)) == "1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9")
        var keys = QUICPacketKeys(secret: secret), protection = QUICHeaderProtection(secret: secret)
        #expect(hex(keys.nonce(654_360_564).bytes) == "e0459b3474bdd0e46d417eb0")
        let header = hex("4200bff4")
        var packet = header + [0x01]
        let tag = packet.withUnsafeMutableBytes { bytes in
            var body = MutableRawSpan(_unsafeStart: bytes.baseAddress! + 4, byteCount: 1)
            return keys.seal(&body, number: 654_360_564, header: header.span.bytes)
        }
        packet += tag.bytes
        #expect(hex(packet) == "4200bff4655e5cd55c41f69080575d7999c25a5bfb")
        let mask = protection.mask(sample: packet.span.bytes.extracting(5..<21))
        #expect(mask & 0xFF_FFFF_FFFF == 0x03_7DFE_FEAE)
        packet = hex("4cfe4189655e5cd55c41f69080575d7999c25a5bfb")
        let opened = QUICTestServer.unmask(&packet, numberOffset: 1, expected: 654_360_564, protection: &protection)
        #expect(opened?.number == 654_360_564 && opened?.payload == 4)
    }

    /// RFC 9000's A.2 and A.3, and the ends of the window.
    @Test func packetNumbers() {
        #expect(QUICPacket.numberByteCount(0xAC5C02, unacknowledged: 0xABE8B3 + 1) == 2)
        #expect(QUICPacket.numberByteCount(0xACE8FE, unacknowledged: 0xABE8B3 + 1) == 3)
        #expect(QUICPacket.numberByteCount(0, unacknowledged: 0) == 1)
        #expect(QUICPacket.numberByteCount(127, unacknowledged: 0) == 2)
        #expect(QUICPacket.decodeNumber(0x9B32, byteCount: 2, expected: 0xA82F30EA + 1) == 0xA82F9B32)
        var random = SplitMix64(seed: 7)
        for _ in 0..<2000 {
            let acknowledged = random.next() >> (2 + random.next() % 60), ahead = random.next() >> (34 + random.next() % 30)
            let number = min(acknowledged + ahead, (1 << 62) - 1)
            let count = QUICPacket.numberByteCount(number, unacknowledged: acknowledged)
            guard (number - acknowledged + 1) * 2 < 1 << 32 else { continue }
            let truncated = number & (1 << UInt64(8 * count) - 1)
            // The receiver has everything up to any point between.
            let received = acknowledged + random.next() % (number - acknowledged + 1)
            #expect(QUICPacket.decodeNumber(truncated, byteCount: count, expected: received) == number)
        }
    }
}
