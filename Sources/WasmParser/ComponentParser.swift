#if ComponentModel
    import WasmTypes
    import ComponentModel

    /// A streaming parser for WebAssembly Component Model binary format.
    /// For proposed production rules refer to https://github.com/WebAssembly/component-model/blob/7479890cb506d0f8f687595a4d41361ff8a2a194/design/mvp/Binary.md
    public struct ComponentParser<Source: ByteStreamSource> {
        @usableFromInline
        var stream: ByteStream<Source>
        @usableFromInline
        let features: WasmFeatureSet

        @usableFromInline
        enum NextParseTarget {
            case header
            case section
        }
        @usableFromInline
        var nextParseTarget: NextParseTarget

        public var offset: Int {
            return stream.currentIndex
        }

        public init(stream: Source, features: WasmFeatureSet = .default) {
            self.stream = ByteStream(stream)
            self.features = features
            self.nextParseTarget = .header
        }

        @usableFromInline
        internal func makeError(_ message: WasmParserError.Message) -> WasmParserError {
            return WasmParserError(message: message, offset: offset)
        }
    }

    extension ComponentParser where Source == StaticByteStreamSource {
        /// Initialize a new parser with the given bytes
        ///
        /// - Parameters:
        ///   - bytes: The bytes of the WebAssembly component binary file to parse
        ///   - features: Enabled WebAssembly features for parsing
        public init(bytes: [UInt8], features: WasmFeatureSet = .default) {
            self.init(stream: StaticByteStreamSource(bytes: bytes), features: features)
        }
    }

    // MARK: - Component Parsing Payload

    /// The parsed output of a component section.
    public enum ComponentParsingPayload {
        /// The component header with version bytes
        case header(version: [UInt8])

        /// A custom section (section 0)
        case customSection(CustomSection)

        /// An embedded core module (section 1)
        case coreModule(ArraySlice<UInt8>)

        /// Core instance definitions (section 2)
        case coreInstanceSection([CoreInstanceDefinition])

        /// Core type definitions (section 3)
        case coreTypeSection([CoreTypeDef])

        /// A nested component (section 4)
        case component(ArraySlice<UInt8>)

        /// Component instance definitions (section 5)
        case instanceSection([ComponentInstanceDefinition])

        /// Alias definitions (section 6)
        case aliasSection([ComponentAlias])

        /// Component type definitions (section 7)
        case typeSection([ComponentTypeDef])

        /// Canonical definitions (section 8)
        case canonSection([CanonicalDefinition])

        /// Start definition (section 9)
        case startSection(ComponentStart)

        /// Import definitions (section 10)
        case importSection([ComponentImportDef])

        /// Export definitions (section 11)
        case exportSection([ComponentExportDef])

        /// Value definitions (section 12)
        case valueSection([ComponentValueDef])
    }

    // MARK: - Core Type Definitions (Parser-specific - depends on WasmParser types)

    /// A core type definition (from binary section 3).
    public enum CoreTypeDef {
        /// A core function type
        case function(FunctionType)
        /// A core module type
        case module(CoreModuleType)
    }

    /// A core module type definition.
    public struct CoreModuleType {
        public var declarations: [CoreModuleDecl]

        public init(declarations: [CoreModuleDecl]) {
            self.declarations = declarations
        }
    }

    /// A declaration within a core module type.
    public enum CoreModuleDecl {
        case `import`(Import)
        case type(CoreTypeDef)
        case alias(ComponentAlias)
        case exportDecl(name: String, descriptor: ImportDescriptor)
    }

    // MARK: - Component Type Definitions (Parser-specific - depends on CoreTypeDef)

    /// A component type definition (from binary section 7).
    public enum ComponentTypeDef {
        /// A defined value type
        case definedValue(ComponentDefValType)
        /// A function type
        case function(ComponentFuncType)
        /// A component type
        case component(ComponentTypeDecl)
        /// An instance type
        case instance(InstanceTypeDecl)
        /// A resource type
        case resource(destructor: UInt32?)
    }

    /// Declarations within a component type.
    public struct ComponentTypeDecl {
        public var declarations: [ComponentOrInstanceDecl]

        public init(declarations: [ComponentOrInstanceDecl]) {
            self.declarations = declarations
        }
    }

    /// Declarations within an instance type.
    public struct InstanceTypeDecl {
        public var declarations: [InstanceDecl]

        public init(declarations: [InstanceDecl]) {
            self.declarations = declarations
        }
    }

    /// A declaration that can appear in a component type.
    public enum ComponentOrInstanceDecl {
        case importDecl(ComponentImportDecl)
        case instanceDecl(InstanceDecl)
    }

    /// A declaration that can appear in an instance type.
    public enum InstanceDecl {
        case coreType(CoreTypeDef)
        case type(ComponentTypeDef)
        case alias(ComponentAlias)
        case exportDecl(ComponentExportDecl)
    }

    // MARK: - Parser Implementation

    extension ComponentParser {
        /// Parse the component magic number and version.
        @usableFromInline
        mutating func parsePreamble() throws(WasmParserError) -> [UInt8] {
            // Magic number: 0x00 0x61 0x73 0x6D (same as core wasm)
            let magic = try stream.consume(count: 4)
            guard magic.elementsEqual(WASM_MAGIC) else {
                throw makeError(.invalidMagicNumber(.init(magic)))
            }

            // Version: 0x0d 0x00 (component model version 13)
            // Layer: 0x01 0x00 (indicates component, not module)
            let version = try stream.consume(count: 4)
            guard version.elementsEqual([0x0d, 0x00, 0x01, 0x00]) else {
                throw makeError(.unknownVersion(Array(version)))
            }

            return Array(version)
        }

        @inlinable
        mutating func parseUnsigned<T: RawUnsignedInteger>(_: T.Type = T.self) throws(WasmParserError) -> T {
            try stream.parseUnsigned(T.self)
        }

        @inlinable
        mutating func parseVector<Content>(
            content parser: (inout ComponentParser) throws(WasmParserError) -> Content
        ) throws(WasmParserError) -> [Content] {
            var contents = [Content]()
            let count: UInt32 = try parseUnsigned()
            for _ in 0..<count {
                try contents.append(parser(&self))
            }
            return contents
        }

        mutating func parseCoreSort() throws(WasmParserError) -> CoreDefSort {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x00: return .func
            case 0x01: return .table
            case 0x02: return .memory
            case 0x03: return .global
            case 0x04: return .tag
            case 0x10: return .type
            case 0x11: return .module
            case 0x12: return .instance
            default:
                throw makeError(.malformedSectionID(byte))
            }
        }

        mutating func parseSort() throws(WasmParserError) -> ComponentDefSort {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x00:
                let coreSort = try parseCoreSort()
                return .core(coreSort)
            case 0x01: return .func
            case 0x02: return .value
            case 0x03: return .type
            case 0x04: return .component
            case 0x05: return .instance
            default:
                throw makeError(.malformedSectionID(byte))
            }
        }

        mutating func parseSortIdx() throws(WasmParserError) -> (sort: ComponentDefSort, index: UInt32) {
            let sort = try parseSort()
            let index: UInt32 = try parseUnsigned()
            return (sort, index)
        }

        mutating func parseCanonicalOptions() throws(WasmParserError) -> [CanonicalOption] {
            try parseVector { p throws(WasmParserError) -> CanonicalOption in
                let byte = try p.stream.consumeAny()
                guard let tag = CanonOptionTag(rawValue: byte) else {
                    throw p.makeError(.unknownCanonOptionTag(byte))
                }
                switch tag {
                case .stringEncodingUtf8: return .utf8
                case .stringEncodingUtf16: return .utf16
                case .stringEncodingLatin1Utf16: return .latin1UTF16
                case .memory:
                    let idx: UInt32 = try p.parseUnsigned()
                    return .memory(memoryIndex: idx)
                case .realloc:
                    let idx: UInt32 = try p.parseUnsigned()
                    return .realloc(funcIndex: idx)
                case .postReturn:
                    let idx: UInt32 = try p.parseUnsigned()
                    return .postReturn(funcIndex: idx)
                case .async: return .async
                case .callback:
                    let idx: UInt32 = try p.parseUnsigned()
                    return .callback(funcIndex: idx)
                }
            }
        }

        /// Parse a `valtype`: an inline primitive, or a type index.
        ///
        /// A type index is an s33, so `64` is `0xC0 0x00`: whether the byte names a primitive
        /// decides which it is, not whether it is below the primitive opcodes.
        mutating func parseValTypeRef() throws(WasmParserError) -> ComponentValType {
            let byte = try stream.peek() ?? 0
            if PrimitiveValTypeOpcode(rawValue: byte) != nil {
                _ = try stream.consumeAny()
                guard case .inlined(let primitive) = try parsePrimValTypeFromOpcode(byte) else {
                    throw makeError(.malformedValueType(byte))
                }
                return primitive
            }
            return .index(try parseTypeIndex())
        }

        /// Parse a type index, encoded as a non-negative s33.
        mutating func parseTypeIndex() throws(WasmParserError) -> ComponentTypeIndex {
            let raw = try stream.parseVarSigned33()
            guard raw >= 0, let index = Int(exactly: raw) else {
                throw makeError(.invalidFunctionType(raw))
            }
            return ComponentTypeIndex(rawValue: index)
        }

        /// Parse a value type (primitive or type index).
        mutating func parseValType() throws(WasmParserError) -> ComponentDefValType {
            .inlined(try parseValTypeRef())
        }

        /// Parse an optional value type: `0x00`, or `0x01` and a `valtype`.
        mutating func parseOptionalValType() throws(WasmParserError) -> ComponentValType? {
            let present = try stream.consumeAny()
            switch present {
            case 0x00: return nil
            case 0x01: return try parseValTypeRef()
            default: throw makeError(.malformedValueType(present))
            }
        }

        /// Parse a defined value type.
        mutating func parseDefValType() throws(WasmParserError) -> ComponentDefValType {
            let byte = try stream.peek() ?? 0

            // Anything that is not an opcode is a type index (an s33).
            if PrimitiveValTypeOpcode(rawValue: byte) == nil, CompositeValTypeOpcode(rawValue: byte) == nil {
                return .inlined(.index(try parseTypeIndex()))
            }

            let opcode = try stream.consumeAny()

            // Primitive types (0x73...0x7f and 0x64 are not in CompositeValTypeOpcode)
            if PrimitiveValTypeOpcode(rawValue: opcode) != nil {
                return try parsePrimValTypeFromOpcode(opcode)
            }

            guard let compositeType = CompositeValTypeOpcode(rawValue: opcode) else {
                throw makeError(.malformedValueType(opcode))
            }
            switch compositeType {
            case .record:
                let fields = try parseVector { p throws(WasmParserError) -> ComponentRecordField in
                    let name = try p.stream.parseName()
                    return ComponentRecordField(name: name, type: try p.parseValTypeRef())
                }
                return .record(fields)

            case .variant:
                let cases = try parseVector { p throws(WasmParserError) -> ComponentCaseField in
                    let name = try p.stream.parseName()
                    let typeIdx = try p.parseOptionalValType()
                    // `Binary.md` requires `0x00` here, as it dropped `refines`, but wasm-tools
                    // still encodes `(refines i)` as `0x01 i`. It has no meaning, so it is read
                    // and ignored.
                    switch try p.stream.consumeAny() {
                    case 0x00: break
                    case 0x01: _ = try p.parseUnsigned(UInt32.self)
                    case let byte: throw p.makeError(.malformedValueType(byte))
                    }
                    return ComponentCaseField(name: name, type: typeIdx)
                }
                return .variant(cases)

            case .list:
                return .list(try parseValTypeRef())

            case .tuple:
                return .tuple(try parseVector { p throws(WasmParserError) -> ComponentValType in try p.parseValTypeRef() })

            case .flags:
                let labels = try parseVector { p throws(WasmParserError) -> String in try p.stream.parseName() }
                return .flags(labels)

            case .enum:
                let labels = try parseVector { p throws(WasmParserError) -> String in try p.stream.parseName() }
                return .enum(labels)

            case .option:
                return .option(try parseValTypeRef())

            case .result:
                let okIdx = try parseOptionalValType()
                let errIdx = try parseOptionalValType()
                return .result(ok: okIdx, error: errIdx)

            case .stream:
                let elemIdx = try parseOptionalValType()
                return .stream(element: elemIdx, end: nil)

            case .future:
                let elemIdx = try parseOptionalValType()
                return .future(elemIdx)

            case .own:
                return .own(try parseResourceTypeIndex())

            case .borrow:
                return .borrow(try parseResourceTypeIndex())

            case .listFixed:
                throw makeError(.malformedValueType(opcode))
            }
        }

        /// Parse the type index of an `own` or `borrow`: a plain `u32`, unlike a `valtype`'s s33.
        mutating func parseResourceTypeIndex() throws(WasmParserError) -> ComponentTypeIndex {
            let index: UInt32 = try parseUnsigned()
            return ComponentTypeIndex(rawValue: Int(index))
        }

        /// Parse a primitive value type from an already-consumed opcode.
        func parsePrimValTypeFromOpcode(_ opcode: UInt8) throws(WasmParserError) -> ComponentDefValType {
            guard let type = PrimitiveValTypeOpcode(rawValue: opcode) else {
                throw makeError(.malformedValueType(opcode))
            }

            switch type {
            case .bool: return .primitive(.bool)
            case .s8: return .primitive(.s8)
            case .u8: return .primitive(.u8)
            case .s16: return .primitive(.s16)
            case .u16: return .primitive(.u16)
            case .s32: return .primitive(.s32)
            case .u32: return .primitive(.u32)
            case .s64: return .primitive(.s64)
            case .u64: return .primitive(.u64)
            case .float32: return .primitive(.float32)
            case .float64: return .primitive(.float64)
            case .char: return .primitive(.char)
            case .string: return .primitive(.string)
            case .errorContext: return .primitive(.errorContext)
            }
        }

        /// Parse an extern descriptor.
        mutating func parseExternDesc() throws(WasmParserError) -> ComponentExternDesc {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x00:
                let moduleMarker = try stream.consumeAny()
                guard moduleMarker == 0x11 else {
                    throw makeError(.malformedSectionID(moduleMarker))
                }
                let idx: UInt32 = try parseUnsigned()
                return .coreModule(typeIndex: idx)
            case 0x01:
                let idx: UInt32 = try parseUnsigned()
                return .function(typeIndex: idx)
            case 0x02:
                let bound = try parseValueBound()
                return .value(bound)
            case 0x03:
                let bound = try parseTypeBound()
                return .type(bound)
            case 0x04:
                let idx: UInt32 = try parseUnsigned()
                return .component(typeIndex: idx)
            case 0x05:
                let idx: UInt32 = try parseUnsigned()
                return .instance(typeIndex: idx)
            default:
                throw makeError(.malformedSectionID(byte))
            }
        }

        /// Parse a value bound, as wasm-tools encodes it: just the value type.
        ///
        /// `Binary.md` has a `0x00` or `0x01` before it, for an `eq` bound or a type. The two
        /// cannot be told apart, as `0x00` and `0x01` are type indices too, and value imports
        /// are not standard yet, so this reads what the tool that writes them writes.
        mutating func parseValueBound() throws(WasmParserError) -> ComponentValueBound {
            .type(try parseValType())
        }

        /// Parse a type bound.
        mutating func parseTypeBound() throws(WasmParserError) -> ComponentTypeBound {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x00:
                let idx: UInt32 = try parseUnsigned()
                return .eq(typeIndex: idx)
            case 0x01:
                return .subResource
            default:
                throw makeError(.malformedSectionID(byte))
            }
        }

        /// Parse an import/export name with optional version suffix.
        mutating func parseImportExportName() throws(WasmParserError) -> String {
            let prefix = try stream.consumeAny()
            let len: UInt32 = try parseUnsigned()
            let nameBytes = try stream.consume(count: Int(len))

            var name = ""
            var iterator = nameBytes.makeIterator()
            var decoder = UTF8()
            loop: while true {
                switch decoder.decode(&iterator) {
                case .scalarValue(let scalar): name.append(Character(scalar))
                case .emptyInput: break loop
                case .error: throw makeError(.invalidUTF8(Array(nameBytes)))
                }
            }

            // With `0x01`, `Binary.md` has a version suffix follow, which it only allows after a
            // versioned interface name. Before that, `0x01` meant the same as `0x00`, which
            // wasm-tools still accepts, so for a name without a version there is no suffix.
            if prefix == 0x01, name.contains("@") {
                let suffixLen: UInt32 = try parseUnsigned()
                // TODO: Version suffix skipped in `parseImportExportName` as not implemented yet
                _ = try stream.consume(count: Int(suffixLen))  // Skip version suffix for now
            }

            return name
        }
    }

    // MARK: - Section Parsers

    extension ComponentParser {
        /// Parse a custom section.
        mutating func parseCustomSection(size: UInt32) throws(WasmParserError) -> CustomSection {
            let preNameIndex = stream.currentIndex
            let name = try stream.parseName()
            let nameSize = stream.currentIndex - preNameIndex
            let contentSize = Int(size) - nameSize

            guard contentSize >= 0 else {
                throw makeError(.invalidSectionSize(size))
            }

            let bytes = try stream.consume(count: contentSize)
            return CustomSection(name: name, bytes: bytes)
        }

        /// Parse core instance section (section 2).
        mutating func parseCoreInstanceSection() throws(WasmParserError) -> [CoreInstanceDefinition] {
            try parseVector { p throws(WasmParserError) -> CoreInstanceDefinition in
                let kind = try p.stream.consumeAny()
                switch kind {
                case 0x00:
                    let moduleIdx: UInt32 = try p.parseUnsigned()
                    let args = try p.parseVector { q throws(WasmParserError) -> CoreInstantiateArg in
                        let name = try q.stream.parseName()
                        let marker = try q.stream.consumeAny()
                        guard marker == 0x12 else {
                            throw q.makeError(.malformedSectionID(marker))
                        }
                        let instanceIdx: UInt32 = try q.parseUnsigned()
                        return CoreInstantiateArg(name: name, instanceIndex: instanceIdx)
                    }
                    return .instantiate(moduleIndex: moduleIdx, args: args)
                case 0x01:
                    let exports = try p.parseVector { q throws(WasmParserError) -> CoreInlineExport in
                        let name = try q.stream.parseName()
                        let sort = try q.parseCoreSort()
                        let idx: UInt32 = try q.parseUnsigned()
                        return CoreInlineExport(name: name, sort: sort, index: idx)
                    }
                    return .exports(exports)
                default:
                    throw p.makeError(.malformedSectionID(kind))
                }
            }
        }

        /// Parse component instance section (section 5).
        mutating func parseInstanceSection() throws(WasmParserError) -> [ComponentInstanceDefinition] {
            try parseVector { p throws(WasmParserError) -> ComponentInstanceDefinition in
                let kind = try p.stream.consumeAny()
                switch kind {
                case 0x00:
                    let componentIdx: UInt32 = try p.parseUnsigned()
                    let args = try p.parseVector { q throws(WasmParserError) -> ComponentInstantiateArg in
                        let name = try q.stream.parseName()
                        let (sort, idx) = try q.parseSortIdx()
                        return ComponentInstantiateArg(name: name, sort: sort, index: idx)
                    }
                    return .instantiate(componentIndex: componentIdx, args: args)
                case 0x01:
                    let exports = try p.parseVector { q throws(WasmParserError) -> ComponentInlineExport in
                        let name = try q.parseImportExportName()
                        let (sort, idx) = try q.parseSortIdx()
                        return ComponentInlineExport(name: name, sort: sort, index: idx)
                    }
                    return .exports(exports)
                default:
                    throw p.makeError(.malformedSectionID(kind))
                }
            }
        }

        /// Parse alias section (section 6).
        mutating func parseAliasSection() throws(WasmParserError) -> [ComponentAlias] {
            try parseVector { p throws(WasmParserError) -> ComponentAlias in
                let sort = try p.parseSort()
                let targetKind = try p.stream.consumeAny()
                let target: ComponentAliasTarget
                switch targetKind {
                case 0x00:
                    let instanceIdx: UInt32 = try p.parseUnsigned()
                    let name = try p.stream.parseName()
                    target = .export(instanceIndex: instanceIdx, name: name)
                case 0x01:
                    let instanceIdx: UInt32 = try p.parseUnsigned()
                    let name = try p.stream.parseName()
                    target = .coreExport(instanceIndex: instanceIdx, name: name)
                case 0x02:
                    let count: UInt32 = try p.parseUnsigned()
                    let idx: UInt32 = try p.parseUnsigned()
                    target = .outer(count: count, index: idx)
                default:
                    throw p.makeError(.malformedSectionID(targetKind))
                }
                return ComponentAlias(sort: sort, target: target)
            }
        }

        /// Parse type section (section 7).
        mutating func parseTypeSection() throws(WasmParserError) -> [ComponentTypeDef] {
            try parseVector { p throws(WasmParserError) -> ComponentTypeDef in
                try p.parseTypeDef()
            }
        }

        /// Parse a single type definition.
        mutating func parseTypeDef() throws(WasmParserError) -> ComponentTypeDef {
            let byte = try stream.peek() ?? 0

            // Check if it's a defined value type (primitive or composite). A resource type's
            // `0x3f` is below the other type opcodes, so it is told apart first.
            if byte != 0x3f && (byte >= 0x64 || byte < 0x40) {
                let valType = try parseDefValType()
                return .definedValue(valType)
            }

            let opcode = try stream.consumeAny()
            switch opcode {
            case 0x40, 0x43:  // functype, async functype
                let params = try parseVector { p throws(WasmParserError) -> ComponentFuncType.Param in
                    let name = try p.stream.parseName()
                    let valType = try p.parseValType()
                    return ComponentFuncType.Param(name: name, type: valType)
                }
                let resultKind = try stream.consumeAny()
                let result: ComponentDefValType?
                if resultKind == 0x00 {
                    result = try parseValType()
                } else {
                    // 0x01 0x00 means no result
                    _ = try stream.consumeAny()
                    result = nil
                }
                return .function(ComponentFuncType(params: params, result: result, isAsync: opcode == 0x43))

            case 0x41:  // componenttype
                let decls = try parseVector { p throws(WasmParserError) -> ComponentOrInstanceDecl in
                    try p.parseComponentOrInstanceDecl(isComponent: true)
                }
                return .component(ComponentTypeDecl(declarations: decls))

            case 0x42:  // instancetype
                let decls = try parseVector { p throws(WasmParserError) -> InstanceDecl in try p.parseInstanceDeclOnly() }
                return .instance(InstanceTypeDecl(declarations: decls))

            case 0x3f:  // resourcetype: `0x3f 0x7f f?:<core:funcidx>?`, the 0x7f being `rep i32`
                let rep = try stream.consumeAny()
                guard rep == 0x7f else {
                    throw makeError(.malformedValueType(rep))
                }
                let dtor: UInt32?
                switch try stream.consumeAny() {
                case 0x00: dtor = nil
                case 0x01: dtor = try parseUnsigned()
                case let marker: throw makeError(.malformedValueType(marker))
                }
                return .resource(destructor: dtor)

            default:
                throw makeError(.malformedSectionID(opcode))
            }
        }

        /// Parse component or instance declaration.
        mutating func parseComponentOrInstanceDecl(isComponent: Bool) throws(WasmParserError) -> ComponentOrInstanceDecl {
            let kind = try stream.consumeAny()
            switch kind {
            case 0x03 where isComponent:
                let name = try parseImportExportName()
                let externDesc = try parseExternDesc()
                return .importDecl(ComponentImportDecl(name: name, externDesc: externDesc))
            default:
                // Parse as instance decl
                return try .instanceDecl(parseInstanceDecl(fromKind: kind))
            }
        }

        /// Parse instance declaration only.
        mutating func parseInstanceDeclOnly() throws(WasmParserError) -> InstanceDecl {
            let kind = try stream.consumeAny()
            return try parseInstanceDecl(fromKind: kind)
        }

        /// Parse instance declaration from kind byte.
        mutating func parseInstanceDecl(fromKind kind: UInt8) throws(WasmParserError) -> InstanceDecl {
            switch kind {
            case 0x00:
                // core type
                let coreType = try parseCoreTypeDef()
                return .coreType(coreType)
            case 0x01:
                // type
                let typeDef = try parseTypeDef()
                return .type(typeDef)
            case 0x02:
                // alias
                let alias = try parseSingleAlias()
                return .alias(alias)
            case 0x04:
                // export decl
                let name = try parseImportExportName()
                let externDesc = try parseExternDesc()
                return .exportDecl(ComponentExportDecl(name: name, externDesc: externDesc))
            default:
                throw makeError(.malformedSectionID(kind))
            }
        }

        /// Parse a single alias (not in a vector).
        mutating func parseSingleAlias() throws(WasmParserError) -> ComponentAlias {
            let sort = try parseSort()
            let targetKind = try stream.consumeAny()
            let target: ComponentAliasTarget
            switch targetKind {
            case 0x00:
                let instanceIdx: UInt32 = try parseUnsigned()
                let name = try stream.parseName()
                target = .export(instanceIndex: instanceIdx, name: name)
            case 0x01:
                let instanceIdx: UInt32 = try parseUnsigned()
                let name = try stream.parseName()
                target = .coreExport(instanceIndex: instanceIdx, name: name)
            case 0x02:
                let count: UInt32 = try parseUnsigned()
                let idx: UInt32 = try parseUnsigned()
                target = .outer(count: count, index: idx)
            default:
                throw makeError(.malformedSectionID(targetKind))
            }
            return ComponentAlias(sort: sort, target: target)
        }

        /// Parse a core type definition.
        mutating func parseCoreTypeDef() throws(WasmParserError) -> CoreTypeDef {
            let byte = try stream.peek() ?? 0
            if byte == 0x50 {
                _ = try stream.consumeAny()
                // Module type
                let decls = try parseVector { p throws(WasmParserError) -> CoreModuleDecl in try p.parseCoreModuleDecl() }
                return .module(CoreModuleType(declarations: decls))
            } else if byte == 0x60 {
                // Function type
                _ = try stream.consumeAny()
                let params = try parseVector { p throws(WasmParserError) -> ValueType in try p.parseCoreValueType() }
                let results = try parseVector { p throws(WasmParserError) -> ValueType in try p.parseCoreValueType() }
                return .function(FunctionType(parameters: params, results: results))
            } else {
                throw makeError(.malformedSectionID(byte))
            }
        }

        /// Parse core value type.
        mutating func parseCoreValueType() throws(WasmParserError) -> ValueType {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x7F: return .i32
            case 0x7E: return .i64
            case 0x7D: return .f32
            case 0x7C: return .f64
            case 0x7B: return .v128
            default:
                throw makeError(.malformedValueType(byte))
            }
        }

        /// Parse core module declaration.
        mutating func parseCoreModuleDecl() throws(WasmParserError) -> CoreModuleDecl {
            let kind = try stream.consumeAny()
            switch kind {
            case 0x00:
                // import
                let module = try stream.parseName()
                let name = try stream.parseName()
                let desc = try parseCoreImportDesc()
                return .import(Import(module: module, name: name, descriptor: desc))
            case 0x01:
                // type
                let typeDef = try parseCoreTypeDef()
                return .type(typeDef)
            case 0x02:
                // alias
                let sort = try parseCoreSort()
                _ = try stream.consumeAny()  // 0x01 for outer
                let count: UInt32 = try parseUnsigned()
                let idx: UInt32 = try parseUnsigned()
                return .alias(ComponentAlias(sort: .core(sort), target: .outer(count: count, index: idx)))
            case 0x03:
                // export decl
                let name = try stream.parseName()
                let desc = try parseCoreImportDesc()
                return .exportDecl(name: name, descriptor: desc)
            default:
                throw makeError(.malformedSectionID(kind))
            }
        }

        /// Parse core import descriptor.
        mutating func parseCoreImportDesc() throws(WasmParserError) -> ImportDescriptor {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x00:
                let idx: UInt32 = try parseUnsigned()
                return .function(idx)
            case 0x01:
                let elemType = try parseReferenceType()
                let limits = try parseLimits()
                return .table(TableType(elementType: elemType, limits: limits))
            case 0x02:
                let limits = try parseLimits()
                return .memory(limits)
            case 0x03:
                let valType = try parseCoreValueType()
                let mutability = try parseMutability()
                return .global(GlobalType(mutability: mutability, valueType: valType))
            default:
                throw makeError(.malformedSectionID(byte))
            }
        }

        /// Parse reference type.
        mutating func parseReferenceType() throws(WasmParserError) -> ReferenceType {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x69: return .exnRef
            case 0x70: return .funcRef
            case 0x6F: return .externRef
            default:
                throw makeError(.malformedValueType(byte))
            }
        }

        /// Parse limits.
        mutating func parseLimits() throws(WasmParserError) -> Limits {
            let flags = try stream.consumeAny()
            let hasMax = (flags & 0x01) != 0
            let min: UInt64 = try UInt64(parseUnsigned(UInt32.self))
            let max: UInt64? = hasMax ? try UInt64(parseUnsigned(UInt32.self)) : nil
            return Limits(min: min, max: max, isMemory64: false, shared: false)
        }

        /// Parse mutability.
        mutating func parseMutability() throws(WasmParserError) -> Mutability {
            let byte = try stream.consumeAny()
            switch byte {
            case 0x00: return .constant
            case 0x01: return .variable
            default:
                throw makeError(.malformedMutability(byte))
            }
        }

        /// Parse canon section (section 8).
        mutating func parseCanonSection() throws(WasmParserError) -> [CanonicalDefinition] {
            try parseVector { p throws(WasmParserError) -> CanonicalDefinition in
                let kind = try p.stream.consumeAny()
                switch kind {
                case 0x00:
                    let sortMarker = try p.stream.consumeAny()
                    guard sortMarker == 0x00 else {
                        throw p.makeError(.malformedSectionID(sortMarker))
                    }
                    let funcIdx: UInt32 = try p.parseUnsigned()
                    let opts = try p.parseCanonicalOptions()
                    let typeIdx: UInt32 = try p.parseUnsigned()
                    return .lift(coreFuncIndex: funcIdx, options: opts, typeIndex: typeIdx)

                case 0x01:
                    let sortMarker = try p.stream.consumeAny()
                    guard sortMarker == 0x00 else {
                        throw p.makeError(.malformedSectionID(sortMarker))
                    }
                    let funcIdx: UInt32 = try p.parseUnsigned()
                    let opts = try p.parseCanonicalOptions()
                    return .lower(funcIndex: funcIdx, options: opts)

                case 0x02:
                    let typeIdx: UInt32 = try p.parseUnsigned()
                    return .resourceNew(typeIndex: typeIdx)

                case 0x03:
                    let typeIdx: UInt32 = try p.parseUnsigned()
                    return .resourceDrop(typeIndex: typeIdx)

                case 0x04:
                    let typeIdx: UInt32 = try p.parseUnsigned()
                    return .resourceRep(typeIndex: typeIdx)

                default:
                    return try p.parseAsyncBuiltin(kind)
                }
            }
        }

        /// A `0x00` or `0x01` flag, such as `async?` or `cancel?`.
        mutating func parseFlag() throws(WasmParserError) -> Bool {
            switch try stream.consumeAny() {
            case 0x00: return false
            case 0x01: return true
            case let byte: throw makeError(.malformedValueType(byte))
            }
        }

        /// The canon built-ins of Component Model async and threads, after their opcode.
        mutating func parseAsyncBuiltin(_ kind: UInt8) throws(WasmParserError) -> CanonicalDefinition {
            guard let opcode = CanonOpcode(rawValue: kind) else {
                throw makeError(.malformedSectionID(kind))
            }
            switch opcode {
            case .lift, .lower, .resourceNew, .resourceDrop, .resourceRep:
                throw makeError(.malformedSectionID(kind))
            case .backpressureSet: return .backpressureSet
            case .backpressureInc: return .backpressureInc
            case .backpressureDec: return .backpressureDec
            case .taskReturn:
                // `resultlist`: `0x00 t` for one result, `0x01 0x00` for none.
                let result: ComponentDefValType?
                switch try stream.consumeAny() {
                case 0x00: result = try parseValType()
                case 0x01:
                    guard try stream.consumeAny() == 0x00 else { throw makeError(.malformedSectionID(kind)) }
                    result = nil
                case let byte: throw makeError(.malformedValueType(byte))
                }
                return .taskReturn(result: result, options: try parseCanonicalOptions())
            case .taskCancel: return .taskCancel
            case .contextGetI32, .contextSetI32:
                // Only `i32` contexts exist.
                let type = try stream.consumeAny()
                guard type == 0x7f else { throw makeError(.malformedValueType(type)) }
                let index: UInt32 = try parseUnsigned()
                return opcode == .contextGetI32 ? .contextGet(index: index) : .contextSet(index: index)
            case .threadYield: return .threadYield(cancellable: try parseFlag())
            case .subtaskCancel: return .subtaskCancel(isAsync: try parseFlag())
            case .subtaskDrop: return .subtaskDrop
            case .streamNew: return .streamNew(typeIndex: try parseUnsigned())
            case .streamRead: return .streamRead(typeIndex: try parseUnsigned(), options: try parseCanonicalOptions())
            case .streamWrite: return .streamWrite(typeIndex: try parseUnsigned(), options: try parseCanonicalOptions())
            case .streamCancelRead: return .streamCancelRead(typeIndex: try parseUnsigned(), isAsync: try parseFlag())
            case .streamCancelWrite: return .streamCancelWrite(typeIndex: try parseUnsigned(), isAsync: try parseFlag())
            case .streamDropReadable: return .streamDropReadable(typeIndex: try parseUnsigned())
            case .streamDropWritable: return .streamDropWritable(typeIndex: try parseUnsigned())
            case .futureNew: return .futureNew(typeIndex: try parseUnsigned())
            case .futureRead: return .futureRead(typeIndex: try parseUnsigned(), options: try parseCanonicalOptions())
            case .futureWrite: return .futureWrite(typeIndex: try parseUnsigned(), options: try parseCanonicalOptions())
            case .futureCancelRead: return .futureCancelRead(typeIndex: try parseUnsigned(), isAsync: try parseFlag())
            case .futureCancelWrite: return .futureCancelWrite(typeIndex: try parseUnsigned(), isAsync: try parseFlag())
            case .futureDropReadable: return .futureDropReadable(typeIndex: try parseUnsigned())
            case .futureDropWritable: return .futureDropWritable(typeIndex: try parseUnsigned())
            case .errorContextNew: return .errorContextNew(options: try parseCanonicalOptions())
            case .errorContextDebugMessage: return .errorContextDebugMessage(options: try parseCanonicalOptions())
            case .errorContextDrop: return .errorContextDrop
            case .waitableSetNew: return .waitableSetNew
            case .waitableSetWait:
                return .waitableSetWait(cancellable: try parseFlag(), memoryIndex: try parseUnsigned())
            case .waitableSetPoll:
                return .waitableSetPoll(cancellable: try parseFlag(), memoryIndex: try parseUnsigned())
            case .waitableSetDrop: return .waitableSetDrop
            case .waitableJoin: return .waitableJoin
            case .threadIndex: return .threadIndex
            case .threadNewIndirect:
                return .threadNewIndirect(typeIndex: try parseUnsigned(), tableIndex: try parseUnsigned())
            case .threadSwitchTo: return .threadSwitchTo(cancellable: try parseFlag())
            case .threadSuspend: return .threadSuspend(cancellable: try parseFlag())
            case .threadResumeLater: return .threadResumeLater
            case .threadYieldTo: return .threadYieldTo(cancellable: try parseFlag())
            default:
                throw makeError(.malformedSectionID(kind))
            }
        }

        /// Parse start section (section 9).
        mutating func parseStartSection() throws(WasmParserError) -> ComponentStart {
            let funcIdx: UInt32 = try parseUnsigned()
            let args: [UInt32] = try parseVector { p throws(WasmParserError) -> UInt32 in try p.parseUnsigned() }
            let resultCount: UInt32 = try parseUnsigned()
            return ComponentStart(funcIndex: funcIdx, args: args, resultCount: resultCount)
        }

        /// Parse import section (section 10).
        mutating func parseImportSection() throws(WasmParserError) -> [ComponentImportDef] {
            try parseVector { p throws(WasmParserError) -> ComponentImportDef in
                let name = try p.parseImportExportName()
                let externDesc = try p.parseExternDesc()
                return ComponentImportDef(name: name, externDesc: externDesc)
            }
        }

        /// Parse export section (section 11).
        mutating func parseExportSection() throws(WasmParserError) -> [ComponentExportDef] {
            try parseVector { p throws(WasmParserError) -> ComponentExportDef in
                let name = try p.parseImportExportName()
                let (sort, idx) = try p.parseSortIdx()
                // Parse optional extern desc
                // 0x00 = no extern desc present
                // 0x01-0x05 = extern desc type prefix
                // `externdesc?`: 0x00 for none, or 0x01 and the type ascription.
                let marker = try p.stream.consumeAny()
                let externDesc: ComponentExternDesc?
                switch marker {
                case 0x00: externDesc = nil
                case 0x01: externDesc = try p.parseExternDesc()
                default: throw p.makeError(.malformedValueType(marker))
                }
                return ComponentExportDef(name: name, sort: sort, index: idx, externDesc: externDesc)
            }
        }

        /// Parse value section (section 12).
        mutating func parseValueSection() throws(WasmParserError) -> [ComponentValueDef] {
            try parseVector { p throws(WasmParserError) -> ComponentValueDef in
                let valType = try p.parseValType()
                let len: UInt32 = try p.parseUnsigned()
                let valueBytes = try p.stream.consume(count: Int(len))
                return ComponentValueDef(type: valType, value: Array(valueBytes))
            }
        }
    }

    // MARK: - Main Parse Loop

    extension ComponentParser {
        /// Attempts to parse a chunk of the component binary stream.
        ///
        /// - Returns: A `ComponentParsingPayload` if parsing was successful, otherwise `nil`.
        public mutating func parseNext() throws(WasmParserError) -> ComponentParsingPayload? {
            switch nextParseTarget {
            case .header:
                let version = try parsePreamble()
                self.nextParseTarget = .section
                return .header(version: version)

            case .section:
                guard try !stream.hasReachedEnd() else {
                    return nil
                }

                let sectionRawID = try stream.consumeAny()
                let sectionSize: UInt32 = try parseUnsigned()
                let sectionStart = stream.currentIndex

                let payload: ComponentParsingPayload

                guard let sectionID = ComponentSectionID(rawValue: sectionRawID) else {
                    throw makeError(.malformedSectionID(sectionRawID))
                }

                switch sectionID {
                case .custom:
                    payload = .customSection(try parseCustomSection(size: sectionSize))

                case .coreModule:
                    let moduleBytes = try stream.consume(count: Int(sectionSize))
                    payload = .coreModule(moduleBytes)

                case .coreInstance:
                    payload = .coreInstanceSection(try parseCoreInstanceSection())

                case .coreType:
                    let coreTypes = try parseVector { p throws(WasmParserError) -> CoreTypeDef in try p.parseCoreTypeDef() }
                    payload = .coreTypeSection(coreTypes)

                case .component:
                    let componentBytes = try stream.consume(count: Int(sectionSize))
                    payload = .component(componentBytes)

                case .instance:
                    payload = .instanceSection(try parseInstanceSection())

                case .alias:
                    payload = .aliasSection(try parseAliasSection())

                case .type:
                    payload = .typeSection(try parseTypeSection())

                case .canon:
                    payload = .canonSection(try parseCanonSection())

                case .start:
                    payload = .startSection(try parseStartSection())

                case .import:
                    payload = .importSection(try parseImportSection())

                case .export:
                    payload = .exportSection(try parseExportSection())

                case .value:
                    payload = .valueSection(try parseValueSection())
                }

                let expectedSectionEnd = sectionStart + Int(sectionSize)
                guard expectedSectionEnd == stream.currentIndex else {
                    throw makeError(.sectionSizeMismatch(sectionID: sectionRawID, expected: expectedSectionEnd, actual: offset))
                }

                return payload
            }
        }
    }
#endif
