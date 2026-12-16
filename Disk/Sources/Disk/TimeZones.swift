public import Bytes
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Time zones from the system's TZif files, without Foundation: Bytes' `TimeZoneRules` parses them; this chooses and
// reads them, as Foundation's `TimeZone(identifier:)` and `TimeZone.current` choose (swift-foundation's
// `TimeZoneCache.findCurrentTimeZone()` and `fixed(_:)`, compared item by item in Disk's `DatesTests`).

public extension TimeZoneRules {
    /// The rules of the zone Foundation's `TimeZone(identifier:)` names `identifier`: `GMT`, an offset (`GMT+5`,
    /// `UTC-03:30`, `GMT+0530`: east of UTC, up to 18 hours), or a zone of the system's (`America/New_York`, `EST`,
    /// `US/Eastern`) spelled exactly as its file is (`america/new_york` isn't one, though a case-insensitive volume
    /// would open it); `nil` for anything else.
    ///
    /// - Parameter identifier: The zone's name.
    init?(identifier: String) {
        guard let rules = TimeZoneNames.rules(identifier) else { return nil }
        self = rules
    }

    /// The system's time zone, as Foundation's `TimeZone.current` chooses it: `TZFILE` when it names a zone, then `TZ`
    /// (an abbreviation in Foundation's table, `EST` for `America/New_York`, then a zone's name), else the file
    /// `/etc/localtime`, else UTC. A variable that names no zone (a POSIX rule, a path) is ignored, as Foundation
    /// ignores it.
    ///
    /// Kept for the process and read again when `TZFILE` or `TZ` change, when the system's zone changes (on Darwin: the
    /// notification Foundation's cache listens for, so a long-running app follows the user's setting as
    /// `TimeZone.current` does), or after ``resetCurrent()``. Asking again costs two environment lookups and a
    /// notification check (shared memory): no system calls or allocations.
    static var current: TimeZoneRules {
        // Unsafe (both): `getenv`'s strings. Safe: read only in this call, which assumes no thread changes the
        // environment meanwhile (`setenv` while another thread reads it is undefined for every C reader of it).
        let zoneFile = unsafe getenv("TZFILE")
        let zone = unsafe getenv("TZ")
        if SystemZoneChanges.check() { resetCurrent() }
        if let cached = currentZone.withLock({ cache -> TimeZoneRules? in
            // Unsafe (both): the strings above, compared at once.
            guard let cache, unsafe TimeZoneNames.matches(cache.zoneFile, zoneFile), unsafe TimeZoneNames.matches(cache.zone, zone)
            else { return nil }
            return cache.rules
        }) {
            return cached
        }
        // Unsafe (both): the strings above, copied at once.
        let zoneFileBytes = unsafe zoneFile.map { unsafe Array(UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
        let zoneBytes = unsafe zone.map { unsafe Array(UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
        let chosen = TimeZoneNames.current(zoneFile: zoneFileBytes, zone: zoneBytes)
        currentZone.withLock { $0 = (zoneFileBytes, zoneBytes, chosen) }
        return chosen
    }

    /// Forgets the system's zone: the next ``current`` reads it again, as Foundation's
    /// `NSTimeZone.resetSystemTimeZone()` makes `TimeZone.current` do. Darwin's changes are followed without it; on
    /// other systems a long-running process calls it when it learns the zone changed.
    static func resetCurrent() {
        currentZone.withLock { $0 = nil }
    }
}

/// `TimeZoneRules.current`'s answer, and the `TZFILE` and `TZ` it was made for.
private let currentZone = Mutex<(zoneFile: [UInt8]?, zone: [UInt8]?, rules: TimeZoneRules)?>(nil)

/// Whether the system's time zone changed since the last check: Darwin's `com.apple.system.timezone` notification
/// (`notify_keys.h`'s `kNotifyTimeZoneChange`), which CoreFoundation's zone cache also follows. A registration made
/// once, then checks that read shared memory (no system call: counted with `Tools/syscalls` over a million checks).
private enum SystemZoneChanges {
    #if canImport(Darwin)
    /// The registration's token, or `nil` when registering failed (then nothing is ever reported).
    static let token: Int32? = {
        var token: Int32 = 0
        // Unsafe: the name as a C string and a pointer to a local for the call. Safe: both live through it, and
        // `notify_register_check` keeps neither.
        return unsafe notifyRegisterCheck("com.apple.system.timezone", &token) == 0 ? token : nil
    }()

    /// `true` once after each change (and on the first check: the registration counts as one).
    static func check() -> Bool {
        guard let token else { return false }
        var changed: Int32 = 0
        // Unsafe: a pointer to a local for the call. Safe: `notify_check` writes one `Int32` there and keeps nothing.
        return unsafe notifyCheck(token, &changed) == 0 && changed != 0
    }
    #else
    static func check() -> Bool { false }
    #endif
}

#if canImport(Darwin)
/// `notify_register_check(3)`: a token whose checks report the named notification. Not in Swift's Darwin module.
@_extern(c, "notify_register_check")
private func notifyRegisterCheck(_ name: UnsafePointer<CChar>, _ token: UnsafeMutablePointer<Int32>) -> UInt32

/// `notify_check(3)`: whether the token's notification was posted since its last check.
@_extern(c, "notify_check")
private func notifyCheck(_ token: Int32, _ check: UnsafeMutablePointer<Int32>) -> UInt32
#endif

/// Foundation's rules for naming a zone.
package enum TimeZoneNames {
    /// Where the system keeps its zones' TZif files (`Area/City` below it).
    static var zoneDirectory: String { "/usr/share/zoneinfo" }

    /// `TimeZone.current`'s choice from the variables' values (`nil`: unset).
    static func current(zoneFile: [UInt8]?, zone: [UInt8]?) -> TimeZoneRules {
        if let zoneFile, let rules = rules(String(decoding: zoneFile, as: UTF8.self)) { return rules }
        if let zone {
            let name = String(decoding: zone, as: UTF8.self)
            if let full = abbreviations[name], let rules = rules(full) { return rules }
            if let rules = rules(name) { return rules }
        }
        return (try? read("/etc/localtime")) ?? .utc
    }

    /// Foundation's `TimeZoneCache.fixed(_:)`: `GMT`, an offset, or a zone's file.
    static func rules(_ identifier: String) -> TimeZoneRules? {
        if identifier == "GMT" { return .utc }
        if let offset = offset(identifier) { return TimeZoneRules(fixedOffset: offset) }
        // The files Foundation knows by name: every TZif file below the zone directory but `posixrules`, by its exact
        // path (checked over all 599 of macOS's).
        let components = identifier.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !identifier.isEmpty, identifier != "posixrules",
              components.allSatisfy({ !$0.isEmpty && !$0.elementsEqual("..".utf8) && !$0.elementsEqual(".".utf8) }),
              isListedExactly(components)
        else { return nil }
        return try? read("\(zoneDirectory)/\(identifier)")
    }

    /// Foundation's `TimeZone.tryParseGMTName`: `GMT` or `UTC`, alone or with a sign, then an hour of one or two
    /// digits up to 18 and optionally minutes (two digits, after a `:` or `.`, or straight after a two-digit hour);
    /// seconds east of UTC. As Foundation's, quirks included (`GMT+5::30` is 5:30; `GMT+05:99` is 6:39).
    package static func offset(_ name: String) -> Int? {
        let bytes = Array(name.utf8)
        let count = bytes.count
        guard count >= 3, count <= 9, bytes.allSatisfy({ $0 < 0x80 }),
              bytes[..<3].elementsEqual("GMT".utf8) || bytes[..<3].elementsEqual("UTC".utf8)
        else { return nil }
        if count == 3 { return 0 }
        guard count >= 5, bytes[3] == UInt8(ascii: "+") || bytes[3] == UInt8(ascii: "-") else { return nil }
        let sign = bytes[3] == UInt8(ascii: "-") ? -1 : 1
        func digit(_ byte: UInt8) -> Int? { byte &- 0x30 < 10 ? Int(byte &- 0x30) : nil }
        func isPunctuation(_ byte: UInt8) -> Bool { byte == UInt8(ascii: ":") || byte == UInt8(ascii: ".") }
        guard let first = digit(bytes[4]) else { return nil }
        if count == 5 { return sign * first * 3600 }
        let hours: Int
        let twoDigitHour: Bool
        if let second = digit(bytes[5]) {
            hours = first * 10 + second
            twoDigitHour = true
        } else if isPunctuation(bytes[5]) {
            hours = first
            twoDigitHour = false
        } else {
            return nil
        }
        guard hours <= 18 else { return nil }
        if twoDigitHour, count == 6 { return sign * hours * 3600 }
        guard count >= 8 else { return nil }
        var index = 6
        if bytes[index] &- 0x30 <= 5, count == 8 {
            // The minutes' first digit, 0 through 5, straight after the hour.
        } else if isPunctuation(bytes[index]), count == 9 {
            index += 1
        } else {
            return nil
        }
        // After punctuation Foundation doesn't check the minutes' first character at all: it takes `byte - "0"`
        // (`GMT+05:99` is 6:39, `GMT+05::5` 6:45), and traps below "0" or past "H" (its `UInt8` arithmetic): those are
        // nil here.
        let tensByte = bytes[index]
        guard tensByte >= 0x30, tensByte <= 0x48, let ones = digit(bytes[index + 1]) else { return nil }
        let minutes = Int(tensByte &- 0x30) * 10 + ones
        if hours == 18, minutes != 0 { return nil }
        return sign * (hours * 3600 + minutes * 60)
    }

    /// Whether each component names an entry of its directory under the zone directory with exactly those bytes: a
    /// case-insensitive volume opens `america/new_york`, which Foundation doesn't know.
    static func isListedExactly(_ components: [Substring.UTF8View]) -> Bool {
        var directory = zoneDirectory
        for component in components {
            guard listsEntry(directory, Array(component)) else { return false }
            directory += "/" + String(decoding: component, as: UTF8.self)
        }
        return true
    }

    /// Whether the directory at `path` lists an entry named `name`, byte for byte.
    static func listsEntry(_ path: String, _ name: [UInt8]) -> Bool {
        // Unsafe: `opendir` returns a stream pointer. Safe: checked for `nil`; closed once (the `defer`) on every path.
        guard let stream = unsafe opendir(path) else { return false }
        // Unsafe: `closedir` on the stream. Safe: open until then, closed exactly once.
        defer { unsafe _ = closedir(stream) }
        // Unsafe: `readdir` on the stream. Safe: the entry is valid for this iteration only, where it's used.
        while let entry = unsafe readdir(stream) {
            // Unsafe: the entry's name as a C string. Safe: `d_name` is NUL-terminated within the entry, read inside
            // this iteration's closure only.
            let matches = unsafe withUnsafePointer(to: entry.pointee.d_name) { tuple in
                let listed = unsafe UnsafeRawPointer(tuple)
                let length = unsafe strlen(listed.assumingMemoryBound(to: CChar.self))
                return unsafe length == name.count && UnsafeRawBufferPointer(start: listed, count: length).elementsEqual(name)
            }
            if matches { return true }
        }
        return false
    }

    /// The rules of the TZif file at `path` (at most 1 MiB: the largest zone is about 4 KiB).
    static func read(_ path: String) throws -> TimeZoneRules {
        let bytes = try InputFile.contents(of: FilePath(path), maximumCount: 1 << 20)
        return try TimeZoneRules(tzif: bytes.span.bytes)
    }

    /// Whether a cached variable's bytes are `value`'s (both absent, or the same bytes).
    static func matches(_ cached: [UInt8]?, _ value: UnsafePointer<CChar>?) -> Bool {
        guard let cached, let value = unsafe value else { return unsafe cached == nil && value == nil }
        // Unsafe: the string's bytes, up to `cached.count + 1`. Safe: read in order, stopping at the first difference,
        // so never past its terminator (no byte of `cached` is 0: it was copied up to the terminator).
        for index in cached.indices {
            guard unsafe UInt8(bitPattern: value[index]) == cached[index] else { return false }
        }
        return unsafe value[cached.count] == 0
    }

    /// Foundation's default `TimeZone.abbreviationDictionary` (swift-foundation's `defaultAbbreviations`), which `TZ`
    /// is looked up in first: `TZ=EST` is New York, not the fixed `EST` zone. Checked against Foundation's in tests.
    package static let abbreviations: [String: String] = [
        "ADT": "America/Halifax", "AKDT": "America/Juneau", "AKST": "America/Juneau",
        "ART": "America/Argentina/Buenos_Aires", "AST": "America/Halifax", "BDT": "Asia/Dhaka",
        "BRST": "America/Sao_Paulo", "BRT": "America/Sao_Paulo", "BST": "Europe/London", "CAT": "Africa/Harare",
        "CDT": "America/Chicago", "CEST": "Europe/Paris", "CET": "Europe/Paris", "CLST": "America/Santiago",
        "CLT": "America/Santiago", "COT": "America/Bogota", "CST": "America/Chicago", "EAT": "Africa/Addis_Ababa",
        "EDT": "America/New_York", "EEST": "Europe/Athens", "EET": "Europe/Athens", "EST": "America/New_York",
        "GMT": "GMT", "GST": "Asia/Dubai", "HKT": "Asia/Hong_Kong", "HST": "Pacific/Honolulu", "ICT": "Asia/Bangkok",
        "IRST": "Asia/Tehran", "IST": "Asia/Kolkata", "JST": "Asia/Tokyo", "KST": "Asia/Seoul",
        "MDT": "America/Denver", "MSD": "Europe/Moscow", "MSK": "Europe/Moscow", "MST": "America/Phoenix",
        "NDT": "America/St_Johns", "NST": "America/St_Johns", "NZDT": "Pacific/Auckland", "NZST": "Pacific/Auckland",
        "PDT": "America/Los_Angeles", "PET": "America/Lima", "PHT": "Asia/Manila", "PKT": "Asia/Karachi",
        "PST": "America/Los_Angeles", "SGT": "Asia/Singapore", "TRT": "Europe/Istanbul", "UTC": "UTC",
        "WAT": "Africa/Lagos", "WEST": "Europe/Lisbon", "WET": "Europe/Lisbon", "WIT": "Asia/Jakarta",
    ]
}
