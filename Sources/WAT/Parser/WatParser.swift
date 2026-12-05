import WasmParser
import WasmTypes

struct WatParser {
    var parser: Parser

    init(parser: Parser) {
        self.parser = parser
    }

    struct ModuleField {
        let location: Location
        let kind: ModuleFieldKind
    }

    struct ImportNames {
        let module: String
        let name: String
    }

    enum FunctionKind {
        case definition(locals: [LocalDecl], body: Lexer)
        case imported(ImportNames)
    }

    enum GlobalKind {
        case definition(expr: Lexer)
        case imported(ImportNames)
    }

    enum TagKind {
        case definition
        case imported(ImportNames)
    }

    enum ExternalKind {
        case function
        case table
        case memory
        case global
        case tag
    }

    struct UnresolvedType<T> {
        typealias IndexResolver = (Parser.IndexOrId) throws(WatParserError) -> Int

        private let make: (IndexResolver) throws(WatParserError) -> T

        init(make: @escaping (IndexResolver) throws(WatParserError) -> T) {
            self.make = make
        }

        init(_ value: T) {
            self.make = { _ in value }
        }

        func project<U>(_ keyPath: KeyPath<T, U>) -> UnresolvedType<U> {
            return UnresolvedType<U> { (resolveIndex: IndexResolver) throws(WatParserError) in
                try self.make(resolveIndex)[keyPath: keyPath]
            }
        }

        func map<U>(_ transform: @escaping (T) -> U) -> UnresolvedType<U> {
            return UnresolvedType<U> { (resolveIndex: IndexResolver) throws(WatParserError) in
                try transform(self.make(resolveIndex))
            }
        }

        func resolve(_ typeMap: TypesMap) throws(WatParserError) -> T {
            return try make(typeMap.nameMapping.resolveIndex)
        }

        func resolve(_ resolver: some NameToIndexResolver) throws(WatParserError) -> T {
            return try make(resolver.resolveIndex)
        }

        func resolve(_ resolveIndex: IndexResolver) throws(WatParserError) -> T {
            return try make(resolveIndex)
        }
    }

    struct FunctionType {
        let signature: WasmTypes.FunctionType
        /// Names of the parameters. The number of names must match the number of parameters in `type`.
        let parameterNames: [Name?]
        /// The `(@name "...")` of each parameter, or empty if none has one.
        var parameterNameAnnotations: [String?] = []
    }

    /// A type definition with its names resolved.
    struct ResolvedSubType {
        let isFinal: Bool
        let supertypes: [UInt32]
        let body: CompositeType
        /// Names of the parameters when `body` is a function type, otherwise empty.
        let parameterNames: [Name?]
        var fieldNames: [String: Int] = [:]
        /// The `(@name "...")` of each field that has one, by field index.
        var fieldNameAnnotations: [Int: String] = [:]
        /// The custom descriptors proposal's `(descriptor $t)` and `(describes $t)`.
        var descriptor: UInt32? = nil
        var describes: UInt32? = nil
    }

    struct ResolvedComposite {
        let composite: CompositeType
        let parameterNames: [Name?]
        var fieldNames: [String: Int] = [:]
        var fieldNameAnnotations: [Int: String] = [:]
    }

    /// Represents a type use in a function signature.
    /// Note that a type use can have both an index and an inline type at the same time.
    /// In that case, we need to use the information to validate their consistency later.
    struct TypeUse {
        /// The index of the type in the type section specified by `(type ...)`.
        let index: Parser.IndexOrId?
        /// The inline type specified by `(param ...) (result ...)`.
        let inline: UnresolvedType<FunctionType>?
        /// The source location of the type use.
        let location: Location
    }

    struct LocalDecl: NamedFieldDecl {
        var id: Name?
        var nameAnnotation: String? = nil
        var type: UnresolvedType<ValueType>

        func resolve(_ typeMap: TypesNameMapping) throws(WatParserError) -> ResolvedLocalDecl {
            try ResolvedLocalDecl(id: id, type: type.resolve(typeMap))
        }
    }
    struct ResolvedLocalDecl: NamedFieldDecl {
        var id: Name?
        var type: ValueType
    }

    struct FunctionDecl: NamedFieldDecl, ImportableModuleFieldDecl {
        var id: Name?
        /// The name from `(@name "...")`, which the name section prefers over `id`.
        var nameAnnotation: String?
        var exports: [String]
        var typeUse: TypeUse
        var kind: FunctionKind
        /// Whether an imported function is of exactly its type, `(exact typeuse)`, from the custom
        /// descriptors proposal.
        var isExact = false

        var importNames: WatParser.ImportNames? {
            switch kind {
            case .definition: return nil
            case .imported(let importNames): return importNames
            }
        }

        /// Parse the function and call corresponding visit methods of the given visitor
        /// This method may modify TypesMap of the given WATModule
        ///
        /// - Returns: Tuple of (type index, collected label names for name section, branch hints
        ///   as the offset of the instruction in the visitor's output and the hint, the number of
        ///   labels the body opens)
        func parse<V: InstructionVisitor>(
            visitor: inout V,
            wat: inout Wat,
            features: WasmFeatureSet
        ) throws(WatParserError) -> (typeIndex: Int, labelNames: [(Int, String)], branchHints: [(offset: Int, hint: UInt8)], labelCount: Int)
        where V.VisitorError == WatParserError {
            guard case .definition(let locals, let body) = kind else {
                fatalError("Imported functions cannot be parsed")
            }
            let (type, typeIndex) = try wat.types.resolve(use: typeUse)
            var parser = try ExpressionParser<V>(
                type: type, locals: locals, lexer: body,
                features: features, typeMap: wat.types.nameMapping
            )
            try parser.parse(visitor: &visitor, wat: &wat)
            // Check if the parser has reached the end of the function body
            guard try parser.parser.isEndOfParen() else {
                throw WatParserError("unexpected token", location: parser.parser.lexer.location())
            }
            return (typeIndex, parser.collectedLabelNames, parser.branchHintLog.entries, parser.labelCount)
        }
    }

