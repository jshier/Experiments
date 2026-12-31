import Bytes
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Foundation // the forms (Core Foundation's, on Darwin)
import Glibc
#endif

/// A text's Unicode forms, as names need them: composed, decomposed, without case, and as file systems spell them.
///
/// ASCII is its own form in all but the one without case, and costs a look at its bytes. Anything else goes through Core Foundation, which is loaded
/// by the first text that needs it: linking it, or Foundation, costs every launch of a tool about 12 M instructions (`RESULTS.md`, 2026-12-30), and
/// most archives have no such name. The answers are Foundation's (`UnicodeFormsTests` compares every character's).
public enum UnicodeForms {
    /// Canonically composed (NFC).
    public static func composed(_ text: String) -> String {
        guard !isASCII(text) else { return text }
        #if canImport(Darwin)
        return normalized(text, .composed)
        #else
        return text.precomposedStringWithCanonicalMapping
        #endif
    }

    /// Canonically decomposed (NFD).
    public static func decomposed(_ text: String) -> String {
        guard !isASCII(text) else { return text }
        #if canImport(Darwin)
        return normalized(text, .decomposed)
        #else
        return text.decomposedStringWithCanonicalMapping
        #endif
    }

    /// Without case, for comparing: Unicode's full case folding, in no language. Not normalized.
    public static func caseFolded(_ text: String) -> String {
        guard !isASCII(text) else { return text.lowercased() }
        #if canImport(Darwin)
        guard let string = CoreString(text) else { return text.lowercased() }
        string.fold(.caseInsensitive)
        return string.text
        #else
        return text.folding(options: .caseInsensitive, locale: nil)
        #endif
    }

    /// The form that texts differing only in case or normalization share (Unicode's canonical caseless matching).
    public static func caseless(_ text: String) -> String {
        guard !isASCII(text) else { return text.lowercased() }
        return decomposed(caseFolded(decomposed(text)))
    }

    /// As `NSString.fileSystemRepresentation` has it: decomposed, but for the characters that HFS+ keeps. `nil` for a text that no name can be (one
    /// with a NUL).
    public static func fileSystemName(_ text: String) -> String? {
        guard !text.utf8.contains(0) else { return nil }
        guard !isASCII(text) else { return text }
        #if canImport(Darwin)
        return CoreString(text)?.fileSystemName
        #else
        return text
        #endif
    }

    /// `bytes` in a Windows code page, as UTF-8; `nil` where they aren't text in it, or the system doesn't know it. (Bytes has tables of its own for 437,
    /// 932, and 1252.)
    public static func utf8(_ bytes: RawSpan, windowsCodePage codePage: UInt32) -> [UInt8]? {
        #if canImport(Darwin)
        guard let calls = CoreFoundation.loaded else { return nil }
        let encoding = calls.encodingOfCodePage(codePage)
        guard encoding != CoreFoundation.invalidEncoding else { return nil }
        return CoreString(copying: bytes, encoding: encoding)?.utf8
        #else
        return nil
        #endif
    }

    private static func isASCII(_ text: String) -> Bool { text.utf8Span.isKnownASCII || text.utf8Span.span.bytes.isASCII }

    #if canImport(Darwin)
    private static func normalized(_ text: String, _ form: CoreString.Form) -> String {
        guard let string = CoreString(text) else { return text }
        string.normalize(form)
        return string.text
    }
    #endif
}

#if canImport(Darwin)
/// Core Foundation's functions for strings, loaded with the first use.
///
/// Looked up by name, not linked: a program that links Core Foundation loads and starts it at every launch, whether or not it calls it.
@safe
struct CoreFoundation: Sendable {
    typealias Object = UnsafeMutableRawPointer

