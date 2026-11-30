public import SwiftSyntax
internal import SwiftSyntaxBuilder
public import SwiftSyntaxMacros

/// `@BinaryRecord(.littleEndian)`: a fixed-layout record, its fields in order. `@BinaryRecord` without a byte
/// order: the same, its integers in the byte order of the cursor that reads it.
///
/// ```swift
/// @BinaryRecord(.littleEndian)
/// struct LocalFileHeader {
///     @Field(Byte4.self, expecting: 0x0403_4B50) var signature: UInt32
///     @Field(Byte2.self) var version: UInt16
///     var flags: GeneralPurposeFlags          // a @BitFields type, or any FixedSizeBinary & BinaryParsable
///     @Field(Byte2.self) var method: CompressionMethod
///     @Field(Byte.self) var count: UInt8      // one byte
///     var unused: Padding<Byte2>              // skipped; Reserved<Byte2> must be zero
///     …
/// }
/// ```
///
/// Generates `byteCount` (the sum of the fields' sizes), a memberwise `init`, and `BinaryParsable` and
/// `BinaryWritable` conformances (`ByteOrderedParsable` and `ByteOrderedWritable` for a record in the cursor's
/// order). Parsing takes the record's bytes with one bounds check, then reads each field once from a cursor
/// whose length the optimizer knows, so the per-field checks fold away: the form of Bytes' "fixed-size records"
/// zip parser, which measured 30% fewer instructions than field-by-field reads.
public struct BinaryRecordMacro: MemberMacro, ExtensionMacro {
    /// A `@Magic` field's bytes, in memory order.
    enum MagicBytes {
        /// One sequence.
        case constant([UInt8])
        /// Alternatives of one width.
        case oneOf([[UInt8]])
        /// A number stored as `width` bytes in `order`, the record's byte order argument as written: built by
        /// `ByteN(value, order)` at compile time, whatever expression the order is (a constant, `.bigEndian`, …).
        case number(width: Int, value: UInt64, order: String)

        var width: Int {
            switch self {
            case let .constant(bytes): bytes.count
            case let .oneOf(alternatives): alternatives[0].count
            case let .number(width, _, _): width
            }
        }

        /// The group value a constant or number is, as an expression.
        var expression: String {
            switch self {
            case let .constant(bytes): byteGroupExpression(bytes)
            case let .number(1, value, _): byteGroupExpression([UInt8(value)])
            case let .number(width, value, order): "Byte\(width)(0x\(String(value, radix: 16, uppercase: true)), \(order))"
            case .oneOf: preconditionFailure("one-of has no single value")
            }
        }
    }

    struct Field {
        let name: String
        let type: String
        let kind: FieldValueKind
        /// `Byte4` for a `@Field(Byte4.self)`, `Byte` for a `@Field(Byte.self)`; `nil` for a nested record or a magic.
        let group: String?
        let expected: String?
        var magic: MagicBytes?
        /// A number in ASCII digits: `asciiOctalDigits` or `asciiHexDigits`, and how many.
        var digits: (label: String, count: Int)?

        var byteCount: String {
            if let magic { return String(magic.width) }
            if let digits { return String(digits.count) }
            guard let group else { return "\(type).byteCount" }
            return group == "Byte" ? "1" : String(group.dropFirst("Byte".count))
        }

        /// A `Padding<…>` or `Reserved<…>` field, which holds no value: its initializer parameter defaults.
        var isFiller: Bool {
            magic == nil && digits == nil && group == nil && (type.hasPrefix("Padding<") || type.hasPrefix("Reserved<"))
        }

        /// The initializer parameter's default, if it has one.
        var defaultValue: String? {
            if let expected { return expected }
            if isFiller || type == "Magic" { return ".init()" }
            if magic != nil, type == "Int" { return "0" }
            return nil
        }
    }

