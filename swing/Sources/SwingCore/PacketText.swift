internal import Bytes

/// Pieces of ping's lines.
extension [UInt8] {
    /// `1.2.3.4`.
    package mutating func append(address: UInt32) {
        for index in 0..<4 {
            if index > 0 { append(0x2E) }
            append(asciiDecimal: Int(address >> (24 - 8 * index) & 0xFF))
        }
    }

    /// C's `%x` with a width, zeros in front.
    mutating func append(hexadecimal value: UInt32, width: Int = 1) {
        var digitCount = width
        while digitCount < 8, value >> (4 * digitCount) != 0 { digitCount += 1 }
        for index in (0..<digitCount).reversed() {
            let digit = UInt8(value >> (4 * index) & 0xF)
            append(digit < 10 ? 0x30 + digit : 0x57 + digit)
        }
    }

    /// A byte of a dump of sixteen in a line.
    mutating func append(dumped byte: UInt8, at index: Int) {
        if index % 16 == 0 { append(ascii: "\n\t") }
        if byte < 16 { append(0x20) }
        append(hexadecimal: UInt32(byte))
        append(0x20)
    }

    /// `HH:MM:SS`.
    mutating func append(clock seconds: Int) {
        append(asciiDecimal: seconds / 3600, minimumWidth: 2)
        append(0x3A)
        append(asciiDecimal: seconds % 3600 / 60, minimumWidth: 2)
        append(0x3A)
        append(asciiDecimal: seconds % 60, minimumWidth: 2)
    }

    /// Milliseconds since midnight, as another machine says: any number. (ping has room for nine characters.)
    mutating func append(networkTime milliseconds: UInt32) {
        var text: [UInt8] = []
        text.append(clock: Int(milliseconds) / 1000)
        self += text.prefix(9)
    }

    /// What an ICMP message that isn't an answer says, with its line's end; and the header of the packet that it's about.
    mutating func append(controlMessage message: borrowing RawSpan) {
        let code = Int(message.byte(at: 1))
        switch message.byte(at: 0) {
        case 0: append(ascii: "Echo Reply\n")
        case 3:
            switch code {
            case 0: append(ascii: "Destination Net Unreachable\n")
            case 1: append(ascii: "Destination Host Unreachable\n")
            case 2: append(ascii: "Destination Protocol Unreachable\n")
            case 3: append(ascii: "Destination Port Unreachable\n")
            case 4:
                append(ascii: "frag needed and DF set (MTU ")
                append(asciiDecimal: Int(message.integer(at: 6, byteCount: 2, .bigEndian)))
                append(ascii: ")\n")
            case 5: append(ascii: "Source Route Failed\n")
            case 13: append(ascii: "Communication prohibited by filter\n")
            default: append("Dest Unreachable, Bad Code: ", code)
            }
            append(returnedPacket: message)
        case 4:
            append(ascii: "Source Quench\n")
            append(returnedPacket: message)
        case 5:
            switch code {
            case 0: append(ascii: "Redirect Network")
            case 1: append(ascii: "Redirect Host")
            case 2: append(ascii: "Redirect Type of Service and Network")
            case 3: append(ascii: "Redirect Type of Service and Host")
            default:
                append(ascii: "Redirect, Bad Code: ")
                append(asciiDecimal: code)
            }
            append(ascii: "(New addr: ")
            append(address: UInt32(message.integer(at: 4, byteCount: 4, .bigEndian)))
            append(ascii: ")\n")
            append(returnedPacket: message)
        case 8: append(ascii: "Echo Request\n")
        case 9: append(ascii: "Router Advertisement\n")
        case 10: append(ascii: "Router Solicitation\n")
        case 11:
            switch code {
            case 0: append(ascii: "Time to live exceeded\n")
            case 1: append(ascii: "Frag reassembly time exceeded\n")
            default: append("Time exceeded, Bad Code: ", code)
            }
            append(returnedPacket: message)
        case 12:
            append(ascii: "Parameter problem: pointer = 0x")
            append(hexadecimal: UInt32(message.byte(at: 4)), width: 2)
            append(ascii: "\n")
            append(returnedPacket: message)
        case 13: append(ascii: "Timestamp\n")
        case 14: append(ascii: "Timestamp Reply\n")
        case 15: append(ascii: "Information Request\n")
        case 16: append(ascii: "Information Reply\n")
        case 17: append(ascii: "Address Mask Request\n")
        case 18: append(ascii: "Address Mask Reply\n")
        case let type: append("Bad ICMP type: ", Int(type))
        }
    }

    private mutating func append(_ text: StaticString, _ number: Int) {
        append(ascii: text)
        append(asciiDecimal: number)
        append(ascii: "\n")
    }

