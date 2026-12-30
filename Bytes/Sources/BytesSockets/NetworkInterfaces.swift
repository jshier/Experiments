internal import Darwin

/// This machine's network interfaces and their addresses, as `getifaddrs` lists them.
public enum NetworkInterfaces {
    /// One address of an interface's: an interface has an entry for each.
    public struct Entry: Sendable {
        /// The interface's: `en0`.
        public let name: String
        /// The interface's: `IFF_UP`, `IFF_BROADCAST`, ….
        public let flags: UInt32
        /// Of any family, a link's own (`AF_LINK`) among them; `nil` where the interface has none. Without a port.
        public let address: SocketAddress?
        /// The address of everybody on its network, where there's one (`IFF_BROADCAST`).
        public let broadcastAddress: SocketAddress?
    }

    /// An interface's name by its number, as ``SocketAddress/scope`` has it; `nil` for one that's gone.
    public static func name(of index: UInt32) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(IF_NAMESIZE)) { name in
            // Unsafe: the call writes a name and its zero, no longer than the room it's documented to need. Safe: there's as much.
            unsafe if_indextoname(index, name.baseAddress!).map { unsafe String(cString: $0) }
        }
    }

    /// The first entry for which `isWanted` is `true`, asked for each in the system's order, those without an address too: so `isWanted` can note
    /// that there's an interface of some name, whatever addresses it has.
    ///
    /// - Returns: `nil` if it never was, or if the system gives no list.
    public static func first(where isWanted: (Entry) -> Bool) -> Entry? {
        var list: UnsafeMutablePointer<ifaddrs>?
        // Unsafe: C's list, read and freed here. Safe: every name ends in a zero, every address is as long as it says, the end is null, and all of it is copied.
        guard unsafe getifaddrs(&list) == 0 else { return nil }
        defer { unsafe freeifaddrs(list) }
        func copy(_ address: UnsafeMutablePointer<sockaddr>?) -> SocketAddress? {
            unsafe address.map { unsafe SocketAddress($0, byteCount: socklen_t($0.pointee.sa_len), port: 0) }
        }
        var next = unsafe list
        while let item = unsafe next {
            unsafe next = item.pointee.ifa_next
            let flags = unsafe item.pointee.ifa_flags
            let entry = unsafe Entry(
                name: String(cString: item.pointee.ifa_name), flags: flags, address: copy(item.pointee.ifa_addr),
                broadcastAddress: flags & UInt32(IFF_BROADCAST) != 0 ? copy(item.pointee.ifa_dstaddr) : nil
            )
            if isWanted(entry) { return entry }
        }
        return nil
    }
}