    // As the headers declare them, with objects as pointers, `Boolean` as a byte, and a `CFRange` as the two words it's passed as.
    let release: @convention(c) (Object) -> Void
    let makeMutable: @convention(c) (UnsafeRawPointer?, Int) -> Object?
    let makeMutableCopy: @convention(c) (UnsafeRawPointer?, Int, Object) -> Object?
    let makeMutableOver: @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<UInt16>, Int, Int, UnsafeRawPointer?) -> Object?
    let setCharacters: @convention(c) (Object, UnsafeMutablePointer<UInt16>, Int, Int) -> Void
    let characters: @convention(c) (Object) -> UnsafePointer<UInt16>?
    let makeFromCharacters: @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt16>?, Int) -> Object?
    let makeCopying: @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt8>?, Int, UInt32, UInt8) -> Object?
    let makeReferring: @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt8>?, Int, UInt32, UInt8, UnsafeRawPointer?) -> Object?
    let replaceAll: @convention(c) (Object, Object) -> Void
    let uppercase: @convention(c) (Object, UnsafeRawPointer?) -> Void
    let fold: @convention(c) (Object, UInt, UnsafeRawPointer?) -> Void
    let normalize: @convention(c) (Object, Int) -> Void
    let length: @convention(c) (Object) -> Int
    let bytes: @convention(c) (Object, Int, Int, UInt32, UInt8, UInt8, UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>?) -> Int
    let fileSystemNameSize: @convention(c) (Object) -> Int
    let fileSystemName: @convention(c) (Object, UnsafeMutablePointer<CChar>, Int) -> UInt8
    let encodingOfCodePage: @convention(c) (UInt32) -> UInt32
    /// `kCFAllocatorNull`: memory that Core Foundation neither allocates nor frees.
    private let nullAllocatorAddress: UInt

    var nullAllocator: UnsafeRawPointer? { unsafe UnsafeRawPointer(bitPattern: nullAllocatorAddress) }

    /// `kCFStringEncodingUTF8` and `kCFStringEncodingInvalidId`.
    static let utf8: UInt32 = 0x0800_0100
    static let invalidEncoding: UInt32 = 0xFFFF_FFFF

    /// `nil` only where macOS has no Core Foundation.
    static let loaded = CoreFoundation()

    private init?() {
        // Unsafe: `dlopen` runs the library's initializers. Safe: it's the system's. Never closed: whoever has a string needs it.
        guard let library = unsafe dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        func function<Function>(_ name: String, _: Function.Type = Function.self) -> Function? {
            // Unsafe: the symbol taken for a function of the property's type. Safe: those are the headers' declarations, written as what they are to C.
            unsafe dlsym(library, name).map { unsafe unsafeBitCast($0, to: Function.self) }
        }
        guard let release: @convention(c) (Object) -> Void = unsafe function("CFRelease"),
              let makeMutable: @convention(c) (UnsafeRawPointer?, Int) -> Object? = unsafe function("CFStringCreateMutable"),
              let makeMutableCopy: @convention(c) (UnsafeRawPointer?, Int, Object) -> Object? = unsafe function("CFStringCreateMutableCopy"),
              let makeMutableOver: @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<UInt16>, Int, Int, UnsafeRawPointer?) -> Object?
              = unsafe function("CFStringCreateMutableWithExternalCharactersNoCopy"),
              let setCharacters: @convention(c) (Object, UnsafeMutablePointer<UInt16>, Int, Int) -> Void = unsafe function("CFStringSetExternalCharactersNoCopy"),
              let characters: @convention(c) (Object) -> UnsafePointer<UInt16>? = unsafe function("CFStringGetCharactersPtr"),
              let makeFromCharacters: @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt16>?, Int) -> Object? = unsafe function("CFStringCreateWithCharacters"),
              let makeCopying: @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt8>?, Int, UInt32, UInt8) -> Object? = unsafe function("CFStringCreateWithBytes"),
              let makeReferring: @convention(c) (UnsafeRawPointer?, UnsafePointer<UInt8>?, Int, UInt32, UInt8, UnsafeRawPointer?) -> Object?
              = unsafe function("CFStringCreateWithBytesNoCopy"),
              let replaceAll: @convention(c) (Object, Object) -> Void = unsafe function("CFStringReplaceAll"),
              let uppercase: @convention(c) (Object, UnsafeRawPointer?) -> Void = unsafe function("CFStringUppercase"),
              let fold: @convention(c) (Object, UInt, UnsafeRawPointer?) -> Void = unsafe function("CFStringFold"),
              let normalize: @convention(c) (Object, Int) -> Void = unsafe function("CFStringNormalize"),
              let length: @convention(c) (Object) -> Int = unsafe function("CFStringGetLength"),
              let bytes: @convention(c) (Object, Int, Int, UInt32, UInt8, UInt8, UnsafeMutablePointer<UInt8>?, Int, UnsafeMutablePointer<Int>?) -> Int
              = unsafe function("CFStringGetBytes"),
              let fileSystemNameSize: @convention(c) (Object) -> Int = unsafe function("CFStringGetMaximumSizeOfFileSystemRepresentation"),
              let fileSystemName: @convention(c) (Object, UnsafeMutablePointer<CChar>, Int) -> UInt8 = unsafe function("CFStringGetFileSystemRepresentation"),
              let encodingOfCodePage: @convention(c) (UInt32) -> UInt32 = function("CFStringConvertWindowsCodepageToEncoding"),
              let nullAllocator = unsafe dlsym(library, "kCFAllocatorNull")
        else { return nil }
        unsafe self.release = release
        unsafe self.makeMutable = makeMutable
        unsafe self.makeMutableCopy = makeMutableCopy
        unsafe self.makeMutableOver = makeMutableOver
        unsafe self.setCharacters = setCharacters
        unsafe self.characters = characters
        unsafe self.makeFromCharacters = makeFromCharacters
        unsafe self.makeCopying = makeCopying
        unsafe self.makeReferring = makeReferring
        unsafe self.replaceAll = replaceAll
        unsafe self.uppercase = uppercase
        unsafe self.fold = fold
        unsafe self.normalize = normalize
        unsafe self.length = length
        unsafe self.bytes = bytes
        unsafe self.fileSystemNameSize = fileSystemNameSize
        unsafe self.fileSystemName = fileSystemName
        self.encodingOfCodePage = encodingOfCodePage
        // Unsafe: the constant's value, an object's address. Safe: it's a pointer, set before `dlopen` returns.
        nullAllocatorAddress = unsafe UInt(bitPattern: nullAllocator.load(as: UnsafeRawPointer?.self))
    }
}