    /// The IP header that came back in an error, and the ports after it; as much of it as there is.
    private mutating func append(returnedPacket message: borrowing RawSpan) {
        let packet = message.extracting(8...)
        guard packet.byteCount >= 20 else { return }
        func hexadecimal(_ offset: Int, _ byteCount: Int, _ packet: borrowing RawSpan) -> UInt32 { UInt32(packet.integer(at: offset, byteCount: byteCount, .bigEndian)) }
        let version = packet.byte(at: 0), headerByteCount = Int(version & 0xF) * 4
        append(ascii: "Vr HL TOS  Len   ID Flg  off TTL Pro  cks      Src      Dst\n ")
        append(hexadecimal: UInt32(version >> 4))
        append(ascii: "  ")
        append(hexadecimal: UInt32(version & 0xF))
        append(ascii: "  ")
        append(hexadecimal: hexadecimal(1, 1, packet), width: 2)
        append(ascii: " ")
        append(hexadecimal: hexadecimal(2, 2, packet), width: 4)
        append(ascii: " ")
        append(hexadecimal: hexadecimal(4, 2, packet), width: 4)
        // (ping swaps the bytes of these 16 bits as if they were 32, and always comes to nothing.)
        append(ascii: "   0 0000  ")
        append(hexadecimal: hexadecimal(8, 1, packet), width: 2)
        append(ascii: "  ")
        append(hexadecimal: hexadecimal(9, 1, packet), width: 2)
        append(ascii: " ")
        append(hexadecimal: hexadecimal(10, 2, packet), width: 4)
        append(ascii: " ")
        append(address: hexadecimal(12, 4, packet))
        append(ascii: "  ")
        append(address: hexadecimal(16, 4, packet))
        append(ascii: " ")
        for offset in stride(from: 20, to: Swift.min(headerByteCount, packet.byteCount), by: 1) { append(hexadecimal: hexadecimal(offset, 1, packet), width: 2) }
        append(ascii: "\n")
        let transport = packet.byte(at: 9)
        guard transport == 6 || transport == 17, packet.byteCount >= headerByteCount + 4 else { return }
        append(ascii: transport == 6 ? "TCP: from port " : "UDP: from port ")
        append(asciiDecimal: Int(hexadecimal(headerByteCount, 2, packet)))
        append(ascii: ", to port ")
        append(asciiDecimal: Int(hexadecimal(headerByteCount + 2, 2, packet)))
        append(ascii: " (decimal)\n")
    }
}

extension PingSession {
    /// The options of a packet's IP header, as ping goes through them: a byte at a time, but for the routes.
    ///
    /// - Parameter header: All of the header.
    mutating func appendOptions(_ header: borrowing RawSpan, _ describe: (Endpoint) -> [UInt8]) {
        func byte(_ offset: Int, _ header: borrowing RawSpan) -> Int { offset < header.byteCount ? Int(header.byte(at: offset)) : 0 }
        var offset = 20
        while offset < header.byteCount {
            let kind = byte(offset, header)
            switch kind {
            case 0: return
            case 1:
                output.append(ascii: "\nNOP")
                offset += 1
            case 131, 137:
                output.append(ascii: kind == 131 ? "\nLSRR: " : "\nSSRR: ")
                // (Its length, not its pointer: a route that was taken is all of it.)
                let end = appendRoute(header, at: offset + 3, byteCount: byte(offset + 1, header) - 3, describe)
                if end == nil { output.append(ascii: "\t(truncated route)\n") }
                offset = end ?? offset + 3
            case 7:
                let byteCount = min(byte(offset + 1, header), byte(offset + 2, header)) - 3
                guard byteCount >= 0, byteCount <= header.byteCount - offset - 2 else {
                    lastRoute = []
                    offset += 3
                    continue
                }
                let route = (0..<byteCount).map { UInt8(byte(offset + 2 + $0, header)) }
                if route == lastRoute, !isFlooding {
                    output.append(ascii: "\t(same route)")
                    offset += 3 + byteCount
                    continue
                }
                lastRoute = route
                output.append(ascii: "\nRR: ")
                let end = appendRoute(header, at: offset + 3, byteCount: byteCount, describe)
                if end == nil { output.append(ascii: "\t(truncated route)") }
                offset = end ?? offset + 3
            default:
                output.append(ascii: "\nunknown option ")
                output.append(hexadecimal: UInt32(kind))
                offset += 1
            }
        }
    }

    /// - Returns: Where it ends; `nil` if it isn't one.
    private mutating func appendRoute(_ header: borrowing RawSpan, at start: Int, byteCount: Int, _ describe: (Endpoint) -> [UInt8]) -> Int? {
        guard byteCount >= 4, start + byteCount <= header.byteCount else { return nil }
        var offset = start, left = byteCount
        while true {
            let address = UInt32(header.integer(at: offset, byteCount: 4, .bigEndian))
            output.append(ascii: "\t")
            if address == 0 { output.append(ascii: "0.0.0.0") } else { output += describe(Endpoint(IPAddress(ipv4: address))) }
            offset += 4
            left -= 4
            if left < 4 { return offset }
            output.append(ascii: "\n")
        }
    }
}
