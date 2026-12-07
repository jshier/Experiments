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
        /// Alternatives of one width, as group expressions (from text, or numbers in the record's order).
        case oneOf(width: Int, values: [String])
        /// A number stored as `width` bytes in `order`, the record's byte order argument as written: built by
        /// `ByteN(value, order)` at compile time, whatever expression the order is (a constant, `.bigEndian`, …).
        case number(width: Int, value: UInt64, order: String)

        var width: Int {
            switch self {
            case let .constant(bytes): bytes.count
            case let .oneOf(width, _): width
            case let .number(width, _, _): width
            }
        }

        /// The group value a constant or number is, as an expression.
        var expression: String {
            switch self {
            case let .constant(bytes): byteGroupExpression(bytes)
            case let .number(width, value, order): Self.numberExpression(width: width, value: value, order: order)
            case .oneOf: preconditionFailure("one-of has no single value")
            }
        }

        /// Every value the field accepts, as expressions: the first is the one written.
        var alternatives: [String] {
            switch self {
            case .constant, .number: [expression]
            case let .oneOf(_, values): values
            }
        }

        /// `value` as a `width`-byte group in `order`, as an expression the compiler folds.
        static func numberExpression(width: Int, value: UInt64, order: String) -> String {
            width == 1 ? byteGroupExpression([UInt8(value)]) : "Byte\(width)(0x\(String(value, radix: 16, uppercase: true)), \(order))"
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
        /// The field's own byte order (`@Field(Byte4.self, .bigEndian)`), overriding the record's.
        var order: String?
        /// A fixed-count array (`@Field(Byte4.self, count: 16) var x: InlineArray<16, UInt32>`): its count, element
        /// type, and the element's kind.
        var array: (count: Int, element: String, kind: FieldValueKind)?

        var byteCount: String {
            if let magic { return String(magic.width) }
            if let digits { return String(digits.count) }
            let element = group.map { $0 == "Byte" ? "1" : String($0.dropFirst("Byte".count)) } ?? "\(array?.element ?? type).byteCount"
            guard let array else { return element }
            return "\(array.count) * \(element)"
        }

        /// A `Padding<…>` or `Reserved<…>` field, which holds no value: its initializer parameter defaults.
        var isFiller: Bool {
            magic == nil && digits == nil && group == nil && array == nil && (type.hasPrefix("Padding<") || type.hasPrefix("Reserved<"))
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
        // The numeric form's width comes first, unlabeled (the text form's later alternatives are unlabeled too).
        if !alternatives.isEmpty, let first = property.arguments.first, first.label == nil {
            let groupArgument = first.expression
            // Numbers of one width, in the record's byte order: `@Magic(Byte4.self, oneOf: 0xFEED_FACE, 0xFEED_FACF)`.
            guard let width = byteGroupWidth(groupArgument.metatypeName) else {
                throw MacroError("'\(property.name)': @Magic(_:oneOf:) names its width: @Magic(Byte4.self, oneOf: …)", at: property.declaration)
            }
            guard let order else {
                throw MacroError("'\(property.name)': numbers as a magic need the record's byte order; in a record read in the cursor's order, give their bytes (oneOf: \"…\")",
                                 at: property.declaration)
            }
            var values: [UInt64] = []
            for alternative in alternatives {
                guard let value = alternative.integerLiteralValue, width == 8 || value >> (8 * UInt64(width)) == 0 else {
                    throw MacroError("'\(property.name)': @Magic(_:oneOf:) takes integer literals that fit in \(width) bytes", at: property.declaration)
                }
                values.append(value)
            }
            guard Set(values).count == values.count else {
                throw MacroError("'\(property.name)': @Magic(oneOf:) names an alternative twice", at: property.declaration)
            }
            return .oneOf(width: width, values: values.map { MagicBytes.numberExpression(width: width, value: $0, order: order) })
        }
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
            return .oneOf(width: decoded[0].count, values: decoded.map(byteGroupExpression))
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
                case (.constant, _) where property.type != "Magic", (.number, _) where property.type != "Magic":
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
                return try field(property, kind: kind)
            case nil:
                // A nested record (anything FixedSizeBinary & BinaryParsable & BinaryWritable), or Padding/Reserved.
                return Field(name: property.name, type: property.type, kind: kind, group: nil, expected: nil)
            case let name?:
                throw MacroError("@\(name) belongs in a @BitFields type", at: property.declaration)
            }
        }
    }

    /// A `@Field(group)` property: a byte group, optionally its own byte order, an expected value, or a count.
    static func field(_ property: MarkedProperty, kind: FieldValueKind) throws -> Field {
        let unlabeled = property.arguments.filter { $0.label == nil }.map(\.expression)
        let group = unlabeled.first.map(\.metatypeName)
        if let group, byteGroupWidth(group) == nil {
            throw MacroError("@Field in a @BinaryRecord names its width: @Field(Byte2.self), or @Field(Byte.self) for one byte",
                             at: property.declaration)
        }
        let order = unlabeled.count > 1 ? unlabeled[1].trimmedDescription : nil
        if order != nil, group == "Byte" {
            throw MacroError("'\(property.name)': a single byte has no byte order", at: property.declaration)
        }
        let expected = property.argument("expecting")?.trimmedDescription

        // The value's type: the property's, or its elements' for an array.
        var array: (count: Int, element: String, kind: FieldValueKind)?
        if let countArgument = property.argument("count") {
            guard let count = countArgument.integerLiteralValue, count > 0, let parts = inlineArrayParts(property.type) else {
                throw MacroError("'\(property.name)': @Field(count:) takes a literal count, for an InlineArray<count, Element> property",
                                 at: property.declaration)
            }
            guard parts.count == String(count) else {
                throw MacroError("'\(property.name)': @Field(count: \(count)) for an array of \(parts.count)", at: property.declaration)
            }
            guard expected == nil else {
                throw MacroError("'\(property.name)': an array field has no expected value", at: property.declaration)
            }
            array = (Int(count), parts.element, FieldValueKind(type: parts.element))
        } else if group == nil {
            throw MacroError("@Field in a @BinaryRecord names its width: @Field(Byte2.self), or @Field(Byte.self) for one byte",
                             at: property.declaration)
        }
        switch array?.kind ?? kind {
        case .bool:
            throw MacroError("'\(property.name)': a Bool field belongs in a @BitFields type", at: property.declaration)
        case .bits:
            throw MacroError("'\(property.name)': Bits fields belong in a @BitFields type", at: property.declaration)
        case .integer where group == nil:
            throw MacroError("'\(property.name)': an array of integers names their width: @Field(Byte4.self, count: …)", at: property.declaration)
        case let .float(type):
            let width = type == "Float" ? 4 : 8
            guard let group, byteGroupWidth(group) == width else {
                throw MacroError("'\(property.name)': a \(type) field is \(width) bytes: @Field(Byte\(width).self)", at: property.declaration)
            }
        case .rawRepresentable where group == nil && order != nil:
            throw MacroError("'\(property.name)': a nested record has no byte order of its own", at: property.declaration)
        default:
            break
        }
        return Field(name: property.name, type: property.type, kind: kind, group: group, expected: expected, order: order, array: array)
    }

    /// The `hasMagic(_:)` member, for a record whose first field is a magic number.
    static func hasMagicMember(_ magic: MagicBytes, inlinable: String, access: String) -> DeclSyntax {
        let tests = magic.alternatives.map { "bytes.hasPrefix(\($0))" }.joined(separator: " || ")
        return """
        /// Whether `bytes` start with the record's magic number: for telling formats apart before parsing one.
        \(raw: inlinable)\(raw: access)static func hasMagic(_ bytes: RawSpan) -> Bool {
        \(raw: tests)
        }
        """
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
            var members: [DeclSyntax] = [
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
            if let magic = fields.first?.magic {
                members.append(hasMagicMember(magic, inlinable: inlinable, access: access))
            }
            return members
        }
    }

    // Generated code names its parameters and locals `__reader`, `__writer`, `__start`, and `__record` (a prefix),
    // a field's locals `<field>__…` (a suffix, so a field named `record` can't produce `__record`), and reads
    // properties as `self.<field>` when writing: no property name (`record`, `writer`, `kindIndex`) collides with them
    // (review 2026-11-28, finding 2).

    /// The statements reading `field` from `__record` and writing it to `__writer`. `order` is the byte order
    /// argument (`, .littleEndian`), or empty for a record in the cursor's order.
    static func code(for field: Field, order recordOrder: String) -> (read: String, write: String) {
        if let magic = field.magic { return code(for: field, magic: magic) }
        let name = field.name
        if let digits = field.digits {
            return ("self.\(name) = try __record.read(\(field.type).self, \(digits.label): \(digits.count))",
                    "try __writer.write(self.\(name), \(digits.label): \(digits.count))")
        }
        let order = field.order.map { ", \($0)" } ?? recordOrder
        if let array = field.array {
            // Each element read in the initializer's closure, in order; written by index.
            let element = valueCode(type: array.element, kind: array.kind, group: field.group, order: order)
            return ("self.\(name) = try \(field.type) { (_: Int) throws(BytesError) in \(element.read) }",
                    "for \(name)__index in 0..<\(array.count) {\n\(element.write("self.\(name)[\(name)__index]"))\n}")
        }
        let value = valueCode(type: field.type, kind: field.kind, group: field.group, order: order)
        let write = value.write("self.\(name)")
        guard let expected = field.expected else { return ("self.\(name) = \(value.read)", write) }
        return ("""
        let \(name)__ = \(value.read)
        guard \(name)__ == \(expected) else { throw .mismatch }
        self.\(name) = \(name)__
        """, write)
    }

    /// A value of `type` stored as `group` (`nil` for a nested record): the expression reading it from `__record`,
    /// and the statement writing an expression's value to `__writer`.
    static func valueCode(type: String, kind: FieldValueKind, group: String?, order: String) -> (read: String, write: (String) -> String) {
        guard let group else { return ("try \(type)(parsing: &__record)", { "try \($0).write(to: &__writer)" }) }
        switch (group, kind) {
        case ("Byte", .integer("UInt8")), ("Byte", .integer("Int8")):
            return ("try __record.read(\(type).self)", { "try __writer.write(\($0))" })
        case ("Byte", _):
            // Other integers by their signedness (fixed-width signed types are two's complement, `Int` and unsigned
            // types unsigned values); any other type (an enum, an alias) through `asField`, which picks the same rule.
            return ("try __record.read(\(type).self, asField: Byte.self)", { "try __writer.write(\($0), asField: Byte.self)" })
        case let (_, .integer(integer)):
            let label = kind.isSignedFixedWidth ? "asSigned" : "as"
            return ("try __record.read(\(integer).self, \(label): \(group).self\(order))",
                    { "try __writer.write(\($0), \(label): \(group).self\(order))" })
        case (_, .float):
            return ("try __record.read(\(type).self\(order))", { "try __writer.write(\($0)\(order))" })
        default:
            // A type the plugin can't see through: an enum or option set, or an alias of an integer type.
            return ("try __record.read(\(type).self, asField: \(group).self\(order))",
                    { "try __writer.write(\($0), asField: \(group).self\(order))" })
        }
    }

    /// A `@Magic` field's statements: one compare of the group read for a constant (`expect`, `.mismatch`
    /// otherwise), one read and a compare per alternative for one-of.
    static func code(for field: Field, magic: MagicBytes) -> (read: String, write: String) {
        let name = field.name
        switch magic {
        case .constant, .number:
            let value = magic.expression
            return ("try __record.expect(\(value))\nself.\(name) = .init()", "try __writer.write(\(value))")
        case let .oneOf(width, values):
            let group = width == 1 ? "Byte" : "Byte\(width)"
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
            let inlinable = genericInliningAttributes(access)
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
            try self.validate()
            } catch {
            __reader.rewind(to: __start)
            throw error
            }
            }
            /// Writes the record's fields in order, with one capacity check. Leaves the writer where it was if it throws.
            \(raw: inlinable)\(raw: access)func write<Mode: \(raw: mode)>(to __writer: inout GenericBytesWriter<Mode>) throws(BytesError) {
            guard __writer.remainingByteCount >= Self.byteCount else { throw .insufficientCapacity }
            let __start = __writer.position
            do throws(BytesError) {
            \(raw: code.map(\.write).joined(separator: "\n"))
            } catch {
            __writer.rewind(to: __start)
            throw error
            }
            }
            }
            """
            return [declaration.cast(ExtensionDeclSyntax.self)]
        } catch {
            return []
        }
    }
}