    /// The bytes a `@Magic` attribute names, checked. `order` is the record's byte order argument, or `nil` for the
    /// cursor's.
    static func magic(of property: MarkedProperty, order: String?) throws -> MagicBytes {
        /// `bytes`, checked to be 1 to 16 of them, and ASCII if they came from text.
        func checked(_ bytes: [UInt8], ascii: Bool) throws -> [UInt8] {
            guard (1...16).contains(bytes.count) else {
                throw MacroError("'\(property.name)': a magic number is 1 to 16 bytes, not \(bytes.count)", at: property.declaration)
            }
            if ascii, bytes.contains(where: { $0 >= 0x80 }) {
                throw MacroError("'\(property.name)': @Magic's text must be ASCII", at: property.declaration)
            }
            return bytes
        }
        if let text = property.argument("ascii") {
            guard let bytes = text.stringLiteralBytes else {
                throw MacroError("'\(property.name)': @Magic(ascii:) takes a string literal", at: property.declaration)
            }
            return try .constant(checked(bytes, ascii: true))
        }
        let byteArguments = property.variadicArguments("bytes")
        if !byteArguments.isEmpty {
            let values = byteArguments.map(\.integerLiteralValue)
            guard values.allSatisfy({ $0.map { $0 <= 0xFF } ?? false }) else {
                throw MacroError("'\(property.name)': @Magic(bytes:) takes integer literals from 0 to 0xFF", at: property.declaration)
            }
            return try .constant(checked(values.map { UInt8($0!) }, ascii: false))
        }
        let alternatives = property.variadicArguments("oneOf")
        if !alternatives.isEmpty {
            var decoded: [[UInt8]] = []
            for alternative in alternatives {
                guard let bytes = alternative.stringLiteralBytes else {
                    throw MacroError("'\(property.name)': @Magic(oneOf:) takes string literals", at: property.declaration)
                }
                try decoded.append(checked(bytes, ascii: true))
            }
            guard decoded.allSatisfy({ $0.count == decoded[0].count }) else {
                throw MacroError("'\(property.name)': @Magic(oneOf:)'s alternatives must all be \(decoded[0].count) bytes", at: property.declaration)
            }
            // A repeat would read back as the first, so its index wouldn't round-trip.
            guard Set(decoded).count == decoded.count else {
                throw MacroError("'\(property.name)': @Magic(oneOf:) names an alternative twice", at: property.declaration)
            }
            return .oneOf(decoded)
        }
        let unlabeled = property.arguments.filter { $0.label == nil }.map(\.expression)
        guard unlabeled.count == 2, let width = byteGroupWidth(unlabeled[0].metatypeName), let value = unlabeled[1].integerLiteralValue else {
            throw MacroError("@Magic names its bytes: @Magic(ascii: \"xar!\"), @Magic(bytes: 0x1F, 0x8B), @Magic(Byte4.self, 0x0403_4B50), or @Magic(oneOf: \"AA01\", \"YAA1\")",
                             at: property.declaration)
        }
        guard let order else {
            throw MacroError("'\(property.name)': a number as a magic needs the record's byte order; in a record read in the cursor's order, give its bytes (ascii: or bytes:)",
                             at: property.declaration)
        }
        guard width == 8 || value >> (8 * UInt64(width)) == 0 else {
            throw MacroError("'\(property.name)': 0x\(String(value, radix: 16, uppercase: true)) doesn't fit in \(width) bytes", at: property.declaration)
        }
        return .number(width: width, value: value, order: order)
    }

    /// The byte order the attribute names, or `nil` for the cursor's.
    static func byteOrder(of node: AttributeSyntax) -> String? {
        guard case let .argumentList(arguments) = node.arguments, let order = arguments.first?.expression else { return nil }
        return order.trimmedDescription
    }

