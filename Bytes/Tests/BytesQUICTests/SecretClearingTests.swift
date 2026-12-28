import Bytes
import BytesCrypto
import BytesQUIC
import Testing

/// The keys of a packet number space in memory that outlives it: gone when they're dropped, and when it is.
@Suite struct SecretClearingTests {
    /// The pieces of 16 bytes of `value` that are in `space`, but for those that `other`, the same made from another secret, has too: constants, and what pads it.
    ///
    /// (Not of 8: a bitsliced cipher's round keys have only 16 bits in each, spread out, and one key's are found in another's by chance.)
    private static func count<Value: BitwiseCopyable>(of value: Value, notIn other: Value, in space: UnsafeMutablePointer<PacketSpace>, isOver: Bool) -> Int {
        func pieces(_ value: Value) -> Set<UInt128> {
            withUnsafeBytes(of: value) { bytes in Set((0..<(bytes.count / 8 - 1)).map { bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt128.self) }) }
        }
        let secret = pieces(value).subtracting(pieces(other)).filter { $0 >> 64 > 0xFFFF && UInt64(truncatingIfNeeded: $0) > 0xFFFF }
        precondition(!secret.isEmpty)
        // (After its end only what it was in itself: the contents' memory is freed.)
        let places = [UnsafeRawBufferPointer(start: space, count: MemoryLayout<PacketSpace>.size)] + (isOver ? [] : [space.pointee.contents.memory])
        return places.filter { !$0.isEmpty }.reduce(0) { count, bytes in
            count + (0...(bytes.count - 16)).count { secret.contains(bytes.loadUnaligned(fromByteOffset: $0, as: UInt128.self)) }
        }
    }

    @Test(arguments: [TLSCipherSuite.aes128GCMSHA256, .aes256GCMSHA384, .chaCha20Poly1305SHA256]) func packetSpace(_ suite: TLSCipherSuite) {
        let bytes = [UInt8](0..<UInt8(suite.hashByteCount)), others = bytes.map { $0 ^ 0x5A }
        let receive = TLSSecret(bytes.span.bytes, suite: suite), send = TLSSecret(others.span.bytes, suite: suite)
        let receiveKeys = QUICPacketKeys(secret: receive), receiveHeader = QUICHeaderProtection(secret: receive)
        let sendKeys = QUICPacketKeys(secret: send), sendHeader = QUICHeaderProtection(secret: send)
        let space = UnsafeMutablePointer<PacketSpace>.allocate(capacity: 1)
        defer { space.deallocate() }
        func found(isOver: Bool = false) -> [Bool] {
            [
                Self.count(of: receiveKeys, notIn: sendKeys, in: space, isOver: isOver), Self.count(of: receiveHeader, notIn: sendHeader, in: space, isOver: isOver),
                Self.count(of: sendKeys, notIn: receiveKeys, in: space, isOver: isOver), Self.count(of: sendHeader, notIn: receiveHeader, in: space, isOver: isOver),
            ].map { $0 > 0 }
        }
        space.initialize(to: PacketSpace())
        #expect(found() == [false, false, false, false])
        space.pointee.setKeys(receive: receive, send: send)
        #expect(found() == [true, true, true, true])
        space.pointee.dropReceiveKeys()
        #expect(found() == [false, false, true, true])
        space.deinitialize(count: 1)
        #expect(found(isOver: true) == [false, false, false, false])
        space.initialize(to: PacketSpace())
        space.pointee.setKeys(receive: receive, send: send)
        _ = space.pointee.discard()
        #expect(space.pointee.isDiscarded && space.pointee.contents.memory.isEmpty)
        #expect(found() == [false, false, false, false])
        space.deinitialize(count: 1)
    }
}