    struct SubTypeDecl: NamedFieldDecl {
        let id: Name?
        var nameAnnotation: String? = nil
        let sub: UnresolvedType<ResolvedSubType>
    }

    struct TableDecl: NamedFieldDecl, ImportableModuleFieldDecl {
        var id: Name?
        var nameAnnotation: String? = nil
        var exports: [String]
        var type: UnresolvedType<TableType>
        var importNames: ImportNames?
        var inlineElement: ElementDecl?
        /// The constant expression giving every element its initial value, if any.
        var initializer: Lexer?
    }

    struct ElementDecl: NamedFieldDecl {
        enum Offset {
            case expression(Lexer)
            case singleInstruction(Lexer)
            case synthesized(Int)
        }
        enum Mode {
            case active(table: Parser.IndexOrId?, offset: Offset)
            case declarative
            case passive
            case inline
        }

        enum Indices {
            case functionList(Lexer)
            case elementExprList(Lexer)
        }

        var id: Name?
        var nameAnnotation: String? = nil
        var mode: Mode
        var type: UnresolvedType<ReferenceType>
        var indices: Indices
        /// Whether the segment was written as `func` followed by function
        /// indices (or its abbreviation), whose type depends on the features:
        /// `(ref func)` with typed function references, `funcref` without.
        var isFunctionIndexList = false
    }

    struct ExportDecl {
        var name: String
        var id: Parser.IndexOrId
        var kind: ExternalKind
    }

    struct GlobalDecl: NamedFieldDecl, ImportableModuleFieldDecl {
        var id: Name?
        var nameAnnotation: String? = nil
        var exports: [String]
        var type: UnresolvedType<GlobalType>
        var kind: GlobalKind

        var importNames: WatParser.ImportNames? {
            switch kind {
            case .definition: return nil
            case .imported(let importNames): return importNames
            }
        }
    }

    struct TagDecl: NamedFieldDecl, ImportableModuleFieldDecl {
        var id: Name?
        /// The name from `(@name "...")`, which the name section prefers over `id`.
        var nameAnnotation: String?
        var exports: [String]
        var typeUse: TypeUse
        var kind: TagKind

        var importNames: WatParser.ImportNames? {
            switch kind {
            case .definition: return nil
            case .imported(let importNames): return importNames
            }
        }
    }

    struct MemoryDecl: NamedFieldDecl, ImportableModuleFieldDecl {
        var id: Name?
        var nameAnnotation: String? = nil
        var exports: [String]
        var type: MemoryType
        var importNames: ImportNames?
        var inlineData: DataSegmentDecl?
    }

    struct DataSegmentDecl: NamedFieldDecl {
        var id: Name?
        var nameAnnotation: String? = nil
        var memory: Parser.IndexOrId?
        enum Offset {
            case source(Lexer)
            case synthesized(Int)
        }
        var offset: Offset?
        var data: [UInt8]
    }

    enum ModuleFieldKind {
        /// A `(type ...)` field has one member; a `(rec ...)` field has any number.
        case type([SubTypeDecl], isRec: Bool)
        case function(FunctionDecl)
        case table(TableDecl)
        case memory(MemoryDecl)
        case global(GlobalDecl)
        case tag(TagDecl)
        case export(ExportDecl)
        case start(id: Parser.IndexOrId)
        case element(ElementDecl)
        case data(DataSegmentDecl)
        case custom(CustomSectionDecl)
        /// A compact import group: the imports it stands for, and the type use of a description
        /// shared by no import, which still defines a function type.
        indirect case importGroup([ModuleFieldKind], typeUse: TypeUse?)
    }

