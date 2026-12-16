// A time zone's rules without Foundation: its UTC offsets over time, from a TZif file (RFC 8536, the system's
// `/usr/share/zoneinfo`) or a POSIX `TZ` string, and conversions both ways between UTC and local wall-clock time.
// Parsing only: Disk loads the files (`TimeZoneRules.current`, `TimeZoneRules(identifier:)`).

/// A time zone's rules: the UTC offset in effect at every moment, from the transitions of a TZif file (RFC 8536: the
/// system's `/usr/share/zoneinfo`) and the POSIX `TZ` rule its footer gives for times after them, or from a rule alone.
///
/// ```swift
/// let zone = try TimeZoneRules(tzif: file.bytes)
/// let local = seconds + Int64(zone.offset(atSecondsSince1970: seconds))   // UTC to wall clock
/// let utc = zone.secondsSince1970(local: wall)                            // wall clock to UTC
/// ```
///
/// Wall-clock time to UTC resolves the times a transition skips or repeats as Foundation's `Calendar.date(from:)`
/// does: a skipped time (02:30 when clocks spring forward at 02:00) reads with the offset before the transition, so it
/// names the moment an hour after 01:30; a repeated time (01:30 when clocks fall back at 02:00) is its first occurrence.
/// Leap seconds in a file (the `right/` zones', which macOS doesn't ship) are ignored, as Foundation ignores them;
/// tzcode's `localtime` would apply them.
public struct TimeZoneRules: Sendable, Hashable {
    /// UTC seconds at which the offset changes, ascending; transitions that leave the offset as it was are dropped.
    let transitions: [Int64]
    /// The offset (seconds east of UTC) before each transition, then the one after the last: `offsets[i]` is in effect
    /// until `transitions[i]`, and `offsets[transitions.count]` after the last.
    let offsets: [Int32]
    /// Wall-clock thresholds: a wall time below `thresholds[i]` (and at or above the one before) reads with
    /// `offsets[i]`. Each is its transition plus the larger of the offsets on either side, kept nondecreasing.
    let thresholds: [Int64]
    /// The POSIX rule for times after the last transition (all times, if there are none); `nil`: the last offset.
    let rule: Rule?

    /// A wall-clock time's period: a run of local times around it that all read with the same offset, and only with it.
    public struct LocalPeriod: Sendable, Hashable {
        /// The local times (seconds since 1970 read on the wall clock, as if they were UTC).
        public var local: Range<Int64>
        /// Seconds east of UTC: a local time in ``local`` is `local - offset` in UTC.
        public var offset: Int

        /// A period of local times reading with `offset`.
        ///
        /// - Parameters:
        ///   - local: The local times.
        ///   - offset: Seconds east of UTC.
        public init(local: Range<Int64>, offset: Int) {
            self.local = local
            self.offset = offset
        }
    }

    /// UTC: offset 0 at every moment.
    public static var utc: TimeZoneRules {
        TimeZoneRules(fixedOffset: 0)
    }

    /// The same offset at every moment (Foundation's `GMT+5`, `UTC-03:30`).
    ///
    /// - Parameter seconds: Seconds east of UTC.
    /// - Precondition: `seconds` is less than 26 hours from 0, as a TZif offset is.
    public init(fixedOffset seconds: Int) {
        precondition(seconds > -93_600 && seconds < 93_600, "an offset of 26 hours or more")
        self.init(transitions: [], offsets: [Int32(seconds)], thresholds: [], rule: nil)
    }

    init(transitions: [Int64], offsets: [Int32], thresholds: [Int64], rule: Rule?) {
        self.transitions = transitions
        self.offsets = offsets
        self.thresholds = thresholds
        self.rule = rule
    }

