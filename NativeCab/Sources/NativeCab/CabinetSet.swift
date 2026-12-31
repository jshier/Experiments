import Bytes
import BytesCompression
import Disk
import FileBytes

/// A folder of the set: files' bytes end to end, compressed as one stream in blocks.
struct CabinetFolder: Sendable {
    /// Its data blocks in one cabinet.
    struct Run: Sendable {
        var cabinet: Int
        var offset: Int
        var blockCount: Int
    }

    var typeCompress: UInt16
    var runs: [Run]
    /// Why its start isn't here (it's in a cabinet that is missing, damaged, or not named), so none of it can be decoded.
    var startFailure: CabinetError?
    /// Why it ends where its blocks do, when it should go on.
    var endFailure: CabinetError?

    /// The most bytes it can decode to: 32 KiB a block (a block in two cabinets counted in both).
    var maximumSize: Int { runs.reduce(0) { $0 + $1.blockCount } * CabinetDecoder.maximumBlockSize }
}

/// A cabinet's directory, checked: its folders and files can be read where they are, without looking again.
struct CabinetDirectory: Sendable {
    private let folderCount: Int
    private let fileCount: Int
    private let filesOffset: Int
    private let foldersOffset: Int
    private let folderStride: Int
    /// A file says the first folder began in the cabinet before; one says the last goes on in the next.
    private(set) var continues = false
    private(set) var goesOn = false

    /// Reads `cabinet`'s directory.
    ///
    /// Nothing in a cabinet covers its directory with a checksum, so its parts are held against each other: they're one after the
    /// other, and no file's record is left between the last one counted and the data.
    init(_ cabinet: Cabinet) throws(CabinetError) {
        let header = cabinet.header, bytes = cabinet.bytes
        let stride = FolderRecord.byteCount + cabinet.reserves.folder
        let foldersEnd = cabinet.foldersOffset + header.folderCount * stride
        guard foldersEnd <= bytes.byteCount else { throw .truncated("the folders") }
        guard header.filesOffset <= bytes.byteCount else { throw .truncated("the files") }
        guard foldersEnd <= header.filesOffset else { throw .invalidHeader("directory") }
        (folderCount, fileCount, filesOffset) = (header.folderCount, header.fileCount, header.filesOffset)
        (foldersOffset, folderStride) = (cabinet.foldersOffset, stride)
        var at = header.filesOffset
        for _ in 0..<header.fileCount {
            guard let record = try? bytes.read(FileRecord.self, at: at) else { throw .truncated("the files") }
            let name = at + FileRecord.byteCount
            guard let count = bytes.extracting(name...).firstByteOffset(where: { $0.matching(0) }) else { throw .truncated("the files") }
            guard count <= UInt16.max else { throw .invalidHeader("file name") }
            guard isPlaced(record) else { throw .invalidHeader("file's folder") }
            at = name + count + 1
            continues = continues || record.folder == FileRecord.continuedFromPrevious || record.folder == FileRecord.continuedBoth
            goesOn = goesOn || record.folder == FileRecord.continuedToNext || record.folder == FileRecord.continuedBoth
        }
        // Where the data after the directory starts.
        var data = Int.max
        for number in 0..<folderCount {
            let folder = folder(number, in: bytes)
            if folder.blockCount > 0, folder.dataOffset >= header.filesOffset { data = min(data, folder.dataOffset) }
        }
        guard at <= data else { throw .invalidHeader("directory") }
        if data <= bytes.byteCount, Self.hasRecords(bytes, at..<data, isPlaced) { throw .invalidHeader("file count") }
    }

    /// Folder `number`'s record.
    func folder(_ number: Int, in bytes: RawSpan) -> FolderRecord {
        // (The directory's bounds were checked.)
        try! bytes.read(FolderRecord.self, at: foldersOffset + number * folderStride)
    }

    /// Calls `body` with each file's record and where its name is, in order.
    func forEachFile(in bytes: RawSpan, _ body: (FileRecord, Range<Int>) -> Void) {
        var at = filesOffset
        for _ in 0..<fileCount {
            // (Each record and the end of each name were found when the directory was checked.)
            let record = try! bytes.read(FileRecord.self, at: at), name = at + FileRecord.byteCount
            let count = bytes.extracting(name...).firstByteOffset(where: { $0.matching(0) })!
            body(record, name..<(name + count))
            at = name + count + 1
        }
    }

    /// Whether the record's folder is one of the cabinet's.
    private func isPlaced(_ record: FileRecord) -> Bool {
        switch record.folder {
        case FileRecord.continuedFromPrevious, FileRecord.continuedToNext: folderCount > 0
        case FileRecord.continuedBoth: folderCount == 1
        default: record.folder < folderCount
        }
    }

