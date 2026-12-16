/// The parts of a Unix mode (`st_mode`) that archives store (ZIP's and RAR's external attributes, 7z's high attribute
/// half): the file type in the top four bits, then setuid, setgid, sticky, and the permission bits. Spelled once, for
/// every format that reads them.
public enum UnixMode {
    /// The file type's bits (`S_IFMT`).
    @inlinable public static var typeMask: UInt32 { 0o170000 }
    /// A directory's type (`S_IFDIR`).
    @inlinable public static var directory: UInt32 { 0o040000 }
    /// A regular file's type (`S_IFREG`).
    @inlinable public static var regular: UInt32 { 0o100000 }
    /// A symbolic link's type (`S_IFLNK`).
    @inlinable public static var symbolicLink: UInt32 { 0o120000 }
    /// Permission bits with setuid, setgid, and sticky (what ``Metadata``'s mode holds).
    @inlinable public static var permissionsAndSpecial: UInt16 { 0o7777 }
    /// Permission bits alone.
    @inlinable public static var permissions: UInt16 { 0o777 }

    /// The file type of `mode` (compare with ``directory``, ``regular``, ``symbolicLink``).
    ///
    /// - Parameter mode: A Unix mode.
    /// - Returns: Its type bits.
    @inlinable
    public static func type(_ mode: UInt32) -> UInt32 { mode & typeMask }

    /// The permission bits of `mode`, with setuid, setgid, and sticky.
    ///
    /// - Parameter mode: A Unix mode.
    /// - Returns: Its low twelve bits.
    @inlinable
    public static func permissionBits(_ mode: UInt32) -> UInt16 { UInt16(truncatingIfNeeded: mode) & permissionsAndSpecial }
}