    /// The rules of a TZif file (RFC 8536, versions 1 through 4): its 64-bit data from version 2 on (the 32-bit data of
    /// version 1 otherwise), and the POSIX rule in its footer for times after its last transition.
    ///
    /// - Parameter data: The file's bytes.
    /// - Throws: ``BytesError/mismatch`` if it isn't TZif; ``BytesError/insufficientData`` if it ends early;
    ///   ``BytesError/invalidValue`` for a time type out of range, transitions out of order, an offset of 26 hours or
    ///   more, or a footer that isn't a POSIX rule.
    public init(tzif data: RawSpan) throws(BytesError) {
        var reader = BigEndianBytesReader(data)
        let first = try Self.header(&reader)
        guard first.version != 0 else {
            self = try Self.body(&reader, first, timeSize: 4)
            return
        }
        // Version 2 and later: the version 1 data first, for old readers, then the 64-bit data and a footer, a POSIX
        // rule between newlines (empty: none).
        try reader.skip(byteCount: first.byteCount(timeSize: 4))
        let second = try Self.header(&reader)
        let table = try Self.body(&reader, second, timeSize: 8)
        try reader.expect(Byte(0x0A))
        let footer = reader.remainingBytes
        var length = 0
        while length < footer.byteCount, footer.byte(at: length) != 0x0A {
            length &+= 1
        }
        guard length < footer.byteCount else { throw .insufficientData }
        try self.init(
            transitions: table.transitions, offsets: table.offsets, thresholds: table.thresholds,
            rule: length == 0 ? nil : Rule(posix: footer.extracting(first: length))
        )
    }

    /// The rules of a POSIX `TZ` string alone (`EST5EDT,M3.2.0,M11.1.0`; the footer of a TZif file), with RFC 8536's
    /// extensions: quoted names (`<+1030>`) and transition times from −167 through 167 hours.
    ///
    /// - Parameter text: The string's bytes, without a leading `:`.
    /// - Throws: ``BytesError/invalidValue`` if it isn't a rule.
    public init(posixRule text: RawSpan) throws(BytesError) {
        try self.init(transitions: [], offsets: [0], thresholds: [], rule: Rule(posix: text))
    }

    /// Seconds east of UTC at a moment: what to add to UTC for the local wall-clock time.
    ///
    /// - Parameter seconds: The moment, seconds since 1970-01-01 00:00:00 UTC.
    /// - Returns: The offset, daylight saving time included.
    public func offset(atSecondsSince1970 seconds: Int64) -> Int {
        if let last = transitions.last, seconds < last || rule == nil {
            return Int(offsets[Self.upperBound(transitions, seconds)])
        }
        guard let rule else { return Int(offsets[0]) }
        guard let daylight = rule.daylight else { return Int(rule.standard) }
        let after = transitions.last ?? .min
        let year = Self.year(ofLocal: Self.clamped(seconds) &+ Int64(rule.standard))
        let changes = rule.changes(around: year, daylight)
        var offset: Int32? = transitions.isEmpty ? nil : offsets[offsets.count &- 1]
        for index in changes.indices where changes[index].time > after {
            if offset == nil { offset = changes[index].before }
            if changes[index].time <= seconds { offset = changes[index].after }
        }
        return Int(offset ?? rule.standard)
    }

    /// The UTC moment a local wall-clock time names; a time a transition skips or repeats reads as `Calendar` reads it
    /// (the type's description).
    ///
    /// - Parameter local: The wall-clock time as seconds since 1970 read as if it were UTC.
    /// - Returns: Seconds since 1970-01-01 00:00:00 UTC.
    public func secondsSince1970(local: Int64) -> Int64 {
        local &- Int64(period(containingLocal: local).offset)
    }