    mutating func next() throws(WatParserError) -> ModuleField? {
        // If we have reached the end of the (module ...) block, return nil
        guard try !parser.isEndOfParen() else { return nil }

        let customLocation = parser.lexer.location()
        if let custom = try parser.takeCustomAnnotation() {
            return ModuleField(location: customLocation, kind: .custom(custom))
        }

        try parser.expect(.leftParen)
        let location = parser.lexer.location()
        let keyword = try parser.expectKeyword()

        let kind: ModuleFieldKind
        switch keyword {
        case "type":
            let id = try parser.takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("type")
            var decl = try subTypeDecl(id: id)
            decl.nameAnnotation = nameAnnotation
            kind = .type([decl], isRec: false)
            try parser.expect(.rightParen)
        case "rec":
            var decls: [SubTypeDecl] = []
            while try parser.takeParenBlockStart("type") {
                let id = try parser.takeId()
                let nameAnnotation = try parser.takeBindingNameAnnotation("type")
                var decl = try subTypeDecl(id: id)
                decl.nameAnnotation = nameAnnotation
                decls.append(decl)
                try parser.expect(.rightParen)
            }
            kind = .type(decls, isRec: true)
            try parser.expect(.rightParen)
        case "import":
            let module = try parser.expectString()
            if let name = try parser.takeString() {
                kind = try importDescription(ImportNames(module: module, name: name), allowsId: true)
            } else {
                kind = try compactImports(module: module)
            }
            try parser.expect(.rightParen)  // closing paren for import
        case "func":
            let id = try parser.takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("function")
            let exports = try inlineExports()
            let importNames = try inlineImport()
            var isExact = false
            if importNames != nil {
                isExact = try parser.takeParenBlockStart("exact")
            }
            let typeUse = try typeUse(mayHaveName: true)
            if isExact {
                try parser.expect(.rightParen)
            }
            let functionKind: FunctionKind
            if let importNames = importNames {
                functionKind = .imported(importNames)
            } else {
                let locals = try self.locals()
                functionKind = .definition(locals: locals, body: parser.lexer)
            }
            kind = .function(
                FunctionDecl(id: id, nameAnnotation: nameAnnotation, exports: exports, typeUse: typeUse, kind: functionKind, isExact: isExact))
            try parser.skipParenBlock()
        case "table":
            let id = try parser.takeId()
            let tableNameAnnotation = try parser.takeBindingNameAnnotation("table")
            let exports = try inlineExports()
            let importNames = try inlineImport()
            let type: UnresolvedType<TableType>
            var inlineElement: ElementDecl?
            var initializer: Lexer?
            let isMemory64 = try expectAddressSpaceType()

            // elemexpr ::= '(' 'item' expr ')' | '(' instr ')'
            func parseExprList() throws(WatParserError) -> (UInt64, ElementDecl.Indices) {
                var numberOfItems: UInt64 = 0
                let indices: ElementDecl.Indices = .elementExprList(parser.lexer)
                while try parser.take(.leftParen) {
                    numberOfItems += 1
                    try parser.skipParenBlock()
                }
                return (numberOfItems, indices)
            }

            if let refType = try takeRefType() {
                guard try parser.takeParenBlockStart("elem") else {
                    throw WatParserError("expected elem", location: parser.lexer.location())
                }
                var numberOfItems: UInt64 = 0
                let indices: ElementDecl.Indices
                if try parser.peek(.leftParen) != nil {
                    (numberOfItems, indices) = try parseExprList()
                } else {
                    // Consume function indices
                    indices = .functionList(parser.lexer)
                    while try parser.takeIndexOrId() != nil {
                        numberOfItems += 1
                    }
                }
                inlineElement = ElementDecl(
                    mode: .inline, type: refType, indices: indices
                )
                try parser.expect(.rightParen)
                type = refType.map {
                    TableType(
                        elementType: $0,
                        limits: Limits(
                            min: numberOfItems,
                            max: numberOfItems,
                            isMemory64: isMemory64
                        )
                    )
                }
            } else {
                type = try tableType(isMemory64: isMemory64)
                // Typed function references: a constant expression after the table
                // type gives every element its initial value.
                if importNames == nil, try !parser.isEndOfParen() {
                    initializer = parser.lexer
                }
            }
            kind = .table(
                TableDecl(
                    id: id, nameAnnotation: tableNameAnnotation, exports: exports, type: type, importNames: importNames,
                    inlineElement: inlineElement, initializer: initializer
                ))
            if initializer != nil {
                try parser.skipParenBlock()
            } else {
                try parser.expect(.rightParen)
            }
        case "memory":
            func alignUp(_ offset: Int, to align: Int) -> Int {
                let mask = align &- 1
                return (offset &+ mask) & ~mask
            }
            let id = try parser.takeId()
            let memoryNameAnnotation = try parser.takeBindingNameAnnotation("memory")
            let exports = try inlineExports()
            let importNames = try inlineImport()

            let isMemory64 = try expectAddressSpaceType()
            let type: MemoryType
            var data: DataSegmentDecl?
            // `(memory (pagesize n) (data ...))`: the page size can only be given before inline data.
            let inlinePageSizeLog2 = try pageSize()
            if try parser.takeParenBlockStart("data") {
                let dataBytes = try dataString()
                data = DataSegmentDecl(data: dataBytes)
                // Align up to page size
                let pageSizeLog2 = inlinePageSizeLog2 ?? Limits.defaultPageSizeLog2
                let pageSize = 1 << Int(pageSizeLog2)
                let byteSize = alignUp(dataBytes.count, to: pageSize)
                let numberOfPages = byteSize / pageSize
                type = MemoryType(
                    min: UInt64(numberOfPages), max: UInt64(numberOfPages), isMemory64: isMemory64, shared: false,
                    pageSizeLog2: pageSizeLog2)
                try parser.expect(.rightParen)
            } else if inlinePageSizeLog2 != nil {
                throw WatParserError("expected inline data after the page size", location: parser.lexer.location())
            } else {
                type = try memoryType(isMemory64: isMemory64)
            }
            kind = .memory(
                MemoryDecl(
                    id: id, nameAnnotation: memoryNameAnnotation, exports: exports, type: type, importNames: importNames,
                    inlineData: data))
            try parser.expect(.rightParen)
        case "global":
            let id = try parser.takeId()
            let globalNameAnnotation = try parser.takeBindingNameAnnotation("global")
            let exports = try inlineExports()
            let importNames = try inlineImport()
            let type = try globalType()
            let globalKind: GlobalKind
            if let importNames {
                globalKind = .imported(importNames)
                try parser.expect(.rightParen)
            } else {
                globalKind = .definition(expr: parser.lexer)
                try parser.skipParenBlock()
            }
            kind = .global(GlobalDecl(id: id, nameAnnotation: globalNameAnnotation, exports: exports, type: type, kind: globalKind))
        case "tag":
            let id = try parser.takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("tag")
            let exports = try inlineExports()
            let importNames = try inlineImport()
            let tagTypeUse = try typeUse(mayHaveName: true)
            let tagKind: TagKind
            if let importNames {
                tagKind = .imported(importNames)
            } else {
                tagKind = .definition
            }
            kind = .tag(TagDecl(id: id, nameAnnotation: nameAnnotation, exports: exports, typeUse: tagTypeUse, kind: tagKind))
            try parser.expect(.rightParen)
        case "export":
            let name = try parser.expectString()
            let decl: ExportDecl
            if try parser.takeParenBlockStart("func") {
                let index = try parser.expectIndexOrId()
                try parser.expect(.rightParen)
                decl = ExportDecl(name: name, id: index, kind: .function)
            } else if try parser.takeParenBlockStart("table") {
                let index = try parser.expectIndexOrId()
                try parser.expect(.rightParen)
                decl = ExportDecl(name: name, id: index, kind: .table)
            } else if try parser.takeParenBlockStart("memory") {
                let index = try parser.expectIndexOrId()
                try parser.expect(.rightParen)
                decl = ExportDecl(name: name, id: index, kind: .memory)
            } else if try parser.takeParenBlockStart("global") {
                let index = try parser.expectIndexOrId()
                try parser.expect(.rightParen)
                decl = ExportDecl(name: name, id: index, kind: .global)
            } else if try parser.takeParenBlockStart("tag") {
                let index = try parser.expectIndexOrId()
                try parser.expect(.rightParen)
                decl = ExportDecl(name: name, id: index, kind: .tag)
            } else {
                throw WatParserError("unexpected token", location: parser.lexer.location())
            }
            kind = .export(decl)
            try parser.expect(.rightParen)
        case "start":
            let index = try parser.expectIndexOrId()
            kind = .start(id: index)
            try parser.expect(.rightParen)
        case "elem":
            let id = try parser.takeId()
            let elemNameAnnotation = try parser.takeBindingNameAnnotation("elem")
            var table: Parser.IndexOrId?
            let mode: ElementDecl.Mode
            if try parser.takeKeyword("declare") {
                mode = .declarative
            } else {
                table = try takeTableUse()
                if try parser.takeParenBlockStart("offset") {
                    mode = .active(table: table, offset: .expression(parser.lexer))
                    try parser.skipParenBlock()
                } else {
                    // Need to distinguish '(' instr ')' and reftype without parsing instruction
                    if try parser.peek(.leftParen) != nil, try fork({ parser throws(WatParserError) in try parser.takeRefType() == nil }) {
                        // abbreviated offset instruction
                        mode = .active(table: table, offset: .singleInstruction(parser.lexer))
                        try parser.consume()  // consume (
                        try parser.skipParenBlock()  // skip offset expr
                    } else {
                        // A table use makes the segment active, which needs an offset.
                        guard table == nil else {
                            throw WatParserError("expected an offset for an active element segment", location: parser.lexer.location())
                        }
                        mode = .passive
                    }
                }
            }

            // elemlist ::= reftype elemexpr* | 'func' funcidx*
            //            | funcidx* (iff the tableuse is omitted)
            let indices: ElementDecl.Indices
            let type: UnresolvedType<ReferenceType>
            var isFunctionIndexList = false
            if let refType = try takeRefType() {
                indices = .elementExprList(parser.lexer)
                type = refType
            } else if try parser.takeKeyword("func") {
                indices = .functionList(parser.lexer)
                type = UnresolvedType(.funcRef)
                isFunctionIndexList = true
            } else {
                // Try to parse as function list (abbreviated form)
                // This works even with a table use, as long as no ref type is specified
                indices = .functionList(parser.lexer)
                type = UnresolvedType(.funcRef)
                isFunctionIndexList = true
            }

            try parser.skipParenBlock()
            kind = .element(
                ElementDecl(
                    id: id, nameAnnotation: elemNameAnnotation, mode: mode, type: type, indices: indices,
                    isFunctionIndexList: isFunctionIndexList))
        case "data":
            let id = try parser.takeId()
            let dataNameAnnotation = try parser.takeBindingNameAnnotation("data")
            let memory = try memoryUse()
            var offset: DataSegmentDecl.Offset?
            if try parser.takeParenBlockStart("offset") {
                offset = .source(parser.lexer)
                try parser.skipParenBlock()
            } else if try parser.peek(.leftParen) != nil {
                // Abbreviated offset given as a bare folded instruction, e.g. `(data (i32.const 0) "a")`.
                // Capture the lexer at the `(`, not after it, so the offset parses as a folded instruction
                // flattened to post-order; consuming the `(` first would emit the operator before its operands.
                offset = .source(parser.lexer)
                try parser.consume()  // consume (
                try parser.skipParenBlock()  // skip offset expr
            }
            // `(data (memory 0) "x")` names a memory but gives no offset. The
            // encoder cannot represent that, so reject it here rather than
            // aborting later.
            if memory != nil, offset == nil {
                throw WatParserError("data segment with a memory index requires an offset", location: location)
            }
            let data = try dataString()
            kind = .data(DataSegmentDecl(id: id, nameAnnotation: dataNameAnnotation, memory: memory, offset: offset, data: data))
            try parser.expect(.rightParen)
        default:
            throw WatParserError("unexpected module field \(keyword)", location: location)
        }
        return ModuleField(location: location, kind: kind)
    }

