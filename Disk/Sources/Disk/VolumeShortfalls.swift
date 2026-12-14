import BytesAsync
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What a destination made differently, or didn't make, because its volume can't hold it: none of it a failure, all of
/// it worth telling the user. Counted per attempt (a directory made as a parent and listed later counts twice).
///
/// On exFAT and FAT (a USB drive, an SD card): hard links become copies, FIFOs aren't made (FAT), flags other than
/// `UF_HIDDEN` and `UF_IMMUTABLE` are dropped; extended attributes and the quarantine are kept (in AppleDouble `._`
/// files), but not a resource fork under 286 bytes. Some network volumes refuse extended attributes outright: their
/// items go unquarantined.
public struct VolumeShortfalls: Sendable, Hashable {
    /// Items made without the options' quarantine: the volume doesn't keep extended attributes there (`setxattr`
    /// fails with `ENOTSUP`), as it couldn't keep the archive's.
    public var unquarantinedItems = 0
    /// Hard links made as copies of their file (with its data, extended attributes, ACL, mode, times, and flags): the
    /// volume has no hard links (`ENOTSUP`: exFAT, FAT), or the file has as many names as it can (`EMLINK`).
    public var copiedHardLinks = 0
    /// Symbolic links, FIFOs, and devices not made: the volume can't hold them (`ENOTSUP`: FAT's FIFOs).
    public var unsupportedItems = 0
    /// Items made without some of their BSD flags: the volume refused them (`EINVAL`, `ENOTSUP`; exFAT and FAT keep
    /// only `UF_HIDDEN` and `UF_IMMUTABLE`).
    public var itemsWithoutFlags = 0
    /// Files made without the resource fork the archive gave them (`com.apple.ResourceFork`): the volume refused it
    /// (`ENOTSUP`, `EOPNOTSUPP`: some network volumes), or refused a fork under 286 bytes (`EINVAL`: exFAT and FAT's
    /// AppleDouble files take no smaller first write, and a Resource Manager fork is at least a 256-byte header and a
    /// 30-byte map, so a smaller one is damaged anyway). The data fork is kept.
    public var filesWithoutResourceForks = 0
    /// Items made without some of the extended attributes the archive gave them (Finder info, `user.` attributes, …,
    /// a resource fork aside): the volume refused them (`ENOTSUP`: Linux, which holds none of Darwin's).
    public var itemsWithoutExtendedAttributes = 0
    /// Items made without the ACL the archive gave them: the system refused it (Linux, which has no extended ACLs).
    public var itemsWithoutAccessControlLists = 0

    public init(
        unquarantinedItems: Int = 0, copiedHardLinks: Int = 0, unsupportedItems: Int = 0, itemsWithoutFlags: Int = 0,
        filesWithoutResourceForks: Int = 0, itemsWithoutExtendedAttributes: Int = 0, itemsWithoutAccessControlLists: Int = 0
    ) {
        self.unquarantinedItems = unquarantinedItems
        self.copiedHardLinks = copiedHardLinks
        self.unsupportedItems = unsupportedItems
        self.itemsWithoutFlags = itemsWithoutFlags
        self.filesWithoutResourceForks = filesWithoutResourceForks
        self.itemsWithoutExtendedAttributes = itemsWithoutExtendedAttributes
        self.itemsWithoutAccessControlLists = itemsWithoutAccessControlLists
    }

    /// Nothing fell short.
    public var isEmpty: Bool {
        unquarantinedItems == 0 && copiedHardLinks == 0 && unsupportedItems == 0 && itemsWithoutFlags == 0 && filesWithoutResourceForks == 0
            && itemsWithoutExtendedAttributes == 0 && itemsWithoutAccessControlLists == 0
    }

