import Bytes
import BytesCrypto
import BytesQUIC
import Testing

/// The keys of a packet number space in memory that outlives it: gone when they're dropped, and when it is.
@Suite struct SecretClearingTests {
    /// The words of `value` that are in `space`, but for those that `other`, the same made from another secret, has too: constants, and what pads it.
    private static func count<Value: BitwiseCopyable>(of value: Value, notIn other: Value, in space: UnsafeMutablePointer<PacketSpace>) -> Int {
        let bytes = UnsafeRawBufferPointer(start: space, count: MemoryLayout<PacketSpace>.size)
        func words(_ value: Value) -> Set<UInt64> {
            withUnsafeBytes(of: value) { bytes in Set((0..<(bytes.count / 8)).map { bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }) }
        }
        let secret = words(value).subtracting(words(other)).filter { $0 > 0xFFFF }
        precondition(!secret.isEmpty)
        return (0...(bytes.count - 8)).count { secret.contains(bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self)) }
    }

    @Test(arguments: [TLSCipherSuite.aes128GCMSHA256, .aes256GCMSHA384, .chaCha20Poly1305SHA256]) func packetSpace(_ suite: TLSCipherSuite) {
        let bytes = [UInt8](0..<UInt8(suite.hashByteCount)), others = bytes.map { $0 ^ 0x5A }
        let receive = TLSSecret(bytes.span.bytes, suite: suite), send = TLSSecret(others.span.bytes, suite: suite)
        let receiveKeys = QUICPacketKeys(secret: receive), receiveHeader = QUICHeaderProtection(secret: receive)
        let sendKeys = QUICPacketKeys(secret: send), sendHeader = QUICHeaderProtection(secret: send)
        let space = UnsafeMutablePointer<PacketSpace>.allocate(capacity: 1)
        defer { space.deallocate() }
        func found() -> [Bool] {
            [
                Self.count(of: receiveKeys, notIn: sendKeys, in: space), Self.count(of: receiveHeader, notIn: sendHeader, in: space),
                Self.count(of: sendKeys, notIn: receiveKeys, in: space), Self.count(of: sendHeader, notIn: receiveHeader, in: space),
            ].map { $0 > 0 }
        }
        space.initialize(to: PacketSpace())
        #expect(found() == [false, false, false, false])
        space.pointee.setKeys(receive: receive, send: send)
        #expect(found() == [true, true, true, true])
        space.pointee.dropReceiveKeys()
        #expect(found() == [false, false, true, true])
        space.deinitialize(count: 1)
        #expect(found() == [false, false, false, false])
        space.initialize(to: PacketSpace())
        space.pointee.setKeys(receive: receive, send: send)
        _ = space.pointee.discard()
        #expect(found() == [false, false, false, false])
        space.deinitialize(count: 1)
    }
}