    private func fork<R, E: Error>(_ body: (inout WatParser) throws(E) -> R) throws(E) -> R {
        var subParser = WatParser(parser: parser)
        return try body(&subParser)
    }

    mutating func locals() throws(WatParserError) -> [LocalDecl] {
        var decls: [LocalDecl] = []
        while try parser.takeParenBlockStart("local") {
            let id = try parser.takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("local")
            if id != nil || nameAnnotation != nil {
                let type = try valueType()
                guard try parser.take(.rightParen) else {
                    throw WatParserError("@name annotation: multiple locals declared", location: parser.lexer.location())
                }
                decls.append(LocalDecl(id: id, nameAnnotation: nameAnnotation, type: type))
            } else {
                while try !parser.take(.rightParen) {
                    let type = try valueType()
                    decls.append(LocalDecl(type: type))
                }
            }
        }
        return decls
    }

    mutating func inlineExports() throws(WatParserError) -> [String] {
        var exports: [String] = []
        while try parser.takeParenBlockStart("export") {
            let name = try parser.expectString()
            try parser.expect(.rightParen)
            exports.append(name)
        }
        return exports
    }

    mutating func inlineImport() throws(WatParserError) -> ImportNames? {
        guard try parser.takeParenBlockStart("import") else { return nil }
        let names = try importNames()
        try parser.expect(.rightParen)
        return names
    }

