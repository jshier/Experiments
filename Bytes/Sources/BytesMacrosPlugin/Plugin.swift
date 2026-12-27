internal import SwiftCompilerPlugin
internal import SwiftDiagnostics
internal import SwiftParser
public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

@main
struct BytesMacrosPlugin: CompilerPlugin {
    let providingMacros: [any Macro.Type] = [
        BitFieldsMacro.self,
        BinaryRecordMacro.self,
        FieldMarkerMacro.self,
        ASCIISetMacro.self,
        JSONRecordMacro.self,
    ]
}

/// `#asciiSet("…")`: an `ASCIISet` of the literal's characters, as its 16-byte table, so a `static let` of it is a
/// constant and nothing is computed at run time.
public struct ASCIISetMacro: ExpressionMacro {
    public static func expansion(
        of node: some FreestandingMacroExpansionSyntax, in context: some MacroExpansionContext
    ) throws -> ExprSyntax {
        guard let argument = node.arguments.first?.expression, let bytes = argument.stringLiteralBytes else {
            throw MacroError("#asciiSet takes a string literal of the set's characters", at: node)
        }
        guard !bytes.contains(where: { $0 >= 0x80 }) else {
            throw MacroError("#asciiSet's characters must be ASCII", at: node)
        }
        var columns = [UInt8](repeating: 0, count: 16)
        for byte in bytes {
            columns[Int(byte & 0x0F)] |= 1 << (byte >> 4)
        }
        // A Byte16 literal is in memory order: its first two digits are byte 0.
        let digits = columns.enumerated().map { ($0 > 0 && $0 % 2 == 0 ? "_" : "") + hex($1, width: 2) }.joined()
        return "ASCIISet(columns: 0x\(raw: digits))"
    }
}

/// `@Flag`, `@Field`: markers read by `@BitFields` and `@BinaryRecord`; they expand to nothing themselves.
public struct FieldMarkerMacro: PeerMacro {
    public static func expansion(
        of node: AttributeSyntax, providingPeersOf declaration: some DeclSyntaxProtocol, in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] { [] }
}

/// An error a macro reports at a node.
struct MacroError: Error, DiagnosticMessage {
    let message: String
    /// The node the error is about (a property), or `nil` for the attribute itself.
    let node: Syntax?
    var diagnosticID: MessageID { MessageID(domain: "BytesMacros", id: "error") }
    var severity: DiagnosticSeverity { .error }
    init(_ message: String, at node: some SyntaxProtocol? = Syntax?.none) {
        self.message = message
        self.node = node.map { Syntax($0) }
    }
}

extension MacroExpansionContext {
    /// Runs an expansion, reporting an error about a property at the property (errors about the
    /// attribute are reported there by the caller).
    func reportingAtProperties<Declaration>(_ body: () throws -> [Declaration]) throws -> [Declaration] {
        do {
            return try body()
        } catch let error as MacroError {
            guard let node = error.node else { throw error }
            diagnose(Diagnostic(node: node, message: error))
            return []
        }
    }
}

/// A stored property of the struct a macro is attached to, with its marker attribute.
struct MarkedProperty {
    let name: String
    let type: String
    let marker: AttributeSyntax?
    let declaration: VariableDeclSyntax

    var markerName: String? {
        marker?.attributeName.as(IdentifierTypeSyntax.self)?.name.text
    }

    /// The marker's argument labeled `label` (or the first unlabeled one for `nil`), as source text.
    func argument(_ label: String?) -> ExprSyntax? {
        guard case let .argumentList(arguments) = marker?.arguments else { return nil }
        return arguments.first { $0.label?.text == label }?.expression
    }

    /// The marker's arguments, labeled or not, in order.
    var arguments: [LabeledExprSyntax] {
        guard case let .argumentList(arguments) = marker?.arguments else { return [] }
        return Array(arguments)
    }