    static func fields(of declaration: some DeclGroupSyntax, order: String?) throws -> [Field] {
        try declaration.markedProperties().map { property in
            let kind = FieldValueKind(type: property.type)
            switch property.markerName {
            case "Magic":
                let magic = try magic(of: property, order: order)
                switch (magic, kind) {
                case (.constant, _) where property.type != "Magic":
                    throw MacroError("'\(property.name)': a magic number stores nothing: declare it 'Magic'", at: property.declaration)
                case (.oneOf, .bool), (.oneOf, .bits):
                    throw MacroError("'\(property.name)': @Magic(oneOf:) stores the alternative's index: declare it 'Magic', 'Int', or an enum with Int raw values",
                                     at: property.declaration)
                case let (.oneOf, .integer(type)) where type != "Int":
                    throw MacroError("'\(property.name)': @Magic(oneOf:) stores the alternative's index: declare it 'Magic', 'Int', or an enum with Int raw values",
                                     at: property.declaration)
                default:
                    return Field(name: property.name, type: property.type, kind: kind, group: nil, expected: nil, magic: magic)
                }
            case "Field" where property.argument("octal") != nil || property.argument("hex") != nil:
                let octal = property.argument("octal") != nil
                let (label, limit) = octal ? ("asciiOctalDigits", 21) : ("asciiHexDigits", 16)
                guard let count = property.argument(octal ? "octal" : "hex")?.integerLiteralValue, (1...UInt64(limit)).contains(count) else {
                    throw MacroError("'\(property.name)': @Field(\(octal ? "octal" : "hex"):) takes 1 to \(limit) digits, as a literal",
                                     at: property.declaration)
                }
                guard case .integer = kind else {
                    throw MacroError("'\(property.name)': an ASCII number is an integer property", at: property.declaration)
                }
                return Field(name: property.name, type: property.type, kind: kind, group: nil, expected: nil,
                             digits: (label, Int(count)))
            case "Field":
                guard let group = property.argument(nil)?.metatypeName,
                      group == "Byte" || group.hasPrefix("Byte") && Int(group.dropFirst(4)) != nil else {
                    throw MacroError("@Field in a @BinaryRecord names its width: @Field(Byte2.self), or @Field(Byte.self) for one byte",
                                     at: property.declaration)
                }
                if case .bool = kind { throw MacroError("'\(property.name)': a Bool field belongs in a @BitFields type", at: property.declaration) }
                if case .bits = kind { throw MacroError("'\(property.name)': Bits fields belong in a @BitFields type", at: property.declaration) }
                return Field(name: property.name, type: property.type, kind: kind, group: group,
                             expected: property.argument("expecting")?.trimmedDescription)
            case nil:
                // A nested record (anything FixedSizeBinary & BinaryParsable & BinaryWritable), or Padding/Reserved.
                return Field(name: property.name, type: property.type, kind: kind, group: nil, expected: nil)
            case let name?:
                throw MacroError("@\(name) belongs in a @BitFields type", at: property.declaration)
            }
        }
    }

    public static func expansion(
        of node: AttributeSyntax, providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        try context.reportingAtProperties {
            let fields = try fields(of: declaration, order: byteOrder(of: node))
            let access = declaration.accessPrefix
            let inlinable = inliningAttributes(access)
            let parameters = fields.map { field in
                field.defaultValue.map { "\(field.name): \(field.type) = \($0)" } ?? "\(field.name): \(field.type)"
            }.joined(separator: ", ")
            let assignments = fields.map { "self.\($0.name) = \($0.name)" }.joined(separator: "\n")
            let sum = fields.map(\.byteCount).joined(separator: " + ")
            return [
                """
                \(raw: inlinable)\(raw: access)init(\(raw: parameters)) {
                \(raw: assignments)
                }
                """,
                """
                /// The record's size in bytes.
                \(raw: inlinable)\(raw: access)static var byteCount: Int { \(raw: sum.isEmpty ? "0" : sum) }
                """,
            ]
        }
    }

    // Generated code names its parameters and locals `__reader`, `__writer`, `__start`, and `__record` (a prefix),
    // a field's locals `<field>__…` (a suffix, so a field named `record` can't produce `__record`), and reads
    // properties as `self.<field>` when writing: no property name (`record`, `writer`, `kindIndex`) collides with them
    // (review 2026-11-28, finding 2).

    /// The statements reading `field` from `__record` and writing it to `__writer`. `order` is the byte order
    /// argument (`, .littleEndian`), or empty for a record in the cursor's order.
    static func code(for field: Field, order: String) -> (read: String, write: String) {
        if let magic = field.magic { return code(for: field, magic: magic) }
        let name = field.name
        if let digits = field.digits {
            return ("self.\(name) = try __record.read(\(field.type).self, \(digits.label): \(digits.count))",
                    "try __writer.write(self.\(name), \(digits.label): \(digits.count))")
        }
        guard let group = field.group else {
            return ("self.\(name) = try \(field.type)(parsing: &__record)", "try self.\(name).write(to: &__writer)")
        }
        // The value read, as an expression, and the statement writing the property.
        let value: String
        let write: String
        switch (group, field.kind) {
        case ("Byte", .integer("UInt8")), ("Byte", .integer("Int8")):
            value = "try __record.read(\(field.type).self)"
            write = "try __writer.write(self.\(name))"
        case let ("Byte", .integer(type)):
            // Fixed-width signed types are two's complement fields; `Int` and unsigned types, unsigned values.
            let byte = ["Int16", "Int32", "Int64"].contains(type) ? "Int8" : "UInt8"
            value = "\(type)(try __record.read(\(byte).self))"
            write = """
            guard let \(name)__ = \(byte)(exactly: self.\(name)) else { throw .invalidValue }
            try __writer.write(\(name)__)
            """
        case ("Byte", _):
            value = "try __record.read(\(field.type).self, as: Byte.self)"
            write = "try __writer.write(self.\(name), as: Byte.self)"
        case let (_, .integer(type)):
            let label = ["Int8", "Int16", "Int32", "Int64"].contains(type) ? "asSigned" : "as"
            value = "try __record.read(\(type).self, \(label): \(group).self\(order))"
            write = "try __writer.write(self.\(name), \(label): \(group).self\(order))"
        default:
            value = "try __record.read(\(field.type).self, as: \(group).self\(order))"
            write = "try __writer.write(self.\(name), as: \(group).self\(order))"
        }
        guard let expected = field.expected else { return ("self.\(name) = \(value)", write) }
        return ("""
        let \(name)__ = \(value)
        guard \(name)__ == \(expected) else { throw .mismatch }
        self.\(name) = \(name)__
        """, write)
    }