    /// An import's description, `(func ...)`, `(table ...)`, `(memory ...)`, `(global ...)` or
    /// `(tag ...)`, with its closing paren. `allowsId` is false for the description a compact import
    /// group shares, as its identifier would name every import of the group.
    mutating func importDescription(_ importNames: ImportNames, allowsId: Bool) throws(WatParserError) -> ModuleFieldKind {
        func takeId() throws(WatParserError) -> Name? {
            let location = parser.lexer.location()
            let id = try parser.takeId()
            guard id == nil || allowsId else {
                throw WatParserError("identifier not allowed in the description a compact import group shares", location: location)
            }
            return id
        }
        let kind: ModuleFieldKind
        if try parser.takeParenBlockStart("func") {
            let id = try takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("function")
            // `(exact typeuse)`, from the custom descriptors proposal.
            let isExact = try parser.takeParenBlockStart("exact")
            let typeUse = try typeUse(mayHaveName: true)
            if isExact {
                try parser.expect(.rightParen)
            }
            kind = .function(
                FunctionDecl(
                    id: id, nameAnnotation: nameAnnotation, exports: [], typeUse: typeUse, kind: .imported(importNames), isExact: isExact))
        } else if try parser.takeParenBlockStart("table") {
            let id = try takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("table")
            kind = .table(TableDecl(id: id, nameAnnotation: nameAnnotation, exports: [], type: try tableType(), importNames: importNames))
        } else if try parser.takeParenBlockStart("memory") {
            let id = try takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("memory")
            kind = .memory(MemoryDecl(id: id, nameAnnotation: nameAnnotation, exports: [], type: try memoryType(), importNames: importNames))
        } else if try parser.takeParenBlockStart("global") {
            let id = try takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("global")
            kind = .global(GlobalDecl(id: id, nameAnnotation: nameAnnotation, exports: [], type: try globalType(), kind: .imported(importNames)))
        } else if try parser.takeParenBlockStart("tag") {
            let id = try takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("tag")
            kind = .tag(
                TagDecl(
                    id: id, nameAnnotation: nameAnnotation, exports: [], typeUse: try typeUse(mayHaveName: true),
                    kind: .imported(importNames)))
        } else {
            throw WatParserError("unexpected token", location: parser.lexer.location())
        }
        try parser.expect(.rightParen)  // closing paren for import description
        return kind
    }

    /// The imports of the compact import section proposal, after their module name:
    /// `(item "name" desc)*`, each with its own description, or `(item "name")* desc`, which share
    /// one. <https://github.com/WebAssembly/compact-import-section>
    mutating func compactImports(module: String) throws(WatParserError) -> ModuleFieldKind {
        var described: [ModuleFieldKind] = []
        var names: [String] = []
        while try parser.takeParenBlockStart("item") {
            let location = parser.lexer.location()
            let name = try parser.expectString()
            if try parser.take(.rightParen) {
                names.append(name)
            } else {
                described.append(try importDescription(ImportNames(module: module, name: name), allowsId: true))
                try parser.expect(.rightParen)
            }
            guard described.isEmpty || names.isEmpty else {
                throw WatParserError("a compact import group's items either all have a description or share one", location: location)
            }
        }
        guard described.isEmpty else { return .importGroup(described, typeUse: nil) }
        if try parser.isEndOfParen() {
            guard names.isEmpty else {
                throw WatParserError("expected the description the items share", location: parser.lexer.location())
            }
            return .importGroup([], typeUse: nil)
        }
        // The shared description is parsed once for each item, as each is its own declaration,
        // and once more if there is none: a function type it gives still defines a type.
        let start = parser
        var kinds: [ModuleFieldKind] = []
        for name in names.isEmpty ? [""] : names {
            parser = start
            kinds.append(try importDescription(ImportNames(module: module, name: name), allowsId: false))
        }
        guard names.isEmpty else { return .importGroup(kinds, typeUse: nil) }
        switch kinds[0] {
        case .function(let decl): return .importGroup([], typeUse: decl.typeUse)
        case .tag(let decl): return .importGroup([], typeUse: decl.typeUse)
        default: return .importGroup([], typeUse: nil)
        }
    }

    mutating func importNames() throws(WatParserError) -> ImportNames {
        let module = try parser.expectString()
        let name = try parser.expectString()
        return ImportNames(module: module, name: name)
    }

    mutating func typeUse(mayHaveName: Bool) throws(WatParserError) -> TypeUse {
        let location = parser.lexer.location()
        var index: Parser.IndexOrId?
        if try parser.takeParenBlockStart("type") {
            index = try parser.expectIndexOrId()
            try parser.expect(.rightParen)
        }
        let inline = try optionalFunctionType(mayHaveName: mayHaveName)
        return TypeUse(index: index, inline: inline, location: location)
    }

    mutating func takeTableUse() throws(WatParserError) -> Parser.IndexOrId? {
        // Try full form: (table idx)
        if try parser.takeParenBlockStart("table") {
            let index = try parser.expectIndexOrId()
            try parser.expect(.rightParen)
            return index
        }
        // Try abbreviation: bare index (only if followed by something that looks like an offset)
        // This is used in element segments: (elem 0 (i32.const 1) ...)
        let savedLexer = parser.lexer
        if let bareIndex = try parser.takeIndexOrId(), try parser.peek(.leftParen) != nil {
            // This is an abbreviation: bare index as table index
            return bareIndex
        }
        // Restore lexer state if it wasn't a table index
        parser.lexer = savedLexer
        return nil
    }