    /// Whether `range` is exactly one or more files' records: ones the count leaves out.
    private static func hasRecords(_ bytes: RawSpan, _ range: Range<Int>, _ isPlaced: (FileRecord) -> Bool) -> Bool {
        var at = range.lowerBound
        while at < range.upperBound {
            let name = at + FileRecord.byteCount
            guard name < range.upperBound, let record = try? bytes.read(FileRecord.self, at: at), isPlaced(record),
                  let count = bytes.extracting(name..<range.upperBound).firstByteOffset(where: { $0.matching(0) }), count > 0 else { return false }
            at = name + count + 1
        }
        return at == range.upperBound && !range.isEmpty
    }
}

/// A set of cabinets, read: what every copy of an archive shares.
final class CabinetStorage: Sendable {
    let cabinets: [Cabinet]
    let folders: [CabinetFolder]
    let records: [EntryRecord]
    /// What's wrong with the set besides its files: a cabinet missing or damaged at either end of what was read, and ones that
    /// don't agree with each other. Each names its cabinet.
    let problems: [CabinetError]

    init(opening first: Cabinet) throws(CabinetError) {
        var cabinets = [first]
        let parent = first.path.removingLastComponent()
        // Backwards to the set's first, then on to its last, no further than the cabinets are each other's neighbours and can be
        // read. The numbers go down and up by one, so neither walk can loop.
        var before: CabinetError?, after: CabinetError?
        while let name = cabinets[0].previous, before == nil {
            do throws(CabinetError) {
                let cabinet = try Self.neighbour(name, in: parent, of: cabinets[0], isNext: false)
                cabinets.insert(cabinet, at: 0)
            } catch {
                before = error
            }
        }
        while let name = cabinets[cabinets.count - 1].next, after == nil {
            do throws(CabinetError) {
                let cabinet = try Self.neighbour(name, in: parent, of: cabinets[cabinets.count - 1], isNext: true)
                cabinets.append(cabinet)
            } catch {
                after = error
            }
        }
        self.cabinets = cabinets
        var assembly = Assembly(before: before, after: after)
        for index in cabinets.indices {
            assembly.add(index, of: cabinets)
        }
        folders = assembly.folders
        records = assembly.records
        var problems = assembly.conflicts
        if let after { problems.insert(after, at: 0) }
        if let before { problems.insert(before, at: 0) }
        self.problems = problems
    }

    /// The cabinet called `name` in `directory`, read.
    ///
    /// - Throws: ``CabinetError/missingCabinet(_:_:)`` if it isn't there; ``CabinetError/damagedCabinet(_:_:_:)`` if it can't be read, or
    ///   isn't `cabinet`'s neighbour: the same set, the next (or previous) number, and naming `cabinet` in its turn.
    private static func neighbour(
        _ name: String, in directory: FilePath, of cabinet: Cabinet, isNext: Bool
    ) throws(CabinetError) -> Cabinet {
        // A name that leads elsewhere, or nowhere, is no cabinet's beside this one.
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else { throw .missingCabinet(name, "") }
        var path = directory.appending(name)
        if !FileIO.exists(Array(path.string.utf8)) {
            // Windows' names have no case; the volume's may.
            let wanted = UnicodeForms.caseless(name)
            var actual: String?
            try? FileIO.forEachEntry(of: Array((directory.isEmpty ? "." : directory.string).utf8)) { entry in
                // Unsafe: the name's bytes, read to make a `String`. Safe: valid inside `withUnsafeBytes`.
                let entry = entry.withUnsafeBytes { unsafe String(decoding: $0, as: UTF8.self) }
                if UnicodeForms.caseless(entry) == wanted { actual = entry }
                return actual == nil
            }
            guard let actual else { throw .missingCabinet(name, "") }
            path = directory.appending(actual)
        }
        let found: Cabinet
        do throws(CabinetError) {
            found = try Cabinet(path: path)
        } catch {
            throw .damagedCabinet(name, error.description, "")
        }
        let back = isNext ? found.previous : found.next
        guard found.header.setID == cabinet.header.setID else { throw .damagedCabinet(name, "It belongs to another set.", "") }
        guard found.header.number == cabinet.header.number + (isNext ? 1 : -1) else {
            throw .damagedCabinet(name, "It has another place in the set.", "")
        }
        guard let back, UnicodeForms.caseless(back) == UnicodeForms.caseless(cabinet.name) else {
            throw .damagedCabinet(name, "It doesn't name '\(cabinet.name)' as its neighbour.", "")
        }
        return found
    }

    /// The set's folders and files, put together a cabinet at a time.
    private struct Assembly {
        let before: CabinetError?
        let after: CabinetError?
        var folders: [CabinetFolder] = []
        var records: [EntryRecord] = []
        var conflicts: [CabinetError] = []
        /// The files the last cabinet says go on in the next one.
        var open: [Int] = []