    /// A `@Magic` field's statements: one compare of the group read for a constant (`expect`, `.mismatch`
    /// otherwise), one read and a compare per alternative for one-of.
    static func code(for field: Field, magic: MagicBytes) -> (read: String, write: String) {
        let name = field.name
        switch magic {
        case .constant, .number:
            let value = magic.expression
            return ("try __record.expect(\(value))\nself.\(name) = .init()", "try __writer.write(\(value))")
        case let .oneOf(alternatives):
            let group = alternatives[0].count == 1 ? "Byte" : "Byte\(alternatives[0].count)"
            let values = alternatives.map(byteGroupExpression)
            let local = "\(name)__"
            let read = "let \(local) = try __record.read(\(group).self)"
            guard field.type != "Magic" else {
                let test = values.map { "\(local) == \($0)" }.joined(separator: " || ")
                return ("\(read)\nguard \(test) else { throw .mismatch }\nself.\(name) = .init()", "try __writer.write(\(values[0]))")
            }
            // The alternative's index, then the property's value from it.
            var chain = values.enumerated().map { "if \(local) == \($1) { \(local)Index = \($0) }" }.joined(separator: " else ")
            chain += " else { throw .mismatch }"
            let store = field.type == "Int"
                ? "self.\(name) = \(local)Index"
                : "guard let \(local)Value = \(field.type)(rawValue: \(local)Index) else { throw .invalidValue }\nself.\(name) = \(local)Value"
            let index = field.type == "Int" ? "self.\(name)" : "self.\(name).rawValue"
            var write = values.enumerated().map { "if \(index) == \($0) { try __writer.write(\($1)) }" }.joined(separator: " else ")
            write += " else { throw .invalidValue }"
            return ("\(read)\nlet \(local)Index: Int\n\(chain)\n\(store)", write)
        }
    }

    public static func expansion(
        of node: AttributeSyntax, attachedTo declaration: some DeclGroupSyntax, providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax], in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        // Errors are reported once, by the member expansion: here they just mean no extension.
        do {
            let order = byteOrder(of: node)
            let fields = try fields(of: declaration, order: order)
            let access = declaration.accessPrefix
            let inlinable = inliningAttributes(access)
            let code = fields.map { Self.code(for: $0, order: order.map { ", \($0)" } ?? "") }
            // A fixed order reads from a byte-aligned cursor over the record, from any reader; the cursor's order,
            // from a cursor in the same (byte-ordered) mode.
            let (conformances, mode, recordReader) = order == nil
                ? ("ByteOrderedParsable, ByteOrderedWritable", "ByteOrderedCursorMode", "GenericBytesReader<Mode>")
                : ("BinaryParsable, BinaryWritable", "BytesCursorMode", "AlignedBytesReader")
            let declaration: DeclSyntax = """
            extension \(type.trimmed): \(raw: conformances), FixedSizeBinary {
            /// Reads the record: its bytes with one bounds check, then each field once. Consumes nothing if it throws.
            \(raw: inlinable)\(raw: access)init<Mode: \(raw: mode)>(parsing __reader: inout GenericBytesReader<Mode>) throws(BytesError) {
            let __start = __reader.position
            var __record = \(raw: recordReader)(try __reader.read(byteCount: Self.byteCount))
            do throws(BytesError) {
            \(raw: code.map(\.read).joined(separator: "\n"))
            } catch {
            __reader.rewind(to: __start)
            throw error
            }
            }
            /// Writes the record's fields in order.
            \(raw: inlinable)\(raw: access)func write<Mode: \(raw: mode)>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
            \(raw: code.map(\.write).joined(separator: "\n"))
            }
            }
            """
            return [declaration.cast(ExtensionDeclSyntax.self)]
        } catch {
            return []
        }
    }
}
