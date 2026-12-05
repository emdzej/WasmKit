/// Checks the contents of a `(@custom "name" ...)` annotation, which a text module may give in
/// place of `@name` annotations, against the name section's binary format.
///
/// An engine ignores a name section it cannot decode, as it does any custom section. The text
/// format is where one is written by hand, so a mistake in it is reported there.
///
/// > Note: <https://github.com/WebAssembly/extended-name-section>
enum NameSectionCheck {
    /// The kind of each subsection's payload, by subsection id.
    private enum Payload {
        /// A name: the module's.
        case name
        /// A name map: an index and a name, for each named entity.
        case nameMap
        /// An indirect name map: for each entity with named members, its index and a name map.
        case indirectNameMap
    }

    private static let subsections: [(name: String, payload: Payload)] = [
        ("module", .name), ("function", .nameMap), ("local", .indirectNameMap), ("label", .indirectNameMap),
        ("type", .nameMap), ("table", .nameMap), ("memory", .nameMap), ("global", .nameMap),
        ("elem", .nameMap), ("data", .nameMap), ("field", .indirectNameMap), ("tag", .nameMap),
        ("param", .indirectNameMap), ("tag param", .indirectNameMap),
    ]

    static func check(_ bytes: [UInt8]) throws(WatParserError) {
        var section = Reader(bytes: bytes[...], end: "name section")
        var lastID: Int?
        while !section.bytes.isEmpty {
            let id = Int(try section.byte())
            // Ids increase, so each subsection appears at most once.
            guard id < subsections.count, lastID.map({ id > $0 }) ?? true else {
                throw error("invalid name subsection id")
            }
            lastID = id
            let size = Int(try section.u32())
            var subsection = Reader(bytes: try section.take(size), end: "name subsection")
            let (kind, payload) = subsections[id]
            switch payload {
            case .name:
                _ = try subsection.name()
            case .nameMap:
                try subsection.nameMap(kind: kind)
            case .indirectNameMap:
                let count = try subsection.u32()
                var last: UInt32?
                for _ in 0..<count {
                    let index = try subsection.u32()
                    guard last.map({ index > $0 }) ?? true else {
                        throw error(last == index ? "custom @name: duplicate \(kind) name" : "custom @name: \(kind) names out of order")
                    }
                    last = index
                    try subsection.nameMap(kind: kind)
                }
            }
            guard subsection.bytes.isEmpty else { throw error("name subsection size mismatch") }
        }
    }

    private static func error(_ message: String) -> WatParserError {
        WatParserError(message, location: nil)
    }

    private struct Reader {
        var bytes: ArraySlice<UInt8>
        /// What ends where `bytes` do, for the error on reading past them.
        let end: String

        mutating func byte() throws(WatParserError) -> UInt8 {
            guard let byte = bytes.popFirst() else { throw NameSectionCheck.error("unexpected end of \(end)") }
            return byte
        }

        mutating func take(_ count: Int) throws(WatParserError) -> ArraySlice<UInt8> {
            guard count <= bytes.count else { throw NameSectionCheck.error("unexpected end of \(end)") }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count)
        }

        /// An unsigned LEB128 integer of at most 32 bits.
        mutating func u32() throws(WatParserError) -> UInt32 {
            var result: UInt64 = 0
            for index in 0..<5 {
                let byte = try byte()
                result |= UInt64(byte & 0x7F) << UInt64(7 * index)
                if byte & 0x80 == 0 {
                    guard result <= UInt64(UInt32.max) else { break }
                    return UInt32(result)
                }
            }
            throw NameSectionCheck.error("integer too large")
        }

        mutating func name() throws(WatParserError) -> String {
            let bytes = Array(try take(Int(try u32())))
            // As `takeCustomAnnotation` decodes a section name, which also runs where
            // `String(validating:as:)` is unavailable.
            guard let name = bytes.withUnsafeBufferPointer({ String._tryFromUTF8($0) }) else {
                throw NameSectionCheck.error("malformed UTF-8 encoding")
            }
            return name
        }

        /// Indices increase, so none is named twice.
        mutating func nameMap(kind: String) throws(WatParserError) {
            let count = try u32()
            var last: UInt32?
            for _ in 0..<count {
                let index = try u32()
                guard last.map({ index > $0 }) ?? true else {
                    throw NameSectionCheck.error(
                        last == index ? "custom @name: duplicate \(kind) name" : "custom @name: \(kind) names out of order")
                }
                last = index
                _ = try name()
            }
        }
    }
}