    mutating func memoryUse() throws(WatParserError) -> Parser.IndexOrId? {
        // Try full form: (memory idx)
        if try parser.takeParenBlockStart("memory") {
            let index = try parser.expectIndexOrId()
            try parser.expect(.rightParen)
            return index
        }
        // Try abbreviation: bare index (only if followed by something that looks like an offset)
        // This is used in data segments: (data 0 (i32.const 10) ...)
        let savedLexer = parser.lexer
        if let bareIndex = try parser.takeIndexOrId(), try parser.peek(.leftParen) != nil {
            // This is an abbreviation: bare index as memory index
            return bareIndex
        }
        // Restore lexer state if it wasn't a memory index
        parser.lexer = savedLexer
        return nil
    }

    mutating func dataString() throws(WatParserError) -> [UInt8] {
        var data: [UInt8] = []
        while let bytes = try parser.takeStringBytes() {
            data.append(contentsOf: bytes)
        }
        return data
    }

    /// Expect "i32", "i64", or any other
    /// - Returns: `true` if "i64", otherwise `false`
    mutating func expectAddressSpaceType() throws(WatParserError) -> Bool {
        let isMemory64: Bool
        if try parser.takeKeyword("i64") {
            isMemory64 = true
        } else {
            _ = try parser.takeKeyword("i32")
            isMemory64 = false
        }
        return isMemory64
    }

    mutating func tableType() throws(WatParserError) -> UnresolvedType<TableType> {
        return try tableType(isMemory64: expectAddressSpaceType())
    }

    mutating func tableType(isMemory64: Bool) throws(WatParserError) -> UnresolvedType<TableType> {
        let limits = try limits(isMemory64: isMemory64)
        let elementType = try refType()
        return elementType.map { TableType(elementType: $0, limits: limits) }
    }

    mutating func memoryType() throws(WatParserError) -> MemoryType {
        return try memoryType(isMemory64: expectAddressSpaceType())
    }

    mutating func memoryType(isMemory64: Bool) throws(WatParserError) -> MemoryType {
        let limits = try limits(isMemory64: isMemory64)
        let shared = try parser.takeKeyword("shared")
        let pageSizeLog2 = try pageSize() ?? Limits.defaultPageSizeLog2
        return Limits(min: limits.min, max: limits.max, isMemory64: limits.isMemory64, shared: shared, pageSizeLog2: pageSizeLog2)
    }

    /// `(pagesize n)`, of the custom page sizes proposal, as the base 2 logarithm of `n`. A page
    /// size that is not a power of two is malformed; one that is, but is neither 1 nor 65536,
    /// is left for validation to reject.
    mutating func pageSize() throws(WatParserError) -> UInt8? {
        guard try parser.takeParenBlockStart("pagesize") else { return nil }
        let location = parser.lexer.location()
        let size = try parser.expectUnsignedInt(UInt64.self)
        guard size != 0, size & (size - 1) == 0 else {
            throw WatParserError("invalid custom page size", location: location)
        }
        try parser.expect(.rightParen)
        return UInt8(size.trailingZeroBitCount)
    }

    /// globaltype ::= t:valtype | '(' 'mut' t:valtype ')'
    mutating func globalType() throws(WatParserError) -> UnresolvedType<GlobalType> {
        let mutability: Mutability
        if try parser.takeParenBlockStart("mut") {
            mutability = .variable
        } else {
            mutability = .constant
        }
        let valueType = try valueType()
        if mutability == .variable {
            try parser.expect(.rightParen)
        }
        return valueType.map { GlobalType(mutability: mutability, valueType: $0) }
    }

    /// Limits are u64 in the text format whatever the address type, so an out-of-range
    /// i32 limit is left for validation to reject.
    mutating func limits(isMemory64: Bool) throws(WatParserError) -> Limits {
        let min = try parser.expectUnsignedInt(UInt64.self)
        let max: UInt64? = try parser.takeUnsignedInt(UInt64.self)
        return Limits(min: min, max: max, isMemory64: isMemory64)
    }

    /// functype ::= '(' 'func' t1*:vec(param) t2*:vec(result) ')' => [t1*] -> [t2*]
    mutating func funcType() throws(WatParserError) -> UnresolvedType<FunctionType> {
        try parser.expect(.leftParen)
        try parser.expectKeyword("func")
        let (params, names, annotations) = try params(mayHaveName: true)
        let results = try results()
        try parser.expect(.rightParen)
        return UnresolvedType<FunctionType> { (resolveIndex: UnresolvedType<ValueType>.IndexResolver) throws(WatParserError) in
            let params = try params.map { param throws(WatParserError) in try param.resolve(resolveIndex) }
            let results = try results.map { result throws(WatParserError) in try result.resolve(resolveIndex) }
            let signature = WasmTypes.FunctionType(parameters: params, results: results)
            return FunctionType(signature: signature, parameterNames: names, parameterNameAnnotations: annotations)
        }
    }