    /// A sentence for each count that isn't zero, for a command-line tool's standard error or an app's log ("2 hard
    /// links were made as copies: the volume has no hard links"). No period: a tool prefixes its name, an app adds one.
    public var notes: [String] {
        func count(_ number: Int, _ one: String, _ many: String) -> String { "\(number) \(number == 1 ? one : many)" }
        var notes: [String] = []
        if unquarantinedItems > 0 {
            notes.append("\(count(unquarantinedItems, "item wasn’t", "items weren’t")) quarantined: the volume doesn’t keep extended attributes")
        }
        if copiedHardLinks > 0 {
            notes.append("\(count(copiedHardLinks, "hard link was made as a copy", "hard links were made as copies")): the volume has no hard links")
        }
        if unsupportedItems > 0 {
            let pronoun = unsupportedItems == 1 ? "it" : "them"
            notes.append("\(count(unsupportedItems, "link or special file wasn’t", "links or special files weren’t")) made: the volume can’t hold \(pronoun)")
        }
        if itemsWithoutFlags > 0 {
            notes.append("\(count(itemsWithoutFlags, "item was made without some of its flags", "items were made without some of their flags")): the volume doesn’t keep them")
        }
        if filesWithoutResourceForks > 0 {
            notes.append(
                filesWithoutResourceForks == 1
                    ? "1 file was made without its resource fork: the volume doesn’t keep it"
                    : "\(filesWithoutResourceForks) files were made without their resource forks: the volume doesn’t keep them"
            )
        }
        if itemsWithoutExtendedAttributes > 0 {
            notes.append(
                "\(count(itemsWithoutExtendedAttributes, "item was made without its extended attributes", "items were made without their extended attributes")): the volume doesn’t keep them"
            )
        }
        if itemsWithoutAccessControlLists > 0 {
            notes.append(
                "\(count(itemsWithoutAccessControlLists, "item was made without its ACL", "items were made without their ACLs")): the system doesn’t keep them"
            )
        }
        return notes
    }

    /// What `later` counted since `earlier` (one extraction's, from its destination's before and after).
    public static func -(later: Self, earlier: Self) -> Self {
        Self(
            unquarantinedItems: later.unquarantinedItems - earlier.unquarantinedItems,
            copiedHardLinks: later.copiedHardLinks - earlier.copiedHardLinks,
            unsupportedItems: later.unsupportedItems - earlier.unsupportedItems,
            itemsWithoutFlags: later.itemsWithoutFlags - earlier.itemsWithoutFlags,
            filesWithoutResourceForks: later.filesWithoutResourceForks - earlier.filesWithoutResourceForks,
            itemsWithoutExtendedAttributes: later.itemsWithoutExtendedAttributes - earlier.itemsWithoutExtendedAttributes,
            itemsWithoutAccessControlLists: later.itemsWithoutAccessControlLists - earlier.itemsWithoutAccessControlLists
        )
    }

    /// The counters' indexes in ``Destination``'s `RelaxedCounters`.
    enum Kind: Int, CaseIterable {
        case unquarantined, copiedHardLink, unsupported, withoutFlags, withoutResourceFork
        case withoutExtendedAttributes, withoutAccessControlList
    }

    init(counters: RelaxedCounters) {
        self.init(
            unquarantinedItems: counters.value(at: Kind.unquarantined.rawValue),
            copiedHardLinks: counters.value(at: Kind.copiedHardLink.rawValue),
            unsupportedItems: counters.value(at: Kind.unsupported.rawValue),
            itemsWithoutFlags: counters.value(at: Kind.withoutFlags.rawValue),
            filesWithoutResourceForks: counters.value(at: Kind.withoutResourceFork.rawValue),
            itemsWithoutExtendedAttributes: counters.value(at: Kind.withoutExtendedAttributes.rawValue),
            itemsWithoutAccessControlLists: counters.value(at: Kind.withoutAccessControlList.rawValue)
        )
    }
}

/// What a call that makes a link or a special file did.
package enum ItemOutcome: Equatable {
    case made
    /// Something was there and the policy is ``ExistingItemPolicy/skip``, or a device wasn't made (not root).
    case skipped
    /// The volume can't hold it: a symbolic link or special file not made (counted), or a hard link to copy.
    case unsupported
}