    /// The period around a local wall-clock time: a run of local times reading with its offset, for callers converting
    /// many nearby times (a directory's DOS times) to answer most without asking again.
    ///
    /// A rule's years are computed within ±2⁶⁰ seconds of 1970 (±36 billion years, as far as the TZif times reach):
    /// farther times read as the nearest end of that range does, and their period runs to the end of `Int64`.
    ///
    /// - Parameter local: The wall-clock time as seconds since 1970 read as if it were UTC.
    /// - Returns: Local times around it (it included, unless it's `Int64.max`, which no range holds) and the offset
    ///   they read with.
    public func period(containingLocal local: Int64) -> LocalPeriod {
        if let last = thresholds.last, local < last || rule == nil {
            let index = Self.upperBound(thresholds, local)
            return LocalPeriod(
                local: (index == 0 ? .min : thresholds[index &- 1])..<(index == thresholds.count ? .max : thresholds[index]),
                offset: Int(offsets[index])
            )
        }
        guard let rule else { return LocalPeriod(local: Int64.min..<Int64.max, offset: Int(offsets[0])) }
        let start = thresholds.last ?? .min
        guard let daylight = rule.daylight else { return LocalPeriod(local: start..<Int64.max, offset: Int(rule.standard)) }
        // The rule's changes after the table, in order, for the years around the local time's.
        let after = transitions.last ?? .min
        let inRange = Self.clamped(local)
        // A time past the range reads as its end does, over the rest of `Int64`.
        func extended(_ range: Range<Int64>) -> Range<Int64> {
            local > inRange ? range.lowerBound..<Int64.max : local < inRange ? Int64.min..<range.upperBound : range
        }
        let changes = rule.changes(around: Self.year(ofLocal: inRange), daylight)
        var low = start
        var isFirst = true
        // The offset in effect, as `offset(atSecondsSince1970:)` tracks it: the table's last, else the first change's
        // own `before`. Not each change's `before`: a rule whose start and end swap order between years has two
        // changes in a row to one offset.
        var offset: Int32? = transitions.isEmpty ? nil : offsets[offsets.count &- 1]
        for index in changes.indices where changes[index].time > after {
            let change = changes[index]
            let before = offset ?? change.before
            offset = change.after
            if before == change.after { continue }
            let threshold = max(low, change.time &+ Int64(max(before, change.after)))
            if inRange < threshold {
                // Before the window's first change, the period's start isn't known (a rule alone): only `local`'s.
                let lower = !isFirst || !transitions.isEmpty ? low : inRange
                return LocalPeriod(local: extended(lower..<threshold), offset: Int(before))
            }
            low = threshold
            isFirst = false
        }
        return LocalPeriod(local: extended(low..<max(low, inRange) &+ 1), offset: Int(offset ?? rule.standard))
    }

    /// The range of times a rule's years are computed in: ±2⁶⁰ seconds, as TZif times are.
    static var limit: Int64 { 1 << 60 }

    /// `seconds` within ±``limit``.
    static func clamped(_ seconds: Int64) -> Int64 { min(max(seconds, -limit), limit) }

    /// The first index whose value is above `value` (the count if none is).
    static func upperBound(_ values: [Int64], _ value: Int64) -> Int {
        var low = 0
        var high = values.count
        while low < high {
            let middle = (low &+ high) &>> 1
            if values[middle] <= value { low = middle &+ 1 } else { high = middle }
        }
        return low
    }

    /// The civil year of a local time read as UTC.
    static func year(ofLocal seconds: Int64) -> Int64 {
        UTCDateTime.civilDate(daysSince1970: UTCDateTime.daysAndSecond(secondsSince1970: seconds).days).year
    }
}

// MARK: - TZif

extension TimeZoneRules {
    /// A TZif header's version and counts.
    struct Header {
        var version: UInt8
        var utIndicators: Int
        var standardIndicators: Int
        var leapSeconds: Int
        var times: Int
        var types: Int
        var characters: Int

        /// The bytes of the data after the header, with times of `timeSize` bytes.
        func byteCount(timeSize: Int) -> Int {
            times &* (timeSize &+ 1) &+ types &* 6 &+ characters &+ leapSeconds &* (timeSize &+ 4) &+ standardIndicators
                &+ utIndicators
        }
    }

