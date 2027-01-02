import BytesTestSupport
import SwurlCommand
import SwurlCore
import Testing

private func context(_ url: String = "http://u:p@127.0.0.1:1/a%20b?q=1#f", exit: Int32 = 0, _ edit: (inout TransferInfo) -> Void = { _ in }) -> WriteOutContext {
    var info = TransferInfo()
    info.effectiveURL = Array("http://127.0.0.1:1/a%20b?q=1#f".utf8)
    edit(&info)
    return WriteOutContext(info: info, exitCode: exit, errorMessage: Array("boom".utf8), url: Array(url.utf8), urlNumber: 0, transferNumber: 0, fileName: nil, referer: [], version: [], pathAsIs: false)
}

private func expand(_ format: String, _ context: WriteOutContext) -> String {
    String(decoding: WriteOut.expand(Array(format.utf8), context).filter { $0.destination == .standardOutput }.flatMap(\.bytes), as: UTF8.self)
}

private let response = "X-A: 1\r\nX-B:  two \"q\" \r\nx-a: 3\r\nContent-Type: text/x\r\n"

@Suite struct WriteOutTests {
    // Expected values are curl 8.24.0's.
    @Test(arguments: [
        ("[%{http_code}][%{url.port}][%{urle.path}][%{url.path}]", "[000][1][/a%20b][/a%20b]"),
        ("[%{url.user}][%{url.query}][%{url.password}][%{url.fragment}][%{url.host}]", "[u][q=1][p][f][127.0.0.1]"),
        ("[%{urle.user}][%{url.scheme}][%{scheme}]", "[][http][http]"),
        ("%%\\z %q [%{a", "%\\z %q [%{a"),
        ("\\n\\r\\t\\", "\n\r\t\\"),
        ("%", "%"),
        ("%header{x", "%header{x"),
        ("%{http_connect} %{remote_port} %{local_port} %{urlnum} %{size_download}", "000 -1 -1 0 0"),
        ("a%{onerror}b", "a"),
    ]) func formats(format: String, expected: String) {
        #expect(expand(format, context()) == expected)
    }

    @Test(arguments: [
        ("HTTP://EX%41.com:0080/a/./b/../c?#", "http EXA.com 80 /a/c  "),
        ("[::1]:1", "http [::1] 1 /  "),
        ("ftp.x.invalid:1/", "ftp ftp.x.invalid 1 /  "),
        ("127.0.0.1", "http 127.0.0.1 80 /  "),
        ("http://127.0.0.1:1?x", "http 127.0.0.1 1 / x "),
        ("http://:@127.0.0.1:1/;a?b=c?d#e#f", "http 127.0.0.1 1 /;a b=c?d e#f"),
        ("http://[fe80::1%25en0]:1/", "http [fe80::1] 1 /  "),
        ("http://127.0.0.1:1/a b", "     "),
    ]) func urlParts(url: String, expected: String) {
        #expect(expand("%{url.scheme} %{url.host} %{url.port} %{url.path} %{url.query} %{url.fragment}", context(url)) == expected)
    }

    /// A field's name is written small, as far as it's ASCII; a byte that isn't part of UTF-8 as its number, whose digits are small anyway.
    @Test func `JSON of text that isn't`() {
        let value = context { $0.headerLines = Array("X-É".utf8) + [0xFF, 0xE2, 0x82, 0x7F] + Array("\"Q: A\\É\t€".utf8) + [0xC3, 0x01, 0xED, 0xA0, 0x80] + Array("Z\r\n".utf8) }
        #expect(expand("%{header_json}", value) == #"{"x-É\u00ff\u00e2\u0082"# + "\u{7F}" + #"\"q":["A\\É\t€\u00c3\u0001\u00ed\u00a0\u0080Z"]"# + "\n}")
    }

    /// (curl's room for a time is 256 bytes.)
    @Test func `times in formats`() {
        #expect(expand("[%time{}][%time{%z %Z %%}][%time{%Y", context()) == "[][+0000 UTC %][%time{%Y")
        #expect(expand("%time{\(String(repeating: "a", count: 255))}", context()).utf8.count == 255 && expand("%time{\(String(repeating: "a", count: 256))}", context()) == "")
    }

    @Test func errorsAndUnknowns() {
        #expect(expand("[%{errormsg}][%{exitcode}]", context(exit: 7)) == "[boom][7]")
        #expect(expand("[%{errormsg}]", context()) == "[]")
        #expect(expand("a%{onerror}b", context(exit: 7)) == "ab")
        let segments = WriteOut.expand(Array("1%{bogus}2%{stderr}3%{stdout}4%output{>>f}5".utf8), context())
        #expect(segments.map(\.destination) == [.standardOutput, .standardError, .standardOutput, .standardError, .standardOutput, .file(name: Array("f".utf8), appends: true), .file(name: Array("f".utf8), appends: true)])
        #expect(segments.map { String(decoding: $0.bytes, as: UTF8.self) } == ["1", "swurl: unknown --write-out variable: 'bogus'\n", "2", "3", "4", "", "5"])
    }

    @Test(arguments: [(0, "0.000000"), (999, "0.000000"), (1_000, "0.000001"), (1_234_567_891, "1.234567"), (3_600_000_005_000, "3600.000005")])
    func seconds(nanoseconds: UInt64, expected: String) {
        let value = context { $0.started = 100; $0.ended = 100 + nanoseconds }
        #expect(expand("%{time_total}", value) == expected)
    }

    @Test func headers() {
        let value = context { $0.headerLines = Array(response.utf8) }
        #expect(expand("%{header_json}", value) == "{\"x-a\":[\"1\",\"3\"],\n\"x-b\":[\"two \\\"q\\\"\"],\n\"content-type\":[\"text/x\"]\n}")
        #expect(expand("%header{x-a}|%header{x-a:all:, }|%header{X-B}|%header{no}", value) == "1|1, 3|two \"q\"|")
        #expect(expand("%header{x-a:all:\\}\\n}", value) == "1}\n3")
        #expect(expand("%{header_json}", context()) == "{\n}")
    }

    @Test func json() {
        var value = context(exit: 7) { $0.method = Array("GET".utf8) }
        value.version = Array("v \u{1}".utf8) + [0xFF]
        let text = expand("%{json}", value)
        #expect(text.hasPrefix(#"{"certs":"","conn_id":-1,"content_type":null,"errormsg":"boom","exitcode":7,"filename_effective":null,"ftp_entry_path":null,"http_code":0,"http_connect":0,"http_version":"0","local_ip":"","local_port":-1,"method":"GET","num_certs":0,"#))
        #expect(text.hasSuffix(#""urlnum":0,"xfer_id":0,"curl_version":"v \u0001\u00ff"}"#))
    }

    /// (Nothing listens there, and nobody needs to.)
    @Test func programsVersion() throws {
        let text = try Program.run(#require(ParityPrograms.swurl), ["-s", "-w", "%{json}", "http://127.0.0.1:1/"]).output
        #expect(text.hasSuffix(#""urlnum":0,"xfer_id":0,"curl_version":"swurl/\#(SwurlVersion.version)"}"#), "\(text.suffix(80))")
    }

    @Test func clock() {
        #expect(expand("%time{%%Y}|%time{}|%time{x", context()) == "%Y||%time{x")
    }
}
