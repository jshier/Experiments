#if HardwareCrypto && !Portable
import BytesTLS
import Testing

/// A connection's fields are in the order that takes the least room. (With the keys the instructions take: the portable ciphers' are larger.)
struct TLSLayoutTests {
    @Test func size() { #expect(MemoryLayout<TLSClientConnection>.stride <= 1872) }
}
#endif