        /// Adds cabinet `index`. Its first folder is the last one's continuation only if both cabinets say so.
        mutating func add(_ index: Int, of cabinets: [Cabinet]) {
            let cabinet = cabinets[index], directory = cabinet.directory!, folderCount = cabinet.header.folderCount
            let goesOn = index > 0 && cabinets[index - 1].directory!.goesOn
            let joins = directory.continues && goesOn && folders.last?.typeCompress == directory.folder(0, in: cabinet.bytes).typeCompress
            if goesOn, !joins {
                folders[folders.count - 1].endFailure = .damagedCabinet(cabinet.name, "It doesn't go on with the last cabinet's folder.", "")
            }
            let base = joins ? folders.count - 1 : folders.count
            for number in 0..<folderCount {
                let record = directory.folder(number, in: cabinet.bytes)
                let run = CabinetFolder.Run(cabinet: index, offset: record.dataOffset, blockCount: record.blockCount)
                if number == 0, joins {
                    folders[base].runs.append(run)
                    continue
                }
                var folder = CabinetFolder(typeCompress: record.typeCompress, runs: [run])
                if number == 0, directory.continues {
                    folder.startFailure = index > 0
                        ? .damagedCabinet(cabinets[index - 1].name, "It doesn't go on into the next cabinet's folder.", "")
                        : before ?? .invalidHeader("continuation from a cabinet it doesn't name")
                }
                folders.append(folder)
            }
            if directory.goesOn, index == cabinets.count - 1 {
                folders[folders.count - 1].endFailure = after ?? .invalidHeader("continuation in a cabinet it doesn't name")
            }
            // The files the last cabinet listed too, by name.
            var listed: [[UInt8]: Int] = [:], ranges: [Range<Int>: Int] = [:], conflicts = false
            if joins {
                for entry in open {
                    let record = records[entry], lister = cabinets[Int(record.cabinet)]
                    listed[[UInt8](copying: lister.bytes.extracting(record.name))] = entry
                    if record.size > 0 { ranges[record.range] = entry }
                }
            }
            open = []
            records.reserveCapacity(records.count + cabinet.header.fileCount)
            directory.forEachFile(in: cabinet.bytes) { file, name in
                let fromPrevious = file.folder == FileRecord.continuedFromPrevious || file.folder == FileRecord.continuedBoth
                let toNext = file.folder == FileRecord.continuedToNext || file.folder == FileRecord.continuedBoth
                let folder = fromPrevious ? base : toNext ? folders.count - 1 : base + file.folder
                let record = EntryRecord(
                    size: file.size, folderOffset: file.folderOffset, folder: Int32(folder), cabinet: UInt16(truncatingIfNeeded: index),
                    nameCount: UInt16(name.count), nameStart: UInt32(truncatingIfNeeded: name.lowerBound), date: file.date, time: file.time,
                    attributes: file.attributes
                )
                var entry = records.count
                if joins, fromPrevious {
                    let bytes = [UInt8](copying: cabinet.bytes.extracting(name))
                    let same = listed[bytes] ?? ranges[record.range]
                    if let same {
                        entry = same
                        // Two directories, one file: where they differ, one is damaged, and nothing says which. Another name is only said; with
                        // another place or size, the file can't be given either.
                        if records[same].range != record.range { records[same].contradicting = UInt16(truncatingIfNeeded: index) }
                        if !conflicts, listed[bytes] == nil || records[same].range != record.range {
                            conflicts = true
                            self.conflicts.append(.damagedCabinet(
                                cabinet.name, "It lists '\(String(decoding: bytes, as: UTF8.self))' otherwise than the cabinet before it.", ""
                            ))
                        }
                    } else {
                        records.append(record)
                    }
                } else {
                    records.append(record)
                }
                if toNext { open.append(entry) }
            }
        }
    }

    /// Why the entry can't be read whatever its data holds, or `nil`: two cabinets disagree on it, its folder's start isn't here, its
    /// method isn't known, or it ends past anything its folder can hold.
    func failure(of record: EntryRecord) -> CabinetError? {
        if record.contradicting > 0 {
            return .damagedCabinet(cabinets[Int(record.contradicting)].name, "It lists the file otherwise than the cabinet before it.", "")
        }
        guard record.size > 0 else { return nil }
        let folder = folders[Int(record.folder)]
        if let failure = folder.startFailure { return failure }
        do throws(BytesError) {
            _ = try CabinetMethod(typeCompress: folder.typeCompress)
        } catch {
            return error == .unsupported ? .unsupportedMethod(folder.typeCompress, "") : .invalidHeader("compression window")
        }
        guard record.range.upperBound > folder.maximumSize else { return nil }
        return folder.endFailure ?? .invalidHeader("place in its folder")
    }
}
