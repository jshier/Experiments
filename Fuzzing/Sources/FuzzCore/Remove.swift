import Darwin

/// Removes a folder that this program made, whatever modes, flags, and access control lists are on what's in it. Links aren't followed.
///
/// - Returns: Whether it's gone.
@discardableResult
public func removeTree(_ path: String) -> Bool {
    let paths = [strdup(path), nil]
    defer { free(paths[0]) }
    guard let walk = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return false }
    defer { fts_close(walk) }
    while let entry = fts_read(walk) {
        guard let place = entry.pointee.fts_accpath else { continue }
        switch Int32(entry.pointee.fts_info) {
        case FTS_D:
            permitAll(place)
        case FTS_DNR:
            // It couldn't be read before its mode was changed.
            if entry.pointee.fts_number == 0 {
                entry.pointee.fts_number = 1
                permitAll(place)
                fts_set(walk, entry, FTS_AGAIN)
            }
        case FTS_DP:
            rmdir(place)
        default:
            if unlink(place) != 0 {
                permitAll(place)
                unlink(place)
            }
        }
    }
    var information = stat()
    return lstat(path, &information) != 0
}

/// Takes from an item what could keep it, or what's in it, from being removed.
private func permitAll(_ place: UnsafePointer<CChar>) {
    lchflags(place, 0)
    if let none = acl_init(0) {
        acl_set_link_np(place, ACL_TYPE_EXTENDED, none)
        acl_free(UnsafeMutableRawPointer(none))
    }
    lchmod(place, 0o700)
}
