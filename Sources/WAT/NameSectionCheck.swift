/// Checks the contents of a `(@custom "name" ...)` annotation, which a text module may give in
/// place of `@name` annotations, against the name section's binary format.
///
/// An engine ignores a name section it cannot decode, as it does any custom section. The text
/// format is where one is written by hand, so a mistake in it is reported there.
///
/// > Note: <https://github.com/WebAssembly/extended-name-section>
import WasmTypes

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

    /// What a module has for a name section to name.
    struct Module {
        /// By function index, imports first: its parameters and locals.
        var localCounts: [Int]
        /// By function index: the labels its body opens.
        var labelCounts: [Int]
        var types: [CompositeType]
        var tableCount: Int
        var memoryCount: Int
        var globalCount: Int
        var elemCount: Int
        var dataCount: Int
        /// By tag index, imports first: the parameters of its type.
        var tagParameterCounts: [Int]
    }

    /// Checks that a name section, which `check` has found well-formed, names only what
    /// `module` has, as the reference interpreter does for `assert_invalid_custom`.
    static func checkIndices(_ bytes: [UInt8], of module: Module) throws(WatParserError) {
        func outOfRange(_ kind: String, _ index: UInt32, count: Int) throws(WatParserError) {
            guard Int(index) < count else { throw error("custom @name: invalid \(kind) index \(index)") }
        }
        var section = Reader(bytes: bytes[...], end: "name section")
        while !section.bytes.isEmpty {
            let id = try section.byte()
            var subsection = Reader(bytes: try section.take(Int(try section.u32())), end: "name subsection")
            switch id {
            case 0:
                continue
            case 1, 4, 5, 6, 7, 8, 9, 11:
                let (kind, count): (String, Int) =
                    switch id {
                    case 1: ("function", module.localCounts.count)
                    case 4: ("type", module.types.count)
                    case 5: ("table", module.tableCount)
                    case 6: ("memory", module.memoryCount)
                    case 7: ("global", module.globalCount)
                    case 8: ("elem", module.elemCount)
                    case 9: ("data", module.dataCount)
                    default: ("tag", module.tagParameterCounts.count)
                    }
                for index in try subsection.nameMapIndices() {
                    try outOfRange(kind, index, count: count)
                }
            default:
                // An indirect name map: an entity, then its members.
                for _ in 0..<(try subsection.u32()) {
                    let outer = try subsection.u32()
                    let members = try subsection.nameMapIndices()
                    let memberCount: Int
                    let member: String
                    let owner: String
                    switch id {
                    case 2, 3:
                        try outOfRange("function", outer, count: module.localCounts.count)
                        memberCount = id == 2 ? module.localCounts[Int(outer)] : module.labelCounts[Int(outer)]
                        (member, owner) = (id == 2 ? "local" : "label", "function")
                    case 10, 12:
                        try outOfRange("type", outer, count: module.types.count)
                        switch (id, module.types[Int(outer)]) {
                        case (10, .structType(let s)): memberCount = s.fields.count
                        case (12, .function(let f)): memberCount = f.parameters.count
                        default: throw error("custom @name: \(id == 10 ? "non-struct" : "non-function") type \(outer)")
                        }
                        (member, owner) = (id == 10 ? "field" : "param", "type")
                    default:
                        try outOfRange("tag", outer, count: module.tagParameterCounts.count)
                        memberCount = module.tagParameterCounts[Int(outer)]
                        (member, owner) = ("param", "tag")
                    }
                    for index in members where Int(index) >= memberCount {
                        throw error("custom @name: invalid \(member) index \(index) for \(owner) \(outer)")
                    }
                }
            }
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

        /// The indices of a name map.
        mutating func nameMapIndices() throws(WatParserError) -> [UInt32] {
            var indices: [UInt32] = []
            for _ in 0..<(try u32()) {
                indices.append(try u32())
                _ = try name()
            }
            return indices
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
