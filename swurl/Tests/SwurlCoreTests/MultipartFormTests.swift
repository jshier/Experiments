import Bytes
import BytesTestSupport
import Foundation
import SwurlCore
import Testing

/// Expected bodies are curl 8.24.0's, recorded from runs against a scripted server; boundaries are written `#1`, `#2`, in
/// the order they first come.
@Suite struct MultipartFormTests {
    /// The files the recorded runs sent, in a folder of their own.
    struct Files {
        let directory: TemporaryDirectory
        init() throws {
            directory = try TemporaryDirectory()
            for (name, text) in [("f.txt", "hello"), ("pic.PNG", "PNG"), ("odd\"na\\me.bin", "x"), ("p.html", "<p>"), ("zero.dat", ""),
                                 ("hdrs", "# c\nX-One: 1  \r\n  folded\n\nX-Two: 2\n")] {
                try Data(text.utf8).write(to: directory.url.appending(path: name))
            }
        }

        /// `/` in an argument stands for the folder.
        func form(_ arguments: [String], isLiteral: Bool = false, escapesWithBackslash: Bool = false) throws -> MultipartForm {
            var form = MultipartForm()
            form.escapesWithBackslash = escapesWithBackslash
            for argument in arguments {
                try form.add(Array(argument.replacing("DIR", with: directory.url.path).utf8), isLiteral: isLiteral)
            }
            return form
        }
    }

    /// The whole body, files read, with its boundaries numbered and its line ends plain.
    static func text(_ body: MultipartBody) throws -> String {
        var bytes: [UInt8] = []
        for segment in body.segments {
            switch segment {
            case let .bytes(range): bytes += body.bytes[range]
            case let .file(path, count):
                let contents = try Data(contentsOf: URL(filePath: String(decoding: path, as: UTF8.self)))
                #expect(contents.count == count)
                bytes += contents
            case .standardInput, .stream: Issue.record("not used here")
            }
        }
        #expect(body.byteCount == bytes.count)
        var text = String(decoding: body.contentType, as: UTF8.self) + "\r\n\r\n" + String(decoding: bytes, as: UTF8.self)
        var number = 0
        while let match = text.firstMatch(of: /-{24}[A-Za-z0-9]{22}/) {
            number += 1
            text = text.replacing(match.output, with: "#\(number)")
        }
        return text.replacing("\r\n", with: "\n")
    }

    static func part(_ lines: String...) -> String { "--#1\n" + lines.joined(separator: "\n") + "\n" }

    static func expected(_ parts: String...) -> String {
        "multipart/form-data; boundary=#1\n\n" + parts.joined() + "--#1--\n"
    }