    /// The variadic argument that starts at the one labeled `label`: it and the unlabeled ones after it.
    func variadicArguments(_ label: String) -> [ExprSyntax] {
        var values: [ExprSyntax] = []
        var collecting = false
        for argument in arguments {
            if argument.label?.text == label { collecting = true } else if argument.label != nil { collecting = false }
            if collecting { values.append(argument.expression) }
        }
        return values
    }
}

extension DeclGroupSyntax {
    /// The stored properties, in order, with their `@Flag`/`@Field` markers.
    func markedProperties() throws -> [MarkedProperty] {
        var properties: [MarkedProperty] = []
        for member in memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self),
                  !variable.modifiers.contains(where: { $0.name.text == "static" }) else { continue }
            for binding in variable.bindings {
                // Computed properties aren't fields.
                if let accessor = binding.accessorBlock, case .getter = accessor.accessors { continue }
                if let accessor = binding.accessorBlock, case let .accessors(list) = accessor.accessors,
                   list.contains(where: { $0.accessorSpecifier.tokenKind == .keyword(.get) }) { continue }
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { continue }
                guard let type = binding.typeAnnotation?.type.trimmedDescription else {
                    throw MacroError("'\(name)' needs a type annotation", at: variable)
                }
                let marker = variable.attributes.compactMap { $0.as(AttributeSyntax.self) }.first {
                    let name = $0.attributeName.as(IdentifierTypeSyntax.self)?.name.text
                    return name == "Flag" || name == "Field" || name == "Magic"
                }
                properties.append(MarkedProperty(name: name, type: type, marker: marker, declaration: variable))
            }
        }
        return properties
    }

    /// `public ` if the type is public, so generated members match its access.
    var accessPrefix: String {
        modifiers.contains { $0.name.text == "public" || $0.name.text == "package" }
            ? (modifiers.first { $0.name.text == "public" || $0.name.text == "package" }!.name.text + " ") : ""
    }
}

/// The attributes every generated member carries: `@inline(always)` (SE-0496, a guarantee: `@inline(__always)` is a
/// hint the SIL inliner once declined for a 17-field record, which then returned through memory), plus `@inlinable`
/// when the type is visible outside its module. `access` is `accessPrefix`.
func inliningAttributes(_ access: String) -> String {
    access.isEmpty ? "@inline(always) " : "@inlinable @inline(always) "
}

/// The attributes of a generated generic member (the cursor-mode `init(parsing:)` and `write(to:)`): as
/// `inliningAttributes`, but `@export(implementation)` in a public type (no unspecialized copy linked into clients:
/// AGENTS.md's Swift style). A `package` type keeps `@inlinable`: 6.5-dev compilers crash on the other inside internal
/// and package types under `-enable-testing` (swiftlang/swift#90225).
func genericInliningAttributes(_ access: String) -> String {
    access == "public " ? "@export(implementation) @inline(always) " : inliningAttributes(access)
}

/// The kind of value a field holds, from its declared type.
enum FieldValueKind {
    case bool
    case integer(String)
    case bits(String)
    case float(String)
    /// Any other type: an enum or option set (through its raw value), a type alias of an integer, or a nested record.
    case rawRepresentable(String)

    init(type: String) {
        switch type {
        case "Bool": self = .bool
        case "Int", "UInt", "Int8", "UInt8", "Int16", "UInt16", "Int32", "UInt32", "Int64", "UInt64": self = .integer(type)
        case "Bit", "Crumb", "Nibble", "Byte": self = .bits(type)
        case "Float", "Double": self = .float(type)
        default:
            if type.hasPrefix("Bits<") { self = .bits(type) } else { self = .rawRepresentable(type) }
        }
    }

    /// Whether the type is a fixed-width signed integer: two's complement fields. `Int` reads unsigned values.
    var isSignedFixedWidth: Bool {
        if case let .integer(type) = self { return ["Int8", "Int16", "Int32", "Int64"].contains(type) }
        return false
    }
}

