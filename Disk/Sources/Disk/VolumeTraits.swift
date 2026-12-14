#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import CDiskLinux
import Glibc
#endif

/// What the volume holding an item can store, asked of the file system: for callers outside Disk (tests choosing
/// what to expect, tools reporting what a volume lacks). Each trait is one call when read, made then, on an item that
/// exists (followed if a symbolic link); none needs read permission on it. An extraction's ``Destination`` reads its
/// own once.
///
/// ```swift
/// let traits = VolumeTraits(at: directory.path(percentEncoded: false))
/// let expected = traits.isCaseSensitive == false ? 1 : 2
/// ```
public struct VolumeTraits: Sendable {
    /// The item asked about.
    public let path: String

    /// The traits of the volume holding `path` (an existing item, followed if a symbolic link).
    ///
    /// - Parameter path: The item.
    public init(at path: String) {
        self.path = path
    }

    /// Whether names differing only in case are different items, or `nil` if that can't be told.
    ///
    /// Darwin asks the volume (`pathconf(_PC_CASE_SENSITIVE)`: APFS as Macs format it and HFS+ aren't). Linux knows
    /// it only by the file system: vfat and exFAT aren't; its own disk and memory file systems (ext4, XFS, Btrfs,
    /// tmpfs, overlay, F2FS, ZFS, bcachefs, JFS, ReiserFS, ramfs) are, except in ext4's and F2FS's directories made
    /// case-folding (`chattr +F`); everything else is `nil`: HFS+ (HFSX is case-sensitive), NTFS, and shares (FUSE and
    /// virtiofs, 9p, NFS, SMB), which follow the host's volume: a Mac's APFS folder mounted into a Linux VM isn't.
    public var isCaseSensitive: Bool? {
        #if canImport(Darwin)
        // Unsafe: the path as a C string, valid for the call.
        let answer = unsafe pathconf(path, _PC_CASE_SENSITIVE)
        return answer < 0 ? nil : answer != 0
        #else
        guard let type = fileSystemType else { return nil }
        if Self.linuxCaseInsensitive.contains(type) { return false }
        return Self.linuxCaseSensitive.contains(type) ? true : nil
        #endif
    }

    /// The file system's name: `statfs`'s `f_fstypename` (Darwin: `apfs`, `hfs`, `exfat`, `msdos`, `smbfs`), or
    /// Linux's for `f_type` (`ext4` for ext2–4, `xfs`, `btrfs`, `tmpfs`, `overlay`, `vfat`, `exfat`, `nfs`, `fuse` for
    /// every FUSE volume, virtiofs's included, …, else its number in hex). `nil` if it can't be asked.
    public var fileSystemName: String? {
        #if canImport(Darwin)
        var info = statfs()
        // Unsafe: the path as a C string and `info`, valid for the call.
        guard unsafe statfs(path, &info) == 0 else { return nil }
        // Unsafe: the name's bytes, read inside the closure.
        return withUnsafeBytes(of: info.f_fstypename) { unsafe String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        #else
        guard let type = fileSystemType else { return nil }
        return Self.linuxNames[type] ?? "0x" + String(type, radix: 16)
        #endif
    }

    /// Whether the volume stores APFS/HFS+ compression (`VOL_CAP_FMT_DECMPFS_COMPRESSION`): always `false` on Linux,
    /// where no volume does. `false` if it can't be asked.
    public var compresses: Bool {
        #if canImport(Darwin)
        capabilities.map { $0.format & UInt32(VOL_CAP_FMT_DECMPFS_COMPRESSION) != 0 } ?? false
        #else
        false
        #endif
    }

    /// Whether Disk stores extended attributes on the volume natively: Darwin's `VOL_CAP_INT_EXTENDED_ATTR` (exFAT and
    /// FAT keep them in `._` files instead); always `false` on Linux, where Disk writes none
    /// (``VolumeShortfalls/itemsWithoutExtendedAttributes``). `false` if it can't be asked.
    public var storesExtendedAttributes: Bool {
        #if canImport(Darwin)
        capabilities.map { $0.interfaces & UInt32(VOL_CAP_INT_EXTENDED_ATTR) != 0 } ?? false
        #else
        false
        #endif
    }

    #if canImport(Darwin)
    /// The volume's capabilities, by path (`getattrlist`: no read permission needed).
    private var capabilities: (format: UInt32, interfaces: UInt32)? {
        // Unsafe: the path as a C string, valid for the call.
        unsafe Sys.readVolumeCapabilities(atPath: path)
    }
    #else
    /// `fstatfs`'s `f_type` through an `O_PATH` descriptor (no read permission needed), or `nil`.
    private var fileSystemType: UInt32? {
        // Unsafe: the path as a C string, valid for the call.
        let descriptor = unsafe open(path, disk_O_PATH | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let type = disk_file_system_type(descriptor)
        return type < 0 ? nil : UInt32(truncatingIfNeeded: type)
    }

    /// vfat, exFAT.
    private static let linuxCaseInsensitive: Set<UInt32> = [0x4D44, 0x2011_BAB0]

    /// ext2–4, XFS, Btrfs, tmpfs, overlay, F2FS, ZFS, bcachefs, JFS, ReiserFS, ramfs.
    private static let linuxCaseSensitive: Set<UInt32> = [
        0xEF53, 0x5846_5342, 0x9123_683E, 0x0102_1994, 0x794C_7630, 0xF2F5_2010, 0x2FC1_2FC1, 0xCA45_1A4E, 0x3153_464A,
        0x5265_4973, 0x8584_58F6,
    ]

    /// `<linux/magic.h>`'s numbers (and ntfs3's, ZFS's, bcachefs's) for the file systems a test or a tool might meet.
    private static let linuxNames: [UInt32: String] = [
        0xEF53: "ext4", 0x5846_5342: "xfs", 0x9123_683E: "btrfs", 0x0102_1994: "tmpfs", 0x794C_7630: "overlay",
        0xF2F5_2010: "f2fs", 0x2FC1_2FC1: "zfs", 0xCA45_1A4E: "bcachefs", 0x3153_464A: "jfs", 0x5265_4973: "reiserfs",
        0x7366_746E: "ntfs3", 0x5346_544E: "ntfs", 0x482B: "hfsplus", 0x8584_58F6: "ramfs", 0x4D44: "vfat",
        0x2011_BAB0: "exfat", 0x6969: "nfs", 0x6573_5546: "fuse", 0xFF53_4D42: "cifs", 0xFE53_4D42: "smb2",
        0x0102_1997: "9p",
    ]
    #endif
}
