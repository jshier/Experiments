/// Which of an archive's entries are decoded before which: what decoding one of them costs besides its own bytes, for a
/// client that asks before a small file takes a large archive's decoding (the app's Quick Look).
public enum DecodingGroups: Equatable, Sendable {
    /// Each entry stands alone (ZIP, LHA, XAR, classic StuffIt).
    case alone
    /// Everything before an entry is decoded first: the formats that are one stream, compressed or not.
    case stream
    /// Each entry's group, by its index in the catalog: those of a group before an entry are decoded first (a solid RAR
    /// archive's streams, a cabinet's folders).
    case groups([Int32])

    /// The bytes decoded to have each entry, by its index, from the entries' own `sizes`.
    public func decodedByteCounts(sizes: [Int]) -> [Int] {
        switch self {
        case .alone:
            return sizes
        case .stream:
            var total = 0
            return sizes.map { size in
                total = total.addingReportingOverflow(size).overflow ? .max : total + size
                return total
            }
        case let .groups(groups):
            var totals: [Int32: Int] = [:]
            return sizes.enumerated().map { index, size in
                guard index < groups.count else { return size }
                let before = totals[groups[index], default: 0]
                let total = before.addingReportingOverflow(size).overflow ? .max : before + size
                totals[groups[index]] = total
                return total
            }
        }
    }
}

public extension Archive {
    /// What decoding one entry takes besides itself. Never less than it is, but more where the format's reader doesn't say:
    /// a 7z archive with fewer folders than files counts as one stream, and so do an installer package and a StuffIt X archive.
    var decodingGroups: DecodingGroups {
        switch reader {
        case .zip, .compressedFile, .macEncoded, .lha, .tnef, .xar, .splitFile:
            return .alone
        case let .stuffIt(archive, _):
            // (StuffIt X's files share streams, which its reader doesn't tell.)
            return archive.format == .stuffItX ? .stream : .alone
        case .appleEncryptedArchive, .appleArchive, .xip, .stream, .debian, .package:
            return .stream
        case let .sevenZip(archive):
            let files = archive.entries.count { $0.kind != .directory && $0.size > 0 }
            return archive.folderCount >= files ? .alone : .stream
        case let .rar(archive):
            guard archive.entries.contains(where: \.isSolid) else { return .alone }
            // A file that doesn't continue the stream before it starts one.
            var group: Int32 = 0
            return .groups(archive.entries.map { entry in
                if case .file = entry.kind, !entry.isSolid { group += 1 }
                return group
            })
        case let .cabinet(archive):
            return .groups(archive.entries.map { Int32(clamping: $0.folder) })
        }
    }
}