/// `InlineArray<16, UInt32>` or `[16 of UInt32]`: the count as written, and the element type; `nil` for other types.
func inlineArrayParts(_ type: String) -> (count: String, element: String)? {
    let inner: Substring
    if type.hasPrefix("InlineArray<"), type.hasSuffix(">") {
        inner = type.dropFirst("InlineArray<".count).dropLast()
        guard let comma = inner.firstIndex(of: ",") else { return nil }
        return (inner[..<comma].trimmingSpaces, inner[inner.index(after: comma)...].trimmingSpaces)
    }
    if type.hasPrefix("["), type.hasSuffix("]"), let of = type.firstRange(of: " of ") {
        return (type[type.index(after: type.startIndex)..<of.lowerBound].trimmingSpaces,
                type[of.upperBound..<type.index(before: type.endIndex)].trimmingSpaces)
    }
    return nil
}

extension Substring {
    var trimmingSpaces: String {
        String(drop { $0 == " " }.reversed().drop { $0 == " " }.reversed())
    }
}

/// The bounds of a closed range literal (`3...4`, as the compiler passes it unfolded or a test folded), or `nil`.
func closedRangeBounds(_ range: ExprSyntax?) -> ClosedRange<Int>? {
    let parts: [String]? = if let sequence = range?.as(SequenceExprSyntax.self) {
        sequence.elements.map(\.trimmedDescription)
    } else if let infix = range?.as(InfixOperatorExprSyntax.self) {
        [infix.leftOperand.trimmedDescription, infix.operator.trimmedDescription, infix.rightOperand.trimmedDescription]
    } else {
        nil
    }
    guard let parts, parts.count == 3, parts[1] == "...", let low = Int(parts[0]), let high = Int(parts[2]), low <= high else { return nil }
    return low...high
}

extension ExprSyntax {
    /// The type a `T.self` expression names, as source text (`Byte4` for `Byte4.self`); the expression's own
    /// text otherwise.
    var metatypeName: String {
        if let member = self.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "self", let base = member.base {
            return base.trimmedDescription
        }
        return trimmedDescription
    }

    /// The value of an integer literal (decimal, `0x`, `0o`, `0b`, with `_`s), or `nil` for anything else.
    var integerLiteralValue: UInt64? {
        guard let literal = self.as(IntegerLiteralExprSyntax.self) else { return nil }
        let text = literal.literal.text.filter { $0 != "_" }
        for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] where text.hasPrefix(prefix) {
            return UInt64(text.dropFirst(2), radix: radix)
        }
        return UInt64(text)
    }

    /// The bytes of a string literal without interpolations, its escapes decoded, or `nil` for anything else.
    var stringLiteralBytes: [UInt8]? {
        guard let literal = self.as(StringLiteralExprSyntax.self), let value = literal.representedLiteralValue else { return nil }
        return Array(value.utf8)
    }
}

/// The width of a byte group named in source (`Byte` 1, `Byte2` … `Byte16`), or `nil`.
func byteGroupWidth(_ name: String) -> Int? {
    if name == "Byte" { return 1 }
    guard name.hasPrefix("Byte"), let width = Int(name.dropFirst(4)), (2...16).contains(width) else { return nil }
    return width
}

/// `bytes` (1 to 16, in memory order) as an expression of their group: `(0x78 as Byte)`, or
/// `Byte4(littleEndian: 0x2172_6178)` (the first byte least significant), which the compiler folds to a constant.
func byteGroupExpression(_ bytes: [UInt8]) -> String {
    guard bytes.count > 1 else { return "(0x\(hex(bytes[0], width: 2)) as Byte)" }
    var digits = ""
    for (index, byte) in bytes.reversed().enumerated() {
        if index > 0 && index % 2 == 0 { digits += "_" }
        digits += hex(byte, width: 2)
    }
    return "Byte\(bytes.count)(littleEndian: 0x\(digits))"
}

/// `value` in uppercase hexadecimal, with leading zeros to `width` digits.
func hex(_ value: UInt8, width: Int) -> String {
    let digits = String(value, radix: 16, uppercase: true)
    return String(repeating: "0", count: max(0, width - digits.count)) + digits
}