    static func header(_ reader: inout BigEndianBytesReader) throws(BytesError) -> Header {
        try reader.expect("TZif")
        let version = try reader.read(UInt8.self)
        try reader.skip(byteCount: 15)
        // Each count is at most the input's size: anything larger runs out of data where it's read.
        func count(_ reader: inout BigEndianBytesReader) throws(BytesError) -> Int {
            let value = try reader.read(UInt32.self)
            guard value <= 1 << 30 else { throw .insufficientData }
            return Int(value)
        }
        return try Header(
            version: version, utIndicators: count(&reader), standardIndicators: count(&reader),
            leapSeconds: count(&reader), times: count(&reader), types: count(&reader), characters: count(&reader)
        )
    }

    /// The data after a header: transitions, their types, the types' offsets, then names, leap seconds, and indicators,
    /// skipped. The rules without a footer's.
    static func body(_ reader: inout BigEndianBytesReader, _ header: Header, timeSize: Int) throws(BytesError) -> TimeZoneRules {
        guard header.types >= 1, reader.remainingByteCount >= header.byteCount(timeSize: timeSize) else {
            throw header.types >= 1 ? .insufficientData : .invalidValue
        }
        var times = [Int64]()
        times.reserveCapacity(header.times)
        for _ in 0..<header.times {
            let time = try timeSize == 8 ? try reader.read(Int64.self) : Int64(reader.read(Int32.self))
            // Ascending (RFC 8536 requires it), and within ±2^60: sums with offsets can't overflow.
            guard time > (times.last ?? .min), time.magnitude <= 1 << 60 else { throw .invalidValue }
            times.append(time)
        }
        var typeIndices = [UInt8]()
        typeIndices.reserveCapacity(header.times)
        for _ in 0..<header.times {
            let index = try reader.read(UInt8.self)
            guard Int(index) < header.types else { throw .invalidValue }
            typeIndices.append(index)
        }
        var typeOffsets = [Int32]()
        typeOffsets.reserveCapacity(header.types)
        for _ in 0..<header.types {
            let offset = try reader.read(Int32.self)
            try reader.skip(byteCount: 2) // Whether it's daylight saving time, and its name's index.
            // RFC 8536: −25:59:59 through 25:59:59.
            guard offset >= -93_599, offset <= 93_599 else { throw .invalidValue }
            typeOffsets.append(offset)
        }
        try reader.skip(
            byteCount: header.characters &+ header.leapSeconds &* (timeSize &+ 4) &+ header.standardIndicators
                &+ header.utIndicators
        )
        // Times before the first transition read with type 0 (RFC 8536, 3.2).
        var transitions = [Int64]()
        var offsets = [typeOffsets[0]]
        var thresholds = [Int64]()
        transitions.reserveCapacity(header.times)
        offsets.reserveCapacity(header.times &+ 1)
        thresholds.reserveCapacity(header.times)
        for (time, index) in zip(times, typeIndices) {
            let before = offsets[offsets.count &- 1]
            let after = typeOffsets[Int(index)]
            guard after != before else { continue } // A change of name or of DST alone: no time reads differently.
            transitions.append(time)
            offsets.append(after)
            thresholds.append(max(thresholds.last ?? .min, time &+ Int64(max(before, after))))
        }
        return TimeZoneRules(transitions: transitions, offsets: offsets, thresholds: thresholds, rule: nil)
    }
}

// MARK: - POSIX rules

extension TimeZoneRules {
    /// A POSIX `TZ` rule: standard time's offset, and daylight saving time's with the days and times it starts and
    /// ends each year.
    struct Rule: Sendable, Hashable {
        /// Standard time, seconds east of UTC (the string's sign is the other way).
        var standard: Int32
        var daylight: Daylight?

        struct Daylight: Sendable, Hashable {
            /// Daylight saving time, seconds east of UTC.
            var offset: Int32
            var start: Change
            var end: Change
        }

        /// A day of the year and a local time on it (seconds from midnight, −167 through 167 hours).
        struct Change: Sendable, Hashable {
            var day: Day
            var time: Int32
        }