    /// subtype ::= '(' 'sub' 'final'? typeidx* describes? descriptor? comptype ')'
    ///           | describes? descriptor? comptype
    mutating func subTypeDecl(id: Name?) throws(WatParserError) -> SubTypeDecl {
        let isSub = try parser.takeParenBlockStart("sub")
        let isFinal = isSub ? try parser.takeKeyword("final") : true
        var supertypeUses: [Parser.IndexOrId] = []
        while isSub, let use = try parser.takeIndexOrId() {
            supertypeUses.append(use)
        }
        // The custom descriptors proposal's clauses, `describes` before `descriptor`.
        var describesUse: Parser.IndexOrId?
        var descriptorUse: Parser.IndexOrId?
        if try parser.takeParenBlockStart("describes") {
            describesUse = try parser.expectIndexOrId()
            try parser.expect(.rightParen)
        }
        if try parser.takeParenBlockStart("descriptor") {
            descriptorUse = try parser.expectIndexOrId()
            try parser.expect(.rightParen)
        }
        let composite = try compositeType()
        if isSub {
            try parser.expect(.rightParen)
        }
        let sub = UnresolvedType<ResolvedSubType> { (resolveIndex: UnresolvedType<ResolvedSubType>.IndexResolver) throws(WatParserError) in
            let resolved = try composite.resolve(resolveIndex)
            let supertypes = try supertypeUses.map { use throws(WatParserError) in try UInt32(resolveIndex(use)) }
            var type = ResolvedSubType(
                isFinal: isFinal, supertypes: supertypes, body: resolved.composite,
                parameterNames: resolved.parameterNames, fieldNames: resolved.fieldNames,
                fieldNameAnnotations: resolved.fieldNameAnnotations)
            if let describesUse { type.describes = try UInt32(resolveIndex(describesUse)) }
            if let descriptorUse { type.descriptor = try UInt32(resolveIndex(descriptorUse)) }
            return type
        }
        return SubTypeDecl(id: id, sub: sub)
    }

    /// comptype ::= '(' 'func' ... ')' | '(' 'struct' ... ')' | '(' 'array' ... ')'
    mutating func compositeType() throws(WatParserError) -> UnresolvedType<ResolvedComposite> {
        switch try parser.peekKeywordAfterLeftParen() {
        case "func":
            return try funcType().map {
                ResolvedComposite(composite: .function($0.signature), parameterNames: $0.parameterNames)
            }
        case "struct":
            let (type, fieldNames, fieldNameAnnotations) = try structType()
            return type.map {
                ResolvedComposite(
                    composite: $0, parameterNames: [], fieldNames: fieldNames, fieldNameAnnotations: fieldNameAnnotations)
            }
        case "array":
            return try arrayType().map { ResolvedComposite(composite: $0, parameterNames: []) }
        default:
            throw WatParserError("expected func, struct or array", location: parser.lexer.location())
        }
    }

    /// structtype ::= '(' 'struct' field* ')'
    /// field ::= '(' 'field' id fieldtype ')' | '(' 'field' fieldtype* ')'
    mutating func structType() throws(WatParserError) -> (
        type: UnresolvedType<CompositeType>, fieldNames: [String: Int], fieldNameAnnotations: [Int: String]
    ) {
        try parser.expect(.leftParen)
        try parser.expectKeyword("struct")
        var fields: [UnresolvedType<FieldType>] = []
        var fieldNames: [String: Int] = [:]
        var fieldNameAnnotations: [Int: String] = [:]
        while try parser.takeParenBlockStart("field") {
            let id = try parser.takeId()
            let nameAnnotation = try parser.takeBindingNameAnnotation("field")
            if id != nil || nameAnnotation != nil {
                if let id {
                    guard fieldNames[id.value] == nil else {
                        throw WatParserError("duplicate field \(id.value)", location: id.location)
                    }
                    fieldNames[id.value] = fields.count
                }
                fieldNameAnnotations[fields.count] = nameAnnotation
                fields.append(try fieldType())
                guard try parser.peek(.rightParen) != nil else {
                    throw WatParserError("@name annotation: multiple fields declared", location: parser.lexer.location())
                }
            } else {
                while try parser.peek(.rightParen) == nil {
                    fields.append(try fieldType())
                }
            }
            try parser.expect(.rightParen)
        }
        try parser.expect(.rightParen)
        let type = UnresolvedType<CompositeType> { (resolveIndex: UnresolvedType<CompositeType>.IndexResolver) throws(WatParserError) in
            let resolved = try fields.map { field throws(WatParserError) in try field.resolve(resolveIndex) }
            return .structType(StructType(fields: resolved))
        }
        return (type, fieldNames, fieldNameAnnotations)
    }

    /// arraytype ::= '(' 'array' fieldtype ')'
    mutating func arrayType() throws(WatParserError) -> UnresolvedType<CompositeType> {
        try parser.expect(.leftParen)
        try parser.expectKeyword("array")
        let element = try fieldType()
        try parser.expect(.rightParen)
        return element.map { .arrayType(ArrayType(element: $0)) }
    }

    /// fieldtype ::= storagetype | '(' 'mut' storagetype ')'
    mutating func fieldType() throws(WatParserError) -> UnresolvedType<FieldType> {
        let isMutable = try parser.takeParenBlockStart("mut")
        let storage: UnresolvedType<StorageType>
        if try parser.takeKeyword("i8") {
            storage = UnresolvedType(.packed(.i8))
        } else if try parser.takeKeyword("i16") {
            storage = UnresolvedType(.packed(.i16))
        } else {
            storage = try valueType().map { .value($0) }
        }
        if isMutable {
            try parser.expect(.rightParen)
        }
        return storage.map { FieldType(storage: $0, isMutable: isMutable) }
    }

    mutating func optionalFunctionType(mayHaveName: Bool) throws(WatParserError) -> UnresolvedType<FunctionType>? {
        let (params, names, annotations) = try params(mayHaveName: mayHaveName)
        let results = try results()
        if results.isEmpty, params.isEmpty {
            return nil
        }
        return UnresolvedType<FunctionType> { (resolveIndex: UnresolvedType<ValueType>.IndexResolver) throws(WatParserError) in
            let params = try params.map { param throws(WatParserError) in try param.resolve(resolveIndex) }
            let results = try results.map { result throws(WatParserError) in try result.resolve(resolveIndex) }
            let signature = WasmTypes.FunctionType(parameters: params, results: results)
            return FunctionType(signature: signature, parameterNames: names, parameterNameAnnotations: annotations)
        }
    }

