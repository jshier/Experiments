import SwurlCommand
import SwurlCore
import Testing

private func all(_ url: String) throws -> [String] {
    var glob = try URLGlob(Array(url.utf8))
    var urls: [String] = []
    while let next = glob.next() { urls.append(String(decoding: next, as: UTF8.self)) }
    #expect(urls.count == glob.count)
    return urls
}

@Suite struct URLGlobTests {
    // Expected values are curl 8.24.0's.
    @Test(arguments: [
        ("u#[001-3]", ["u#001", "u#002", "u#003"]),
        ("[a-e:2]{x,y}", ["ax", "ay", "cx", "cy", "ex", "ey"]),
        (#"\{a\}[]"#, ["{a}[]"]),
        (#"[1-10:4]-{a\,b,}"#, ["1-a,b", "1-", "5-a,b", "5-", "9-a,b", "9-"]),
        ("{<k>p,q}[<n>8-9]", ["p8", "p9", "q8", "q9"]),
        ("http://[::1]:80/{a}", ["http://[::1]:80/a"]),
        ("http://[fe80::1%25en0]/", ["http://[fe80::1%25en0]/"]),
        ("plain", ["plain"]),
    ]) func expansion(url: String, expected: [String]) throws {
        #expect(try all(url) == expected)
    }

    @Test(arguments: [
        ("http://x/{a,b", "unmatched brace", 14),
        ("http://x/{}", "empty string within braces", 11),
        ("http://x/[1-0]", "bad range", 15),
        ("http://x/[a-Z]", "bad range", 15),
        ("http://x/a}", "unmatched close brace/bracket", 11),
        ("http://x/[1-5:0]", "bad range", 17),
        ("http://x/{a,{b}}", "nested brace", 13),
        ("http://x/[foo", "bad range", 11),
        ("http://x/[", "bad range specification", 11),
        ("http://x/{<n>a}{<n>b}", "Duplicate glob name", 19),
    ]) func errors(url: String, reason: String, position: Int) {
        let error = #expect(throws: URLGlobError.self) { _ = try URLGlob(Array(url.utf8)) }
        #expect(error?.message == "\(reason) in position \(position):\n\(url)\n\(String(repeating: " ", count: position - 1))^")
    }

    @Test func hugeRangesAreLazy() throws {
        var glob = try URLGlob(Array("[1-1000000000000]".utf8))
        #expect(glob.count == 1_000_000_000_000)
        #expect(glob.next() == Array("1".utf8))
        #expect(throws: URLGlobError.self) { _ = try URLGlob(Array("[1-9999999999][1-9999999999]".utf8)) }
        #expect(throws: URLGlobError.self) { _ = try URLGlob(Array(String(repeating: "{a}", count: 300).utf8)) }
    }

    @Test func substitution() throws {
        var glob = try URLGlob(Array("x/{<k>p,q}[<n>8-9]".utf8))
        _ = glob.next()
        #expect(try glob.substituting(into: Array("g_#<n>_#<k>_#1_#2_#3_#0_#".utf8)) == Array("g_8_p_p_8_#3_#0_#".utf8))
        let error = #expect(throws: URLGlobError.self) { _ = try glob.substituting(into: Array("g_#<zz>".utf8)) }
        #expect(error?.message == "no glob exists with this name in position 7:\ng_#<zz>\n      ^")
        #expect(error?.code == .badArgument)
    }
}
