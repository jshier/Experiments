public import Bytes
package import Disk

/// One file of a cabinet. (Cabinets hold only files; folders come from their paths.)
public struct CabinetEntry: Sendable, Hashable {
    /// `CFFILE.attribs`.
    public struct Attributes: OptionSet, Sendable, Hashable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }

        public static let readOnly = Attributes(rawValue: 0x01)
        public static let hidden = Attributes(rawValue: 0x02)
        public static let system = Attributes(rawValue: 0x04)
        public static let archive = Attributes(rawValue: 0x20)
        /// Run after extraction.
        public static let executable = Attributes(rawValue: 0x40)
        /// The name is UTF-8.
        public static let nameIsUTF8 = Attributes(rawValue: 0x80)
    }

    /// Its position in ``CabinetArchive/entries``.
    public let index: Int
    /// Its path, `/`-separated: UTF-8 where the entry says so or its bytes are, else code page 1252.
    public let path: String
    public let size: Int
    /// The date and time stored, which are local (`nil` when both are 0).
    public let modificationTime: Timestamp?
    public let attributes: Attributes
    /// The folder (a run of files compressed together) it's in, and where.
    public let folder: Int
    public let folderOffset: Int
}

/// A cabinet's files, made from its records.
public struct CabinetEntries: RandomAccessCollection, Sendable {
    let storage: CabinetStorage

    public var startIndex: Int { 0 }
    public var endIndex: Int { storage.records.count }

    public subscript(position: Int) -> CabinetEntry {
        var dates = DOSTimeConverter()
        return entry(position, &dates)
    }

    /// The entry, its date converted with `dates` (kept from entry to entry, it remembers the zone's last offset).
    package func entry(_ position: Int, _ dates: inout DOSTimeConverter) -> CabinetEntry {
        let record = storage.records[position]
        return CabinetEntry(
            index: position, path: storage.path(of: position), size: Int(record.size), modificationTime: record.time(&dates),
            attributes: .init(rawValue: record.attributes), folder: Int(record.folder), folderOffset: Int(record.folderOffset)
        )
    }
}

/// A file as the reader keeps it: 32 bytes, its name left in the cabinet.
struct EntryRecord: BitwiseCopyable, Sendable {
    var size: UInt32
    var folderOffset: UInt32
    /// The folder in the set.
    var folder: Int32
    /// The cabinet, and where its name is in it.
    var cabinet: UInt16
    var nameCount: UInt16
    var nameStart: UInt32
    var date: UInt16
    var time: UInt16
    var attributes: UInt16
    /// A cabinet that lists it at another place or size than the one before did, or 0: nothing says which is right.
    var contradicting: UInt16 = 0

    /// Where its name is in its cabinet.
    var name: Range<Int> { Int(nameStart)..<(Int(nameStart) + Int(nameCount)) }
    /// Where its bytes are in its folder.
    var range: Range<Int> { Int(folderOffset)..<(Int(folderOffset) + Int(size)) }

    func time(_ dates: inout DOSTimeConverter) -> Timestamp? {
        date == 0 && time == 0 ? nil : Timestamp(seconds: dates.time(dosDate: date, dosTime: time))
    }
}

extension CabinetStorage {
    /// The path as text.
    func path(of position: Int) -> String {
        var path: [UInt8] = []
        appendPath(of: position, to: &path)
        return String(decoding: path, as: UTF8.self)
    }

    /// Appends the entry's path as UTF-8, `\` as `/`.
    func appendPath(of position: Int, to path: inout [UInt8]) {
        let record = records[position]
        let start = path.count
        let cabinet = cabinets[Int(record.cabinet)]
        let name = cabinet.bytes.extracting(record.name)
        // A name marked UTF-8 that isn't is read as an unmarked one: every name makes a path.
        if name.utf8ValidPrefixByteCount == name.byteCount {
            path.append(copying: name)
        } else {
            CodePage1252.appendUTF8(of: Span(viewing: name), to: &path)
        }
        for index in start..<path.count where path[index] == UInt8(ascii: "\\") {
            path[index] = UInt8(ascii: "/")
        }
    }
}