/// One of Core Foundation's mutable strings, released with this.
@safe
final class CoreString {
    enum Form: Int {
        // `CFStringNormalizationForm`'s.
        case decomposed = 0, compatibilityDecomposed = 1, composed = 2
    }

    struct Folding: OptionSet {
        let rawValue: UInt
        // `CFStringCompareFlags`'.
        static let caseInsensitive = Folding(rawValue: 1)
        static let diacriticInsensitive = Folding(rawValue: 128)
        static let widthInsensitive = Folding(rawValue: 256)
    }

    // Unsafe, wherever it's used: a C call on an object. Safe: it's a mutable string, this one's until `deinit`.
    private let object: CoreFoundation.Object
    private let calls: CoreFoundation

    private init(_ object: CoreFoundation.Object, _ calls: CoreFoundation) {
        unsafe self.object = object
        self.calls = calls
    }

    deinit { unsafe calls.release(object) }

    /// An empty one, to be used again and again.
    convenience init?() {
        guard let calls = CoreFoundation.loaded, let object = unsafe calls.makeMutable(nil, 0) else { return nil }
        unsafe self.init(object, calls)
    }

    /// (From UTF-16: of UTF-8 bytes Core Foundation takes a U+FEFF at their front for a mark of their order, and leaves it out.)
    convenience init?(_ text: String) {
        guard let calls = CoreFoundation.loaded else { return nil }
        // Unsafe: the array's characters, which Core Foundation copies. Safe: valid inside the closure.
        let made = Array(text.utf16).withUnsafeBufferPointer { unsafe calls.makeFromCharacters(nil, $0.baseAddress, $0.count) }
        unsafe self.init(copyOf: made, calls)
    }

    /// `nil` where the bytes aren't text in `encoding`.
    convenience init?(copying bytes: RawSpan, encoding: UInt32) {
        guard let calls = CoreFoundation.loaded else { return nil }
        // Unsafe: the span's bytes, which Core Foundation copies. Safe: valid inside the closure.
        let made = bytes.withUnsafeBytes { buffer in
            unsafe calls.makeCopying(nil, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, encoding, 0)
        }
        unsafe self.init(copyOf: made, calls)
    }