        enum Day: Sendable, Hashable {
            /// `Jn`: day 1 through 365, February 29 never counted.
            case julian(Int)
            /// `n`: day 0 through 365, February 29 counted.
            case ordinal(Int)
            /// `Mm.w.d`: weekday `d` (0 is Sunday) of week `w` (1 through 5; 5 is the last) of month `m`.
            case weekday(month: Int, week: Int, day: Int)
        }

        /// One change of offset: at `time` (UTC), from `before` to `after`.
        struct Transition {
            var time: Int64
            var before: Int32
            var after: Int32
        }

        /// The year's two changes, in order: start in standard time, end in daylight saving time (POSIX's reading). A
        /// pair, not an array: nothing allocated per lookup.
        func changes(in year: Int64, _ daylight: Daylight) -> (Transition, Transition) {
            let start = Transition(
                time: Self.days(daylight.start.day, year) &* 86_400 &+ Int64(daylight.start.time) &- Int64(standard),
                before: standard, after: daylight.offset
            )
            let end = Transition(
                time: Self.days(daylight.end.day, year) &* 86_400 &+ Int64(daylight.end.time) &- Int64(daylight.offset),
                before: daylight.offset, after: standard
            )
            return start.time <= end.time ? (start, end) : (end, start)
        }

        /// The changes of the years before, of, and after `year`, in order (a time past 24 hours can carry a change
        /// into the next year: sorted, not assumed).
        func changes(around year: Int64, _ daylight: Daylight) -> InlineArray<6, Transition> {
            let (a, b) = changes(in: year &- 1, daylight)
            let (c, d) = changes(in: year, daylight)
            let (e, f) = changes(in: year &+ 1, daylight)
            var all: InlineArray<6, Transition> = [a, b, c, d, e, f]
            for index in 1..<6 {
                var position = index
                while position > 0, all[position &- 1].time > all[position].time {
                    all.swapAt(position &- 1, position)
                    position &-= 1
                }
            }
            return all
        }

        /// Days since 1970 of a rule's day in `year`.
        static func days(_ day: Day, _ year: Int64) -> Int64 {
            let january1 = UTCDateTime.daysSince1970(year: year, month: 1, day: 1)
            switch day {
            case let .julian(number):
                let leap = UTCDateTime.isLeapYear(Int(truncatingIfNeeded: year))
                return january1 &+ Int64(number &- 1) &+ (leap && number >= 60 ? 1 : 0)
            case let .ordinal(number):
                return january1 &+ Int64(number)
            case let .weekday(month, week, weekday):
                let first = UTCDateTime.daysSince1970(year: year, month: month, day: 1)
                let lastDay = UTCDateTime.dayCount(inMonth: month, year: Int(truncatingIfNeeded: year))
                var day = (weekday &- UTCDateTime.weekday(daysSince1970: first) &+ 7) % 7 &+ (week &- 1) &* 7
                while day >= lastDay {
                    day &-= 7 // Week 5 is the last: the fourth when the month has no fifth.
                }
                return first &+ Int64(day)
            }
        }

        /// Parses `std offset [dst [offset] [,start[/time],end[/time]]]`.
        init(posix text: RawSpan) throws(BytesError) {
            var cursor = Cursor(position: 0)
            try cursor.name(text)
            standard = try -cursor.duration(text, maximumHours: 24)
            guard cursor.position < text.byteCount else {
                daylight = nil
                return
            }
            try cursor.name(text)
            var offset = standard &+ 3600 // An hour ahead unless the rule says.
            if cursor.position < text.byteCount, text.byte(at: cursor.position) != UInt8(ascii: ",") {
                offset = try -cursor.duration(text, maximumHours: 24)
            }
            let start: Change
            let end: Change
            if cursor.position == text.byteCount {
                // No dates: the United States' since 2007, as glibc and tzcode assume.
                start = Change(day: .weekday(month: 3, week: 2, day: 0), time: 7200)
                end = Change(day: .weekday(month: 11, week: 1, day: 0), time: 7200)
            } else {
                try cursor.expect(text, ",")
                start = try cursor.change(text)
                try cursor.expect(text, ",")
                end = try cursor.change(text)
                guard cursor.position == text.byteCount else { throw .invalidValue }
            }
            daylight = Daylight(offset: offset, start: start, end: end)
        }