    mutating func params(mayHaveName: Bool) throws(WatParserError) -> ([UnresolvedType<ValueType>], [Name?], [String?]) {
        try parser.parseParamListWithAnnotations(mayHaveName: mayHaveName) { parser throws(WatParserError) in
            var tempParser = WatParser(parser: parser)
            let type = try tempParser.valueType()
            parser = tempParser.parser
            return type
        }
    }

    mutating func results() throws(WatParserError) -> [UnresolvedType<ValueType>] {
        try parser.parseResultList { parser throws(WatParserError) in
            var tempParser = WatParser(parser: parser)
            let type = try tempParser.valueType()
            parser = tempParser.parser
            return type
        }
    }

    mutating func valueType() throws(WatParserError) -> UnresolvedType<ValueType> {
        if try parser.takeKeyword("i32") {
            return UnresolvedType(.i32)
        } else if try parser.takeKeyword("i64") {
            return UnresolvedType(.i64)
        } else if try parser.takeKeyword("f32") {
            return UnresolvedType(.f32)
        } else if try parser.takeKeyword("f64") {
            return UnresolvedType(.f64)
        } else if try parser.takeKeyword("v128") {
            return UnresolvedType(.v128)
        } else if let refType = try takeRefType() {
            return refType.map { .ref($0) }
        } else {
            throw WatParserError("expected value type", location: parser.lexer.location())
        }
    }

    mutating func refType() throws(WatParserError) -> UnresolvedType<ReferenceType> {
        guard let refType = try takeRefType() else {
            throw WatParserError("expected reference type", location: parser.lexer.location())
        }
        return refType
    }

    /// Parse a reference type tokens if the head tokens seems like so.
    mutating func takeRefType() throws(WatParserError) -> UnresolvedType<ReferenceType>? {
        // Check abbreviations first
        // https://webassembly.github.io/function-references/core/text/types.html#abbreviations
        if try parser.takeKeyword("funcref") {
            return UnresolvedType(.funcRef)
        } else if try parser.takeKeyword("externref") {
            return UnresolvedType(.externRef)
        } else if try parser.takeKeyword("exnref") {
            return UnresolvedType(.exnRef)
        } else if try parser.takeKeyword("anyref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.any)))
        } else if try parser.takeKeyword("eqref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.eq)))
        } else if try parser.takeKeyword("i31ref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.i31)))
        } else if try parser.takeKeyword("structref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.structRef)))
        } else if try parser.takeKeyword("arrayref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.arrayRef)))
        } else if try parser.takeKeyword("nullref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.noneRef)))
        } else if try parser.takeKeyword("nullfuncref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.noFunc)))
        } else if try parser.takeKeyword("nullexternref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.noExtern)))
        } else if try parser.takeKeyword("nullexnref") {
            return UnresolvedType(ReferenceType(isNullable: true, heapType: .abstract(.noExn)))
        } else if try parser.takeParenBlockStart("ref") {
            let isNullable = try parser.takeKeyword("null")
            let heapType = try heapType()
            try parser.expect(.rightParen)
            return heapType.map {
                ReferenceType(isNullable: isNullable, heapType: $0)
            }
        }
        return nil
    }

    /// > Note:
    /// <https://webassembly.github.io/function-references/core/text/types.html#heap-types>
    mutating func heapType() throws(WatParserError) -> UnresolvedType<HeapType> {
        if try parser.takeKeyword("func") {
            return UnresolvedType(.abstract(.funcRef))
        } else if try parser.takeKeyword("extern") {
            return UnresolvedType(.abstract(.externRef))
        } else if try parser.takeKeyword("exn") {
            return UnresolvedType(.abstract(.exnRef))
        } else if try parser.takeKeyword("any") {
            return UnresolvedType(.abstract(.any))
        } else if try parser.takeKeyword("eq") {
            return UnresolvedType(.abstract(.eq))
        } else if try parser.takeKeyword("i31") {
            return UnresolvedType(.abstract(.i31))
        } else if try parser.takeKeyword("struct") {
            return UnresolvedType(.abstract(.structRef))
        } else if try parser.takeKeyword("array") {
            return UnresolvedType(.abstract(.arrayRef))
        } else if try parser.takeKeyword("none") {
            return UnresolvedType(.abstract(.noneRef))
        } else if try parser.takeKeyword("noextern") {
            return UnresolvedType(.abstract(.noExtern))
        } else if try parser.takeKeyword("nofunc") {
            return UnresolvedType(.abstract(.noFunc))
        } else if try parser.takeKeyword("noexn") {
            return UnresolvedType(.abstract(.noExn))
        } else if let id = try parser.takeIndexOrId() {
            return UnresolvedType(make: { (resolveIndex: UnresolvedType<HeapType>.IndexResolver) throws(WatParserError) in
                try .concrete(typeIndex: UInt32(resolveIndex(id)))
            })
        } else if try parser.takeParenBlockStart("exact") {
            // The custom descriptors proposal's exact heap type.
            let id = try parser.expectIndexOrId()
            try parser.expect(.rightParen)
            return UnresolvedType(make: { (resolveIndex: UnresolvedType<HeapType>.IndexResolver) throws(WatParserError) in
                try .exact(typeIndex: UInt32(resolveIndex(id)))
            })
        }
        throw WatParserError("expected heap type", location: parser.lexer.location())
    }
}
