import Foundation

/// Builds TNEF streams for tests (MS-OXTNEF), and the odd ones no writer makes.
struct TNEFWriter {
    var bytes: [UInt8]

    init(codePage: UInt32? = 1252) {
        bytes = [0x78, 0x9F, 0x3E, 0x22, 0x01, 0x00]
        attribute(1, 0x0008_9006, Self.le(0x10000, 4))
        if let codePage { attribute(1, 0x0006_9007, Self.le(UInt64(codePage), 4) + [0, 0, 0, 0]) }
        attribute(1, 0x0007_8008, Array("IPM.Note\0".utf8))
    }

    static func le(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }

    static func sum(_ data: [UInt8]) -> UInt16 { data.reduce(0) { $0 &+ UInt16($1) } }

    /// One attribute, its checksum right unless given.
    mutating func attribute(_ level: UInt8, _ id: UInt32, _ data: [UInt8], checksum: UInt16? = nil) {
        bytes += [level] + Self.le(UInt64(id), 4) + Self.le(UInt64(data.count), 4) + data + Self.le(UInt64(checksum ?? Self.sum(data)), 2)
    }

    enum Value {
        case int32(UInt32)
        case time(UInt64)
        case string8([UInt8])
        case unicode(String)
        case binary([UInt8])
        case object([UInt8])
    }

    static func pad(_ bytes: [UInt8]) -> [UInt8] { bytes + [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4) }

    static func property(_ id: UInt16, _ value: Value, named: String? = nil) -> [UInt8] {
        let type: UInt16
        var body: [UInt8]
        func counted(_ data: [UInt8]) -> [UInt8] { le(1, 4) + le(UInt64(data.count), 4) + pad(data) }
        switch value {
        case let .int32(number): (type, body) = (3, le(UInt64(number), 4))
        case let .time(number): (type, body) = (0x40, le(number, 8))
        case let .string8(data): (type, body) = (0x1E, counted(data + [0]))
        case let .unicode(text):
            var units: [UInt8] = []
            for unit in text.utf16 { units += le(UInt64(unit), 2) }
            (type, body) = (0x1F, counted(units + [0, 0]))
        case let .binary(data): (type, body) = (0x102, counted(data))
        case let .object(data): (type, body) = (0x0D, counted(data))
        }
        var header = le(UInt64(type), 2) + le(UInt64(id), 2)
        if let named {
            var name: [UInt8] = []
            for unit in named.utf16 { name += le(UInt64(unit), 2) }
            name += [0, 0]
            header += [UInt8](repeating: 7, count: 16)
            header += le(1, 4) + le(UInt64(name.count), 4)
            header += pad(name)
        }
        return header + body
    }

    static func properties(_ list: [[UInt8]]) -> [UInt8] { le(UInt64(list.count), 4) + list.flatMap(\.self) }

    static let messageInterface: [UInt8] = [0x07, 0x03, 0x02, 0, 0, 0, 0, 0, 0xC0, 0, 0, 0, 0, 0, 0, 0x46]
    static let storageInterface: [UInt8] = [0x0B, 0, 0, 0, 0, 0, 0, 0, 0xC0, 0, 0, 0, 0, 0, 0, 0x46]

    static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        for field in [year, month, day, hour, minute, second, 0] { bytes += le(UInt64(field), 2) }
        return bytes
    }

    /// An attachment as Outlook writes one: render data, title, data, dates, properties.
    mutating func attachment(
        title: String? = nil, data: [UInt8]? = nil, modified: [UInt8]? = nil, properties: [[UInt8]] = [], rendering: UInt16 = 1
    ) {
        attribute(2, 0x0006_9002, Self.le(UInt64(rendering), 2) + Self.le(0xFFFF_FFFF, 4) + [0, 0, 0, 0, 0, 0, 0, 0])
        if let title { attribute(2, 0x0001_8010, Array(title.utf8) + [0]) }
        if let data { attribute(2, 0x0006_800F, data) }
        if let modified { attribute(2, 0x0003_8013, modified) }
        if !properties.isEmpty { attribute(2, 0x0006_9005, Self.properties(properties)) }
    }

    /// An attached message, `inner` its whole stream.
    mutating func embedded(name: String?, _ inner: [UInt8]) {
        var list = [Self.property(0x3705, .int32(5)), Self.property(0x3701, .object(Self.messageInterface + inner))]
        if let name { list.append(Self.property(0x3001, .unicode(name))) }
        attachment(properties: list, rendering: 1)
    }
}
