internal import Bytes

/// ICMPv6's messages, and what they say.
enum ControlMessage6 {
    static let request: UInt8 = 128, reply: UInt8 = 129
    /// The size of IPv6's header.
    static let packetHeaderByteCount = 40
    /// Errors' types; what's above says something else than that a packet didn't get there.
    static let errors: ClosedRange<UInt8> = 1...127

    /// How long an extension header is, and what comes after it.
    ///
    /// - Returns: `nil` if `kind` isn't one of those, or if not even 8 bytes are left of it.
    static func extensionHeader(_ kind: UInt8, at offset: Int, in packet: borrowing RawSpan) -> (name: StaticString, byteCount: Int, next: UInt8)? {
        guard packet.byteCount - offset >= 8 else { return nil }
        let next = packet.byte(at: offset), length = Int(packet.byte(at: offset + 1))
        return switch kind {
        case 0: ("HBH ", (length + 1) * 8, next)
        case 43: ("RTHDR ", (length + 1) * 8, next)
        case 44: ("FRAG ", 8, next)
        case 51: ("AH ", (length + 2) * 4, next)
        case 60: ("DSTOPT ", (length + 1) * 8, next)
        default: nil
        }
    }

    /// Whether an error has the beginning of an echo request to an address.
    ///
    /// - Parameter identifier: As it's in the packet, its first byte the lower.
    static func isError(_ message: borrowing RawSpan, aboutRequestTo destination: IPAddress, identifier: UInt16) -> Bool {
        guard errors.contains(message.byte(at: 0)), message.byteCount >= 8 + packetHeaderByteCount + 8 else { return false }
        let packet = message.extracting(8...)
        guard packet.byte(at: 0) >> 4 == 6, let address = IPAddress(bytes: packet.extracting(24..<40)), onLink(address) == onLink(destination) else { return false }
        var kind = packet.byte(at: 6), offset = packetHeaderByteCount
        while let header = extensionHeader(kind, at: offset, in: packet) {
            // (Of a packet in parts only the first has the request's header.)
            if kind == 44, packet.integer(at: offset + 2, byteCount: 2, .bigEndian) & 0xFFF8 != 0 { return false }
            (kind, offset) = (header.next, offset + header.byteCount)
        }
        return kind == 58 && packet.byteCount - offset >= 8 && packet.byte(at: offset) == request && packet.integer(at: offset + 4, byteCount: 2, .littleEndian) == UInt64(identifier)
    }

    /// Without the interface's number, which BSD's systems keep in the third and fourth byte of an address that counts on one link, and may leave there.
    private static func onLink(_ address: IPAddress) -> UInt128 {
        let isLocal = address.value >> 118 == 0xFE80 >> 6 || address.value >> 120 == 0xFF && (1...2).contains(address.value >> 112 & 0xF)
        return isLocal ? address.value & ~(0xFFFF << 96) : address.value
    }
}

