internal import Bytes
internal import Darwin
public import HTTPBytes

/// Host names in any script, in the form DNS has them: `bücher.example` is `xn--bcher-kva.example` (UTS 46, without the transitional forms: `ß` stays one).
///
/// macOS's ICU knows how, and does it as curl has it do. It's loaded for the first name that isn't ASCII, not linked: every launch would pay for it. What the
/// terminal's locale is doesn't matter: a name is UTF-8.
public enum InternationalName {
    private typealias Open = @convention(c) (UInt32, UnsafeMutablePointer<Int32>) -> OpaquePointer?
    private typealias Convert = @convention(c) (OpaquePointer, UnsafeRawPointer, Int32, UnsafeMutableRawPointer, Int32, UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>) -> Int32
    private typealias Close = @convention(c) (OpaquePointer) -> Void

    /// `UIDNA_CHECK_BIDI` and `UIDNA_NONTRANSITIONAL_TO_ASCII`.
    private static let options: UInt32 = 0x4 | 0x10
    /// Longer names aren't DNS's.
    private static let maximumByteCount = 255

    /// The ASCII form of `name`: as it is, if it's ASCII; `nil` if it's no name in any script.
    ///
    /// It's not checked any further: `１２７.0.0.1` gives an address, and `a＃b` a name with a `#`.
    public static func ascii(_ name: RawSpan) -> [UInt8]? {
        guard name.containsByte(where: { $0.matching(in: 0x80...0xFF) }) else { return [UInt8](copying: name) }
        guard let library = unsafe dlopen("/usr/lib/libicucore.A.dylib", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        // (Never closed: it's the system's, in memory anyway.)
        func function<Function>(_ name: String, _: Function.Type) -> Function? {
            // Unsafe: the symbol taken for a function of the type written above. Safe: those are the headers' declarations, `UIDNAInfo` and text by their addresses.
            unsafe dlsym(library, name).map { unsafe unsafeBitCast($0, to: Function.self) }
        }
        guard let open = unsafe function("uidna_openUTS46", Open.self), let convert = unsafe function("uidna_nameToASCII_UTF8", Convert.self),
              let close = unsafe function("uidna_close", Close.self) else { return nil }
        var status: Int32 = 0
        guard let converter = unsafe open(options, &status), status <= 0 else { return nil }
        defer { unsafe close(converter) }
        // `UIDNAInfo`: its size, two Booleans, what's wrong with the name, two numbers that aren't used.
        var info: (size: Int16, isTransitionalDifferent: Int8, reserved: Int8, errors: UInt32, Int32, Int32) = (16, 0, 0, 0, 0, 0)
        var ascii = [UInt8](repeating: 0, count: maximumByteCount), count: Int32 = 0
        name.withUnsafeBytes { bytes in
            // Unsafe: C reads and writes by address. Safe: it's given the name's and the array's sizes, and `info` is 16 bytes, as it says.
            count = unsafe convert(converter, bytes.baseAddress!, Int32(clamping: bytes.count), &ascii, Int32(ascii.count), &info, &status)
        }
        // (A name that doesn't fit is an error, too; a status below 0 is a warning.)
        guard status <= 0, info.errors == 0, 1...maximumByteCount ~= Int(count) else { return nil }
        ascii.removeLast(ascii.count - Int(count))
        return ascii
    }
}

public extension HTTPURL {
    /// As ``init(parsing:defaultScheme:options:)``, with a host in any script, which is an ``InternationalName`` in the URL.
    init(inAnyScript text: RawSpan, defaultScheme: Scheme? = .http, options: Options = []) throws(HTTPURLError) {
        try self.init(parsing: text, defaultScheme: defaultScheme, options: options, asciiHost: InternationalName.ascii)
    }
}
