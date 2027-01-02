import Benchmark
import Bytes
import BytesTestSupport
import HTTPBytes
import RawStructuredFieldValues

// Structured Field Values (RFC 9651): HTTPBytes' views against swift-http-structured-headers' parser (what a Swift
// server on swift-nio parses with). Per iteration: 1,000 parses of one field value, every member, parameter, and value
// read (HTTPBytes decodes strings and byte sequences on demand: here only their lengths are read, as a caller checking
// a value would; swift-http-structured-headers decodes them while parsing).

let priorityValue = Array("u=5, i".utf8)
let dictionaryValue = Array("a=1, b;x=?0;y=\"some string\", c=(1 2 3);p=:cHJldGVuZCB0aGlzIGlzIGJpbmFyeQ==:, d=4.5, e=@1659578233, f=token".utf8)
let listValue = Array("\"Sec-CH-UA-Platform\", \"Sec-CH-UA-Model\", sec-ch-ua;v=\"126\", (1 2);q=0.5, ?1".utf8)

/// Every member of a dictionary: its key, value kind, and parameters, summed so nothing is optimized away.
@inline(never)
func walkHTTPBytesDictionary(_ bytes: [UInt8]) -> Int {
    var total = 0
    for _ in 0..<1_000 {
        var dictionary = HTTPStructuredDictionary(bytes.span.bytes)
        do {
            while let member = try dictionary.next() {
                total &+= member.key.byteCount
                switch member.value {
                case let .item(item):
                    total &+= weight(item.bareItem)
                    var parameters = item.parameters
                    while let parameter = parameters.next() {
                        total &+= parameter.key.byteCount
                    }
                case var .innerList(list):
                    while let item = list.next() {
                        total &+= weight(item.bareItem)
                    }
                }
            }
        } catch { return -1 }
    }
    return total
}

@inline(never)
func walkHTTPBytesList(_ bytes: [UInt8]) -> Int {
    var total = 0
    for _ in 0..<1_000 {
        var list = HTTPStructuredList(bytes.span.bytes)
        do {
            while let member = try list.next() {
                switch member {
                case let .item(item):
                    total &+= weight(item.bareItem)
                    var parameters = item.parameters
                    while let parameter = parameters.next() {
                        total &+= parameter.key.byteCount
                    }
                case var .innerList(inner):
                    while let item = inner.next() {
                        total &+= weight(item.bareItem)
                    }
                }
            }
        } catch { return -1 }
    }
    return total
}

@inline(__always)
func weight(_ item: HTTPStructuredBareItem) -> Int {
    switch item {
    case let .integer(value): Int(truncatingIfNeeded: value)
    case let .decimal(value): Int(truncatingIfNeeded: value.thousandths)
    case let .string(value): value.byteCount
    case let .token(value): value.byteCount
    case let .byteSequence(value): value.byteCount
    case let .boolean(value): value ? 1 : 0
    case let .date(value): Int(truncatingIfNeeded: value)
    case let .displayString(value): value.byteCount
    }
}

@inline(never)
func parsePriorities() -> Int {
    var total = 0
    for _ in 0..<1_000 {
        guard let priority = try? HTTPPriority(parsing: priorityValue.span.bytes) else { return -1 }
        total &+= priority.urgency &+ (priority.isIncremental ? 1 : 0)
    }
    return total
}

@inline(never)
func referenceDictionary(_ bytes: [UInt8]) -> Int {
    var total = 0
    for _ in 0..<1_000 {
        var parser = StructuredFieldValueParser(bytes)
        guard let dictionary = try? parser.parseDictionaryFieldValue() else { return -1 }
        for (key, value) in dictionary {
            total &+= key.utf8.count
            switch value {
            case let .item(item): total &+= item.rfc9651Parameters.count &+ 1
            case let .innerList(list): total &+= list.bareInnerList.count
            }
        }
    }
    return total
}

@inline(never)
func referenceList(_ bytes: [UInt8]) -> Int {
    var total = 0
    for _ in 0..<1_000 {
        var parser = StructuredFieldValueParser(bytes)
        guard let list = try? parser.parseListFieldValue() else { return -1 }
        for member in list {
            switch member {
            case let .item(item): total &+= item.rfc9651Parameters.count &+ 1
            case let .innerList(inner): total &+= inner.bareInnerList.count
            }
        }
    }
    return total
}