extension [UInt8] {
    /// What an ICMPv6 message that isn't an answer says, as ping6 has it, with its line's end where a packet's header follows.
    mutating func append(controlMessage6 message: borrowing RawSpan) {
        let code = message.byte(at: 1)
        func number(_ message: borrowing RawSpan) -> UInt32 { UInt32(message.integer(at: 4, byteCount: 4, .bigEndian)) }
        func appendBadCode(_ text: StaticString, _ output: inout [UInt8]) {
            output.append(ascii: text)
            output.append(asciiDecimal: Int(code))
        }
        switch message.byte(at: 0) {
        case 1:
            switch code {
            case 0: append(ascii: "No Route to Destination")
            case 1: append(ascii: "Destination Administratively Unreachable")
            case 2: append(ascii: "Destination Unreachable Beyond Scope")
            case 3: append(ascii: "Destination Host Unreachable")
            case 4: append(ascii: "Destination Port Unreachable")
            default: appendBadCode("Destination Unreachable, Bad Code: ", &self)
            }
        case 2:
            append(ascii: "Packet too big mtu = ")
            // (As C has it: an `int`.)
            append(asciiDecimal: Int(Int32(bitPattern: number(message))))
        case 3:
            switch code {
            case 0: append(ascii: "Time to live exceeded")
            case 1: append(ascii: "Frag reassembly time exceeded")
            default: appendBadCode("Time exceeded, Bad Code: ", &self)
            }
        case 4:
            append(ascii: "Parameter problem: ")
            switch code {
            case 0: append(ascii: "Erroneous Header ")
            case 1: append(ascii: "Unknown Nextheader ")
            case 2: append(ascii: "Unrecognized Option ")
            default:
                appendBadCode("Bad code(", &self)
                append(ascii: ") ")
            }
            append(ascii: "pointer = 0x")
            append(hexadecimal: number(message), width: 2)
        case 128: return append(ascii: "Echo Request")
        case 129: return append(ascii: "Echo Reply")
        case 130: return append(ascii: "Listener Query")
        case 131: return append(ascii: "Listener Report")
        case 132: return append(ascii: "Listener Done")
        case 133: return append(ascii: "Router Solicitation")
        case 134: return append(ascii: "Router Advertisement")
        case 135: return append(ascii: "Neighbor Solicitation")
        case 136: return append(ascii: "Neighbor Advertisement")
        case 137:
            append(ascii: "Redirect\n")
            guard let target = message.address(at: 8), let destination = message.address(at: 24) else { return }
            append(ascii: "Destination: ")
            append(destination)
            append(ascii: " New Target: ")
            return append(target)
        case 139: return append(ascii: "Node Information Query")
        case 140: return append(ascii: "Node Information Reply")
        case let type:
            append(ascii: "Bad ICMP type: ")
            return append(asciiDecimal: Int(type))
        }
        append(ascii: "\n")
        append(returnedPacket6: message.extracting(8...))
    }

    /// The IPv6 header that came back in an error, and what followed it; as much of it as there is.
    private mutating func append(returnedPacket6 packet: borrowing RawSpan) {
        guard let source = packet.address(at: 8), let destination = packet.address(at: 24) else { return append(ascii: "IP6...\n") }
        let start = UInt32(packet.integer(at: 0, byteCount: 4, .bigEndian))
        append(ascii: "Vr TC  Flow Plen Nxt Hlim\n ")
        append(hexadecimal: start >> 28)
        append(ascii: " ")
        append(hexadecimal: start >> 20 & 0xFF, width: 2)
        append(ascii: " ")
        append(hexadecimal: start & 0xF_FFFF, width: 5)
        append(ascii: " ")
        append(hexadecimal: UInt32(packet.integer(at: 4, byteCount: 2, .bigEndian)), width: 4)
        append(ascii: "  ")
        append(hexadecimal: UInt32(packet.byte(at: 6)), width: 2)
        append(ascii: "   ")
        append(hexadecimal: UInt32(packet.byte(at: 7)), width: 2)
        append(ascii: "\n")
        append(source)
        append(ascii: "->")
        append(destination)
        append(ascii: "\n")

        var kind = packet.byte(at: 6), offset = ControlMessage6.packetHeaderByteCount
        while let header = ControlMessage6.extensionHeader(kind, at: offset, in: packet) {
            append(ascii: header.name)
            (kind, offset) = (header.next, offset + header.byteCount)
        }
        guard packet.byteCount - offset >= 8 else { return append(ascii: "...\n") }
        switch kind {
        case 58:
            append(ascii: "ICMP6: type = ")
            append(asciiDecimal: Int(packet.byte(at: offset)))
            append(ascii: ", code = ")
            append(asciiDecimal: Int(packet.byte(at: offset + 1)))
        case 50: append(ascii: "ESP")
        case 6, 17:
            append(ascii: kind == 6 ? "TCP: from port " : "UDP: from port ")
            append(asciiDecimal: Int(packet.integer(at: offset, byteCount: 2, .bigEndian)))
            append(ascii: ", to port ")
            append(asciiDecimal: Int(packet.integer(at: offset + 2, byteCount: 2, .bigEndian)))
            append(ascii: " (decimal)")
        default:
            append(ascii: "Unknown Header(")
            append(asciiDecimal: Int(kind))
            append(ascii: ")")
        }
        append(ascii: "\n")
    }
}

private extension RawSpan {
    /// An IPv6 address; `nil` if it isn't all there.
    func address(at offset: Int) -> IPAddress? { byteCount >= offset + 16 ? IPAddress(bytes: extracting(offset..<(offset + 16))) : nil }
}
