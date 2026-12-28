import BytesQUIC
import Testing

/// What there are many of takes no more memory than it needs: a field in the wrong place costs 8 bytes, or 16.
struct LayoutTests {
    @Test func strides() {
        #expect(MemoryLayout<SentPacket>.stride == 32)
        #expect(MemoryLayout<QUICStream>.stride == 288)
        #expect(MemoryLayout<PeerConnectionID>.stride == 64)
        #if HardwareCrypto && !Portable
        // (The portable ciphers' keys are larger.)
        #expect(MemoryLayout<QUICClientConnection>.stride <= 3648)
        #endif
    }

    /// Each of a packet's marks is its own.
    @Test func marks() {
        for isAckEliciting in [true, false] {
            for isSizeProbe in [true, false] {
                var packet = SentPacket(number: 1, time: 2, firstFrame: 3, frameCount: 4, byteCount: 5, isAckEliciting: isAckEliciting, isSizeProbe: isSizeProbe)
                #expect(packet.isOutstanding && !packet.isRepeated)
                packet.isRepeated = true
                packet.isOutstanding = false
                #expect(!packet.isOutstanding && packet.isRepeated && packet.isAckEliciting == isAckEliciting && packet.isSizeProbe == isSizeProbe)
                packet.isRepeated = false
                packet.isOutstanding = true
                #expect(packet.isOutstanding && !packet.isRepeated && packet.isAckEliciting == isAckEliciting && packet.isSizeProbe == isSizeProbe)
            }
        }
        #expect(!SentPacket.none.isOutstanding && !SentPacket.none.isAckEliciting)
    }
}
