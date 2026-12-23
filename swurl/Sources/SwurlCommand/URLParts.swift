/// A URL's parts as `%{url.…}` shows them: what curl's URL parser keeps, with its guessed scheme and default port.
struct URLParts {
    var scheme, user, password, host, port, path, query, fragment, zoneID: [UInt8]?

    /// `nil` for what curl refuses: blanks and controls, a bad port, an unclosed bracket.
    init?(_ url: [UInt8], pathAsIs: Bool = false) {
        if url.isEmpty || url.contains(where: { $0 <= 0x20 || $0 == 0x7F }) { return nil }
        var rest = url[...]
        if let colon = rest.firstIndex(of: 0x3A), colon > 0, colon + 2 < url.count, url[colon + 1] == 0x2F,
           url[colon + 2] == 0x2F, url[..<colon].allSatisfy({ Self.isSchemeByte($0) }) {
            scheme = url[..<colon].map { $0 &- 0x41 < 26 ? $0 | 0x20 : $0 }
            rest = url[(colon + 3)...]
        }
        let authorityEnd = rest.firstIndex { $0 == 0x2F || $0 == 0x3F || $0 == 0x23 } ?? rest.endIndex
        var authority = rest[..<authorityEnd]
        rest = rest[authorityEnd...]
        if let at = authority.lastIndex(of: 0x40) {
            let userInfo = authority[..<at]
            authority = authority[(at + 1)...]
            if let colon = userInfo.firstIndex(of: 0x3A) {
                user = Array(userInfo[..<colon])
                password = Array(userInfo[(colon + 1)...])
            } else {
                user = Array(userInfo)
            }
        }
        var portText: ArraySlice<UInt8>?
        if authority.first == 0x5B {
            guard let close = authority.firstIndex(of: 0x5D) else { return nil }
            var inside = authority[(authority.startIndex + 1)..<close]
            if let percent = inside.firstIndex(of: 0x25) {
                var zone = inside[(percent + 1)...]
                if zone.starts(with: [0x32, 0x35]), zone.count > 2 { zone = zone.dropFirst(2) }
                zoneID = Array(zone)
                inside = inside[..<percent]
            }
            host = [0x5B] + inside + [0x5D]
            let after = authority[(close + 1)...]
            if let first = after.first {
                guard first == 0x3A else { return nil }
                portText = after.dropFirst()
            }
        } else {
            if let colon = authority.lastIndex(of: 0x3A) {
                portText = authority[(colon + 1)...]
                authority = authority[..<colon]
            }
            host = Self.decoded(authority)
        }
        if scheme == nil {
            let name = (host ?? []).prefix(5).map { $0 | 0x20 }
            let guesses = ["ftp.", "dict.", "ldap.", "imap.", "smtp.", "pop3."]
            let guess = guesses.first { name.starts(with: $0.utf8) }
            scheme = guess.map { Array($0.utf8.dropLast()) } ?? Array("http".utf8)
        }
        let isFile = scheme == Array("file".utf8)
        if host?.isEmpty == true {
            if !isFile { return nil }
            host = nil
        }
        if let portText, !portText.isEmpty {
            var number = 0
            for byte in portText {
                guard byte &- 0x30 < 10 else { return nil }
                number = number * 10 + Int(byte - 0x30)
                if number > 65535 { return nil }
            }
            port = []
            port?.appendDecimal(number)
        } else {
            let defaults: [(String.UTF8View, Int)] = [("http".utf8, 80), ("https".utf8, 443), ("ftp".utf8, 21), ("ws".utf8, 80), ("wss".utf8, 443)]
            if let found = defaults.first(where: { scheme?.elementsEqual($0.0) == true }) {
                port = []
                port?.appendDecimal(found.1)
            }
        }
        if let hash = rest.firstIndex(of: 0x23) {
            if hash + 1 < rest.endIndex { fragment = Array(rest[(hash + 1)...]) }
            rest = rest[..<hash]
        }
        if let question = rest.firstIndex(of: 0x3F) {
            if question + 1 < rest.endIndex { query = Array(rest[(question + 1)...]) }
            rest = rest[..<question]
        }
        path = rest.isEmpty ? [0x2F] : pathAsIs ? Array(rest) : Self.withoutDotSegments(rest)
    }

    private static func isSchemeByte(_ byte: UInt8) -> Bool {
        (byte | 0x20) &- 0x61 < 26 || byte &- 0x30 < 10 || byte == 0x2B || byte == 0x2D || byte == 0x2E
    }

    private static func decoded(_ text: ArraySlice<UInt8>) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == 0x25, i + 2 < text.endIndex, let high = hexValue(text[i + 1]), let low = hexValue(text[i + 2]) {
                result.append(high << 4 | low)
                i += 3
            } else {
                result.append(text[i])
                i += 1
            }
        }
        return result
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        if byte &- 0x30 < 10 { return byte - 0x30 }
        let letter = (byte | 0x20) &- 0x61
        return letter < 6 ? letter + 10 : nil
    }

    /// RFC 3986's `.` and `..` removal from a path that starts with `/`.
    private static func withoutDotSegments(_ path: ArraySlice<UInt8>) -> [UInt8] {
        let segments = path.dropFirst().split(separator: 0x2F, omittingEmptySubsequences: false)
        var kept: [ArraySlice<UInt8>] = []
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            if segment.elementsEqual([0x2E]) {
                if isLast { kept.append([]) }
            } else if segment.elementsEqual([0x2E, 0x2E]) {
                _ = kept.popLast()
                if isLast { kept.append([]) }
            } else {
                kept.append(segment)
            }
        }
        var result: [UInt8] = []
        for segment in kept {
            result.append(0x2F)
            result += segment
        }
        return result.isEmpty ? [0x2F] : result
    }
}