/// A dictionary of `count` members, every tenth of whose keys comes twice.
func manyMembers(_ count: Int, separator: String = ", ") -> [UInt8] {
    Array((0..<count).map { "key\($0 % 10 == 9 ? $0 / 2 : $0)=\($0)" }.joined(separator: separator).utf8)
}

let writtenDictionary = Lazy { manyMembers(1_000) }
let writtenItem = Lazy { Array("1;".utf8) + manyMembers(1_000, separator: ";") }
let longDisposition = Lazy { Array("attachment".utf8) + (0..<1_000).flatMap { Array("; name\($0)=a".utf8) } }

/// Writes a field from its parsed view; how many bytes that is.
@inline(never)
func rewrite(_ bytes: [UInt8], into output: inout [UInt8], _ write: (RawSpan, inout AlignedBytesWriter) throws(HTTPStructuredFieldError) -> Void) -> Int {
    var span = output.mutableSpan
    var writer = AlignedBytesWriter(&span)
    do throws(HTTPStructuredFieldError) { try write(bytes.span.bytes, &writer) } catch { return -1 }
    return writer.byteCount
}

func registerStructuredFieldBenchmarks() {
    func register(_ name: String, _ run: @escaping () -> Int) {
        // Unsafe: captured by a `@Sendable` setup. Safe: a benchmark's setup and body run in turn, never both at once.
        nonisolated(unsafe) let run = run
        Benchmark(name) { benchmark in
            for _ in benchmark.scaledIterations {
                blackHole(run())
            }
        } setup: {
            precondition(run() > 0, "\(name): failed")
        }
    }
    register("Structured Fields: 1,000 Priority fields: HTTPBytes HTTPPriority", parsePriorities)
    register("Structured Fields: 1,000 Priority fields: swift-http-structured-headers") { referenceDictionary(priorityValue) }
    register("Structured Fields: 1,000 dictionaries (7 members): HTTPBytes") { walkHTTPBytesDictionary(dictionaryValue) }
    register("Structured Fields: 1,000 dictionaries (7 members): swift-http-structured-headers") { referenceDictionary(dictionaryValue) }
    register("Structured Fields: 1,000 lists (5 members): HTTPBytes") { walkHTTPBytesList(listValue) }
    register("Structured Fields: 1,000 lists (5 members): swift-http-structured-headers") { referenceList(listValue) }

    let zeroAllocations = Benchmark.Configuration(
        metrics: [.mallocCountTotal], warmupIterations: 1, maxIterations: 10,
        thresholds: [.mallocCountTotal: BenchmarkThresholds(absolute: [.p0: 0, .p50: 0, .p90: 0, .p100: 0])]
    )
    Benchmark("Allocations:StructuredFields_dictionary", configuration: zeroAllocations) { benchmark in
        for _ in benchmark.scaledIterations {
            blackHole(walkHTTPBytesDictionary(dictionaryValue))
        }
    }

    // Written again: a usual dictionary, and what a peer may send to take up time. (1,000 are what RFC 9651 wants to be taken.)
    nonisolated(unsafe) var output = [UInt8](repeating: 0, count: 32 << 10)
    registerCountedRows([
        ("Structured Fields: 1,000 dictionaries (7 members) written", "StructuredFields_write_dictionaries", {
            var total = 0
            for _ in 0..<1_000 { total &+= rewrite(dictionaryValue, into: &output) { field, writer throws(HTTPStructuredFieldError) in try HTTPStructuredFieldEncoder.writeDictionary(HTTPStructuredDictionary(field), to: &writer) } }
            return total
        }),
        ("Structured Fields: a dictionary of 1,000 members written", "StructuredFields_write_dictionary_of_1000", {
            rewrite(writtenDictionary.value, into: &output) { field, writer throws(HTTPStructuredFieldError) in try HTTPStructuredFieldEncoder.writeDictionary(HTTPStructuredDictionary(field), to: &writer) }
        }),
        ("Structured Fields: 1,000 parameters written", "StructuredFields_write_1000_parameters", {
            rewrite(writtenItem.value, into: &output) { field, writer throws(HTTPStructuredFieldError) in try HTTPStructuredFieldEncoder.write(HTTPStructuredItem(parsing: field), to: &writer) }
        }),
        ("Content-Disposition: 10 of 1,000 parameters", "FieldValues_dispositions_of_1000", {
            let value = longDisposition.value
            var total = 0
            for _ in 0..<10 {
                guard let disposition = try? HTTPContentDisposition(parsing: value.span.bytes) else { return -1 }
                total &+= disposition.type.byteCount
            }
            return total
        }),
    ])
}