    @Test func fields() throws {
        let form = try Files().form(["a=1", "b= two ;type=text/plain", "=noname", "e="])
        #expect(try Self.text(form.body()) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"a\"", "", "1"),
            Self.part("Content-Disposition: form-data; name=\"b\"", "Content-Type: text/plain", "", "two"),
            Self.part("Content-Disposition: form-data", "", "noname"),
            Self.part("Content-Disposition: form-data; name=\"e\"", "", "")
        ))
        let body = try form.body()
        #expect(body.byteCount == 462)
        #expect(body.segments == [.bytes(0..<462)])
        #expect(form.warnings.isEmpty)
    }

    @Test func files() throws {
        let files = try Files()
        let form = try files.form(["f=@DIR/f.txt", "g=@DIR/pic.PNG", "h=@DIR/odd\"na\\me.bin", "z=@DIR/zero.dat", "d=<DIR/f.txt", "i=<DIR/p.html"])
        let body = try form.body()
        #expect(body.byteCount == 888)
        #expect(body.segments.count == 11)
        #expect(try Self.text(body) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"f\"; filename=\"f.txt\"", "Content-Type: text/plain", "", "hello"),
            Self.part("Content-Disposition: form-data; name=\"g\"; filename=\"pic.PNG\"", "Content-Type: image/png", "", "PNG"),
            Self.part("Content-Disposition: form-data; name=\"h\"; filename=\"odd%22na\\me.bin\"", "Content-Type: application/octet-stream", "", "x"),
            Self.part("Content-Disposition: form-data; name=\"z\"; filename=\"zero.dat\"", "Content-Type: application/octet-stream", "", ""),
            Self.part("Content-Disposition: form-data; name=\"d\"", "", "hello"),
            Self.part("Content-Disposition: form-data; name=\"i\"", "Content-Type: text/html", "", "<p>")
        ))
    }

    @Test func severalFilesAreAGroup() throws {
        let files = try Files()
        #expect(try Self.text(files.form(["m=@DIR/f.txt , DIR/pic.PNG;type=image/x-p;filename=q.png"]).body()) == """
        multipart/form-data; boundary=#1

        --#1
        Content-Disposition: form-data; name="m"
        Content-Type: multipart/mixed; boundary=#2

        --#2
        Content-Disposition: attachment; filename="f.txt"
        Content-Type: text/plain

        hello
        --#2
        Content-Disposition: attachment; filename="q.png"
        Content-Type: image/x-p

        PNG
        --#2--

        --#1--

        """)
    }

    @Test func groupsHoldParts() throws {
        let files = try Files()
        #expect(try Self.text(files.form(["a=(;type=multipart/alternative", "x=1", "y=@DIR/f.txt", "=)", "z=2"]).body()) == """
        multipart/form-data; boundary=#1

        --#1
        Content-Disposition: form-data; name="a"
        Content-Type: multipart/alternative; boundary=#2

        --#2
        Content-Disposition: attachment; name="x"

        1
        --#2
        Content-Disposition: attachment; name="y"; filename="f.txt"
        Content-Type: text/plain

        hello
        --#2--

        --#1
        Content-Disposition: form-data; name="z"

        2
        --#1--

        """)
    }

    @Test func quotesAndEscapes() throws {
        let files = try Files()
        #expect(try Self.text(files.form([
            "q=@\"DIR/f.txt\";filename=\"a\\\"b\\\\c;d\"", "n\"a\nme=v;filename=x.gif",
            "s=\"quo;ted\" ;type=text/html; charset=utf-8 ;filename=y",
        ]).body()) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"q\"; filename=\"a%22b\\c;d\"", "Content-Type: text/plain", "", "hello"),
            Self.part("Content-Disposition: form-data; name=\"n%22a%0Ame\"; filename=\"x.gif\"", "Content-Type: image/gif", "", "v"),
            Self.part("Content-Disposition: form-data; name=\"s\"; filename=\"y\"", "Content-Type: text/html; charset=utf-8", "", "quo;ted")
        ))
        #expect(try Self.text(files.form(["q\"\\=v;filename=a\"b\\c"], escapesWithBackslash: true).body()) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"q\\\"\\\\\"; filename=\"a\\\"b\\\\c\"", "", "v")
        ))
        for argument in ["q\n=v", "q\r=v", "q=v;filename=a\nX: y"] {
            let form = try files.form([argument], escapesWithBackslash: true)
            #expect(throws: TransferError.self) { try form.body() }
        }
    }

    @Test func headers() throws {
        let files = try Files()
        #expect(try Self.text(files.form([
            "x=1;headers=\"X-A: b; c\";headers=@DIR/hdrs;encoder=8bit", "y=2;headers=Content-Type: foo/bar",
            "w=3;headers=Content-Disposition: custom",
        ]).body()) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"x\"", "Content-Transfer-Encoding: 8bit", "X-A: b; c", "X-One: 1  folded", "X-Two: 2", "", "1"),
            Self.part("Content-Disposition: form-data; name=\"y\"", "Content-Type: foo/bar", "", "2"),
            Self.part("Content-Disposition: custom", "", "3")
        ))
    }

    @Test func typesAndTheirEnds() throws {
        let files = try Files()
        #expect(try Self.text(files.form([
            "a=@DIR/f.txt;filename=", "b=x;type=", "d=@DIR/p.html;type=text/plain;filename=k;type=a/b;x=y", "e=<DIR/f.txt;type=text/plain",
            "g=1;filename=n.txt", "h=1;foo=bar;type=a/b c",
        ]).body()) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"a\"; filename=\"\"", "Content-Type: text/plain", "", "hello"),
            Self.part("Content-Disposition: form-data; name=\"b\"", "Content-Type: ", "", "x"),
            Self.part("Content-Disposition: form-data; name=\"d\"; filename=\"k\"", "Content-Type: a/b;x=y", "", "<p>"),
            Self.part("Content-Disposition: form-data; name=\"e\"", "Content-Type: text/plain", "", "hello"),
            Self.part("Content-Disposition: form-data; name=\"g\"; filename=\"n.txt\"", "Content-Type: text/plain", "", "1"),
            Self.part("Content-Disposition: form-data; name=\"h\"", "Content-Type: a/b", "", "1")
        ))
    }

    @Test func literalFieldsAreTakenWhole() throws {
        let form = try Files().form(["a=@f.txt;type=x/y", "=)", "b=\"q\"; "], isLiteral: true)
        #expect(try Self.text(form.body()) == Self.expected(
            Self.part("Content-Disposition: form-data; name=\"a\"", "", "@f.txt;type=x/y"),
            Self.part("Content-Disposition: form-data", "", ")"),
            Self.part("Content-Disposition: form-data; name=\"b\"", "", "\"q\"; ")
        ))
    }

    @Test func theUsersTypeDecidesTheDisposition() throws {
        let form = try Files().form(["a=1"])
        #expect(try Self.text(form.body(contentType: Array("multipart/related".utf8)))
            == "multipart/related; boundary=#1\n\n--#1\nContent-Disposition: attachment; name=\"a\"\n\n1\n--#1--\n")
        #expect(try Self.text(form.body(contentType: Array("Multipart/Form-Data; x=y".utf8)))
            == "Multipart/Form-Data; x=y; boundary=#1\n\n--#1\nContent-Disposition: form-data; name=\"a\"\n\n1\n--#1--\n")
    }

    @Test func warningsAreCurls() throws {
        let form = try Files().form(["a=1;foo=bar;type=a/b c", "b=\"q\"junk", "c=<DIR/f.txt;filename=no", "d=(;encoder=8bit"])
        #expect(form.warnings.map { String(decoding: $0, as: UTF8.self) } == [
            "skip unknown form field: foo=bar", "garbage at end of field specification:  c", "Trailing data after quoted form parameter",
            "Field filename not allowed here: no", "Field encoder not allowed here: 8bit",
        ])
    }

    @Test func failuresHaveCurlsExitCodes() throws {
        let files = try Files()
        for argument in ["noequals", "", "=)"] {
            let error = #expect(throws: TransferError.self) { _ = try files.form([argument]) }
            #expect(error?.code == .failedInitialization)
        }
        for (argument, code) in [("a=@DIR/missing", TransferErrorCode.readError), ("a=@DIR", .readError), ("a=<", .readError),
                                 ("a=1;encoder=nope", .badArgument), ("a=@DIR/missing;encoder=nope", .readError), ("a=1;encoder=base64", .notBuiltIn)] {
            let form = try files.form([argument])
            let error = #expect(throws: TransferError.self) { _ = try form.body() }
            #expect(error?.code == code, "\(argument)")
        }
        // Groups to 40 deep, the form included.
        _ = try files.form([String](repeating: "a=(", count: 39)).body()
        let deep = try files.form([String](repeating: "a=(", count: 40))
        let error = #expect(throws: TransferError.self) { _ = try deep.body() }
        #expect(error?.code == .tooLarge)
    }

    @Test func aStreamHasNoSize() throws {
        let body = try Files().form(["a=@/dev/null;filename=x"]).body()
        #expect(body.byteCount == nil)
        #expect(body.segments.contains(.stream(path: Array("/dev/null".utf8))))
    }

    @Test func boundariesDiffer() throws {
        let form = try Files().form(["a=1"])
        let types = try Set((0..<100).map { _ in try form.body().contentType })
        #expect(types.count == 100)
        #expect(types.allSatisfy { $0.count == "multipart/form-data; boundary=".utf8.count + 46 })
    }

    @Test func everyCutAndByteStaysInItsPart() throws {
        let files = try Files()
        let argument = Array("n=\"v\\\"\";type=a/b; c=d;filename=\"x\\\\y\";headers=\"X: 1\";encoder=binary;other".utf8)
        for count in 2...argument.count {
            var form = MultipartForm()
            try form.add(Array(argument[..<count]))
            // A cut encoder is an unknown one; everything else makes a body.
            _ = try? form.body()
        }
        for byte in UInt8.min...UInt8.max {
            for template in ["n@=v;filename=w", "n=v;filename=w@", "n=v@;type=a/b@"] {
                var form = MultipartForm()
                try form.add(template.utf8.map { $0 == UInt8(ascii: "@") ? byte : $0 })
                let body = try form.body()
                // One part, whatever the byte: a header line of each kind and no more.
                let head = String(decoding: body.bytes, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
                #expect(head.components(separatedBy: "\r\n").count <= 3, "\(byte)")
            }
        }
        _ = files
    }
}