        /// A position in a rule's text, and its grammar.
        struct Cursor {
            var position: Int

            func peek(_ text: RawSpan) -> UInt8? {
                position < text.byteCount ? text.byte(at: position) : nil
            }

            mutating func expect(_ text: RawSpan, _ character: Unicode.Scalar) throws(BytesError) {
                guard peek(text) == UInt8(ascii: character) else { throw .invalidValue }
                position &+= 1
            }

            /// A zone's name: letters, or anything but `>` between `<` and `>` (`<+1030>`).
            mutating func name(_ text: RawSpan) throws(BytesError) {
                let start = position
                if peek(text) == UInt8(ascii: "<") {
                    position &+= 1
                    while let byte = peek(text), byte != UInt8(ascii: ">") {
                        guard byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") || Self.isLetter(byte) || Self.isDigit(byte)
                        else { throw .invalidValue }
                        position &+= 1
                    }
                    try expect(text, ">")
                    guard position &- start > 2 else { throw .invalidValue }
                } else {
                    while let byte = peek(text), Self.isLetter(byte) {
                        position &+= 1
                    }
                    guard position > start else { throw .invalidValue }
                }
            }

            /// `[+-]hh[:mm[:ss]]` in seconds, hours at most `maximumHours`.
            mutating func duration(_ text: RawSpan, maximumHours: Int) throws(BytesError) -> Int32 {
                var sign: Int32 = 1
                if let byte = peek(text), byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") {
                    sign = byte == UInt8(ascii: "-") ? -1 : 1
                    position &+= 1
                }
                var seconds = try number(text, maximum: maximumHours) &* 3600
                if peek(text) == UInt8(ascii: ":") {
                    position &+= 1
                    seconds &+= try number(text, maximum: 59) &* 60
                    if peek(text) == UInt8(ascii: ":") {
                        position &+= 1
                        seconds &+= try number(text, maximum: 59)
                    }
                }
                return sign &* Int32(seconds)
            }

            /// A day and an optional `/time` (02:00 if none).
            mutating func change(_ text: RawSpan) throws(BytesError) -> Change {
                let day: Day
                switch peek(text) {
                case UInt8(ascii: "J"):
                    position &+= 1
                    let number = try number(text, maximum: 365)
                    guard number >= 1 else { throw .invalidValue }
                    day = .julian(number)
                case UInt8(ascii: "M"):
                    position &+= 1
                    let month = try number(text, maximum: 12)
                    try expect(text, ".")
                    let week = try number(text, maximum: 5)
                    try expect(text, ".")
                    let weekday = try number(text, maximum: 6)
                    guard month >= 1, week >= 1 else { throw .invalidValue }
                    day = .weekday(month: month, week: week, day: weekday)
                default:
                    day = try .ordinal(number(text, maximum: 365))
                }
                var time: Int32 = 7200
                if peek(text) == UInt8(ascii: "/") {
                    position &+= 1
                    time = try duration(text, maximumHours: 167)
                }
                return Change(day: day, time: time)
            }

            /// One to three decimal digits, at most `maximum`.
            mutating func number(_ text: RawSpan, maximum: Int) throws(BytesError) -> Int {
                var value = 0
                var digits = 0
                while digits < 3, let byte = peek(text), Self.isDigit(byte) {
                    value = value &* 10 &+ Int(byte &- UInt8(ascii: "0"))
                    digits &+= 1
                    position &+= 1
                }
                guard digits > 0, value <= maximum else { throw .invalidValue }
                return value
            }

            static func isLetter(_ byte: UInt8) -> Bool { (byte | 0x20) &- UInt8(ascii: "a") < 26 }
            static func isDigit(_ byte: UInt8) -> Bool { byte &- UInt8(ascii: "0") < 10 }
        }
    }
}