    /// A mutable copy of a string that a call made, which is released.
    private convenience init?(copyOf made: CoreFoundation.Object?, _ calls: CoreFoundation) {
        guard let made = unsafe made else { return nil }
        defer { unsafe calls.release(made) }
        guard let object = unsafe calls.makeMutableCopy(nil, 0, made) else { return nil }
        unsafe self.init(object, calls)
    }

    /// One whose characters are in `buffer`, for ``setCharacters(_:count:capacity:)``.
    ///
    /// - Parameter buffer: Room for `capacity` characters, there for as long as this is.
    @unsafe
    convenience init?(over buffer: UnsafeMutablePointer<UInt16>, capacity: Int) {
        guard let calls = CoreFoundation.loaded, let object = unsafe calls.makeMutableOver(nil, buffer, 0, capacity, calls.nullAllocator) else { return nil }
        unsafe self.init(object, calls)
    }

    @unsafe
    func setCharacters(_ buffer: UnsafeMutablePointer<UInt16>, count: Int, capacity: Int) { unsafe calls.setCharacters(object, buffer, count, capacity) }

    /// Whether the characters are still in `buffer`, not in memory that Core Foundation has made since.
    func isOver(_ buffer: UnsafeMutablePointer<UInt16>) -> Bool { unsafe calls.characters(object) == UnsafePointer(buffer) }

    /// Replaces the text by UTF-8. Returns `false`, with nothing changed, where it isn't that.
    func replace(withUTF8 bytes: RawSpan) -> Bool {
        // Unsafe: the span's bytes to Core Foundation without a copy. Safe: valid inside the closure, and the string (the null allocator: it frees nothing) is
        // used only there, and copied into this one.
        bytes.withUnsafeBytes { buffer in
            guard let string = unsafe calls.makeReferring(nil, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, CoreFoundation.utf8, 0, calls.nullAllocator)
            else { return false }
            unsafe calls.replaceAll(object, string)
            unsafe calls.release(string)
            return true
        }
    }

    func uppercase() { unsafe calls.uppercase(object, nil) }
    func fold(_ folding: Folding) { unsafe calls.fold(object, folding.rawValue, nil) }
    func normalize(_ form: Form) { unsafe calls.normalize(object, form.rawValue) }

    /// Writes the text's UTF-8 to the front of `bytes`, which grows if it has to.
    ///
    /// - Returns: How many bytes it is.
    func copyUTF8(into bytes: inout [UInt8]) -> Int {
        let length = unsafe calls.length(object)
        var used = 0
        // Unsafe: measuring into a local, no buffer. Safe: `nil` and 0 for it.
        _ = unsafe calls.bytes(object, 0, length, CoreFoundation.utf8, 0, 0, nil, 0, &used)
        if bytes.count < used { bytes = [UInt8](repeating: 0, count: max(used, 2 * bytes.count)) }
        // Unsafe: the bytes into the array. Safe: at least `used` bytes of room (above), valid inside the closure.
        _ = bytes.withUnsafeMutableBufferPointer { unsafe calls.bytes(object, 0, length, CoreFoundation.utf8, 0, 0, $0.baseAddress, used, nil) }
        return used
    }

    var utf8: [UInt8] {
        var bytes: [UInt8] = []
        let count = copyUTF8(into: &bytes)
        bytes.removeLast(bytes.count - count)
        return bytes
    }

    var text: String { String(decoding: utf8, as: UTF8.self) }

    var fileSystemName: String? {
        let size = unsafe calls.fileSystemNameSize(object)
        guard size > 0 else { return nil }
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: size) { buffer in
            // Unsafe: the name and its NUL into the buffer. Safe: it has the room that Core Foundation asks for, and is read as a C string only if it was written.
            guard let base = buffer.baseAddress, unsafe calls.fileSystemName(object, base, size) != 0 else { return nil }
            return unsafe String(cString: base)
        }
    }
}
#endif
