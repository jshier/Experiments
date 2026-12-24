internal import HTTPBytes

/// A date as curl reads one (`curl_getdate`): words and numbers in almost any order, the time and zone optional.
///
/// `Sun, 06 Nov 1994 08:49:37 GMT`, `06 Nov 1994`, `Nov 6 1994 8:49 PST`, `19941106 08:49:37 +0200`. (Not ISO 8601's, with its dashes.)
package enum LooseDate {
    private static var days: StaticString { "mon tue wed thu fri sat sun monday tuesday wednesday thursday friday saturday sunday" }
    private static var months: StaticString { "jan feb mar apr may jun jul aug sep oct nov dec" }

    /// Minutes to add to a zone's time for UTC's, by curl's table (which knows it only in capitals, and a letter for each hour).
    private static func zone(_ name: ArraySlice<UInt8>) -> Int? {
        if name.count == 1 {
            // The military's: A is an hour before UTC, M twelve, N an hour after it, Y twelve; J is where one stands.
            switch name.first! {
            case let letter where (0x41...0x49).contains(letter): return -60 * (Int(letter) - 0x40)
            case let letter where (0x4B...0x4D).contains(letter): return -60 * (Int(letter) - 0x41)
            case let letter where (0x4E...0x59).contains(letter): return 60 * (Int(letter) - 0x4D)
            case 0x5A: return 0
            default: return nil
            }
        }
        return switch String(decoding: name, as: UTF8.self) {
        case "GMT", "UT", "UTC", "WET": 0
        case "WAT": 60
        case "AST": 240
        case "ADT": 180
        case "EST": 300
        case "EDT": 240
        case "CST": 360
        case "CDT": 300
        case "MST": 420
        case "MDT": 360
        case "PST": 480
        case "PDT": 420
        case "YST": 540
        case "YDT": 480
        case "HST", "CAT", "AHST": 600
        case "HDT": 540
        case "NT": 660
        case "IDLW": 720
        case "BST", "CET", "MET", "MEWT", "FWT": -60
        case "MEST", "CEST", "MESZ", "FST", "EET": -120
        case "WAST": -420
        case "WADT", "CCT": -480
        case "JST": -540
        case "EAST", "GST": -600
        case "EADT": -660
        case "NZT", "NZST", "IDLE": -720
        case "NZDT": -780
        default: nil
        }
    }

    /// The place of `word` among those in `table`, whatever its case.
    private static func index(of word: ArraySlice<UInt8>, in table: StaticString) -> Int? {
        let lowered = word.map { $0 | 0x20 }
        return table.description.utf8.split(separator: 0x20).firstIndex { $0.elementsEqual(lowered) }
    }

    /// Seconds since 1970, or `nil` for what isn't a date.
    package static func parse(_ text: [UInt8]) -> Int? {
        var day: Int?, month: Int?, year: Int?, zone: Int?, time: (hour: Int, minute: Int, second: Int)?
        var hasWeekday = false, expectsYear = false
        var position = 0, part = 0
        func isDigit(_ index: Int) -> Bool { index < text.count && text[index] &- 0x30 < 10 }
        func isLetter(_ index: Int) -> Bool { index < text.count && (text[index] | 0x20) &- 0x61 < 26 }
        while part < 6 {
            while position < text.count, !isDigit(position), !isLetter(position) { position += 1 }
            guard position < text.count else { break }
            let start = position
            part += 1
            if isLetter(position) {
                while isLetter(position) { position += 1 }
                let word = text[start..<position]
                if !hasWeekday, index(of: word, in: days) != nil {
                    hasWeekday = true
                } else if month == nil, let found = index(of: word, in: months) {
                    month = found + 1
                } else if zone == nil, let found = Self.zone(word) {
                    zone = found * 60
                } else {
                    return nil
                }
                continue
            }
            if time == nil, let (found, end) = clock(text, start) {
                time = found
                position = end
                continue
            }
            while isDigit(position) { position += 1 }
            let count = position - start
            guard count <= 8, let value = Int(String(decoding: text[start..<position], as: UTF8.self)) else { return nil }
            if zone == nil, count == 4, value <= 1400, start > 0, text[start - 1] == UInt8(ascii: "+") || text[start - 1] == UInt8(ascii: "-") {
                let offset = (value / 100 * 60 + value % 100) * 60
                zone = text[start - 1] == UInt8(ascii: "+") ? -offset : offset
                continue
            }
            if count == 8, year == nil, month == nil, day == nil {
                (year, month, day) = (value / 10000, value % 10000 / 100, value % 100)
                continue
            }
            if !expectsYear, day == nil {
                expectsYear = true
                if value > 0, value < 32 {
                    day = value
                    continue
                }
            }
            guard expectsYear, year == nil else { return nil }
            year = value < 100 ? value + (value >= 70 ? 1900 : 2000) : value
            if day == nil { expectsYear = false }
        }
        guard let day, let month, let year, year >= 1583, day <= 31, (1...12).contains(month) else { return nil }
        // (A day past its month's end is one of the next month, as with C's calendar.)
        return secondsSince1970(year, month, day) + (time.map { ($0.hour * 60 + $0.minute) * 60 + $0.second } ?? 0) + (zone ?? 0)
    }

    /// `H:MM`, `HH:MM:SS`, and the like.
    private static func clock(_ text: [UInt8], _ start: Int) -> ((hour: Int, minute: Int, second: Int), Int)? {
        var position = start
        /// One or two digits, no more than `limit`.
        func number(_ limit: Int) -> Int? {
            guard position < text.count, text[position] &- 0x30 < 10 else { return nil }
            var value = Int(text[position] &- 0x30)
            position += 1
            if position < text.count, text[position] &- 0x30 < 10 {
                value = value * 10 + Int(text[position] &- 0x30)
                position += 1
            }
            return value <= limit ? value : nil
        }
        guard let hour = number(23), position < text.count, text[position] == UInt8(ascii: ":") else { return nil }
        position += 1
        guard let minute = number(59) else { return nil }
        guard position < text.count, text[position] == UInt8(ascii: ":") else { return ((hour, minute, 0), position) }
        let end = position
        position += 1
        guard let second = number(60) else { return ((hour, minute, 0), end) }
        return ((hour, minute, second), position)
    }

    /// Midnight of a day in the Gregorian calendar.
    private static func secondsSince1970(_ year: Int, _ month: Int, _ day: Int) -> Int {
        // Years from March, so that a leap day is the last.
        let year = month > 2 ? year : year - 1, era = year / 400, yearOfEra = year - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return (era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468) * 86400
    }
}
