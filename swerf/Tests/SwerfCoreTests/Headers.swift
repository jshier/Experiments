import SwerfCore

extension DatagramHeader {
    static func write(_ number: Int, sent: UInt64, uses64Bits: Bool, to datagram: inout [UInt8]) {
        var span = datagram.mutableSpan
        var bytes = span.mutableBytes
        write(number, sent: sent, uses64Bits: uses64Bits, to: &bytes)
    }

    static func read(_ datagram: [UInt8], uses64Bits: Bool) -> (number: Int, sent: UInt64)? { read(datagram.span.bytes, uses64Bits: uses64Bits) }
}
