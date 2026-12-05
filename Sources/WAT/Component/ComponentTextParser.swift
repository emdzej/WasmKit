#if ComponentModel
    import WasmParser
    import WasmTypes

    /// Reads the component model text format into `CT` types, as `wast` 244 does.
    struct ComponentTextParser {
        var p: Parser
        let features: WasmFeatureSet
        /// How many parens are open, counting the component's own. Components, types and value
        /// types nest at most `maxDepth` parens deep, as `wast` allows.
        private var parens = 1
        private static let maxDepth = 100

        private func enter() throws(WatParserError) {
            if parens > Self.maxDepth {
                throw WatParserError("item nesting too deep", location: p.lexer.location())
            }
        }

        init(_ parser: Parser, features: WasmFeatureSet) {
            self.p = parser
            self.features = features
        }

        // MARK: - Lookahead

        enum Ahead: Equatable {
            case leftParen, rightParen
            case keyword(String)
            case index, string, other
        }

        /// The next `count` tokens, without consuming them.
        func ahead(_ count: Int) throws(WatParserError) -> [Ahead] {
            var copy = p
            var tokens: [Ahead] = []
            for _ in 0..<count {
                guard let token = try copy.peek() else { break }
                switch token.kind {
                case .leftParen: tokens.append(.leftParen)
                case .rightParen: tokens.append(.rightParen)
                case .keyword: tokens.append(.keyword(token.text(from: copy.lexer)))
                case .id, .integer(nil, _): tokens.append(.index)
                case .string: tokens.append(.string)
                default: tokens.append(.other)
                }
                try copy.consume()
            }
            return tokens
        }

        /// Whether the next tokens are `(keyword`.
        func peek2(_ keyword: String) throws(WatParserError) -> Bool {
            try p.peekKeywordAfterLeftParen() == keyword
        }

        func peekIndex() throws(WatParserError) -> Bool {
            guard let token = try p.peek() else { return false }
            switch token.kind {
            case .id, .integer(nil, _): return true
            default: return false
            }
        }

        /// `(kind idx )` or `(kind idx "name"`: a reference rather than an inline definition.
        func peekItemRef(_ keywords: [String]) throws(WatParserError) -> Bool {
            let tokens = try ahead(4)
            guard tokens.count == 4, tokens[0] == .leftParen, case .keyword(let k) = tokens[1], keywords.contains(k),
                tokens[2] == .index
            else { return false }
            return tokens[3] == .rightParen || tokens[3] == .string
        }

        /// `(import "name")` or `(import (interface "name"))`, and likewise for `export`.
        func peekInlineName(_ keyword: String) throws(WatParserError) -> Bool {
            let tokens = try ahead(7)
            guard tokens.count >= 4, tokens[0] == .leftParen, tokens[1] == .keyword(keyword) else { return false }
            if tokens[2] == .string { return tokens[3] == .rightParen }
            return tokens.count == 7 && tokens[2] == .leftParen && tokens[3] == .keyword("interface") && tokens[4] == .string
                && tokens[5] == .rightParen && tokens[6] == .rightParen
        }

        // MARK: - Tokens

        mutating func location() -> Location { p.lexer.location() }

        mutating func index() throws(WatParserError) -> CT.Index {
            CT.Index(try p.expectIndexOrId())
        }

        mutating func string() throws(WatParserError) -> String {
            try p.expectString()
        }

        mutating func expectKeyword(_ keyword: String) throws(WatParserError) {
            _ = try p.expectKeyword(keyword)
        }

        mutating func expectLeft() throws(WatParserError) {
            _ = try p.expect(.leftParen)
            parens += 1
        }

        mutating func expectRight() throws(WatParserError) {
            _ = try p.expect(.rightParen)
            parens -= 1
        }

        mutating func takeLeft() throws(WatParserError) -> Bool {
            guard try p.take(.leftParen) else { return false }
            parens += 1
            return true
        }

        func error(_ message: String) -> WatParserError {
            WatParserError(message, location: p.lexer.location())
        }

        /// `$id? (@name "...")?`
        mutating func idAndName() throws(WatParserError) -> (Name?, String?) {
            let id = try p.takeId()
            let name = try p.takeNameAnnotation()
            return (id, name)
        }

        /// A component import or export name: `"name"` or `(interface "name")`.
        mutating func externName() throws(WatParserError) -> String {
            if try takeLeft() {
                try expectKeyword("interface")
                let name = try string()
                try expectRight()
                return name
            }
            return try string()
        }

        /// `(export "name")*`
        mutating func inlineExports() throws(WatParserError) -> [String] {
            var names: [String] = []
            while try peekInlineName("export") {
                try expectLeft()
                try expectKeyword("export")
                names.append(try externName())
                try expectRight()
            }
            return names
        }

        /// `(import "name")`, if it is next.
        mutating func inlineImport() throws(WatParserError) -> String? {
            guard try peekInlineName("import") else { return nil }
            try expectLeft()
            try expectKeyword("import")
            let name = try externName()
            try expectRight()
            return name
        }

        // MARK: - Fields

        /// Fields up to the closing paren of the component, which is left in place.
        mutating func fields() throws(WatParserError) -> [CT.Field] {
            var fields: [CT.Field] = []
            while true {
                if let custom = try p.takeCustomAnnotation() {
                    fields.append(.custom(name: custom.name, content: custom.content))
                    continue
                }
                guard try takeLeft() else { break }
                // Nested components recurse through here, so the frames they go through stay
                // small: other fields are parsed in a frame of their own.
                if try p.peekKeyword() == "component" {
                    let location = location()
                    try p.consume()
                    fields.append(.component(try nestedComponent(location: location)))
                } else {
                    fields.append(try field())
                }
                try expectRight()
            }
            return fields
        }

        @inline(never)
        private mutating func field() throws(WatParserError) -> CT.Field {
            let location = location()
            let keyword = try p.expectKeyword()
            switch keyword {
            case "core":
                let sub = try p.expectKeyword()
                switch sub {
                case "module": return .coreModule(try coreModule(location: location))
                case "instance": return .coreInstance(try coreInstance())
                case "type": return .coreType(try coreType(location: location))
                case "func": return .coreFunc(try coreFunc(location: location))
                default: throw WatParserError("expected valid component field", location: location)
                }
            case "component": return .component(try nestedComponent(location: location))
            case "instance": return .instance(try instance(location: location))
            case "alias": return .alias(try alias(location: location))
            case "type": return .type(try typeField(location: location, allowsInlineExports: true))
            case "import": return .import(try importDecl())
            case "func": return .func(try function(location: location))
            case "export": return .export(try export())
            case "start": return .start(try start())
            case "canon": return .canonicalFunc(try canonicalFunc())
            default: throw WatParserError("expected valid component field", location: location)
            }
        }

        @inline(never)
        private mutating func nestedComponent(location: Location) throws(WatParserError) -> CT.NestedComponent {
            try enter()
            let (id, name) = try idAndName()
            let exports = try inlineExports()
            let kind: CT.NestedComponentKind
            if let importName = try inlineImport() {
                kind = .import(name: importName, type: try typeUse(declsOf: .component))
            } else {
                kind = .inline(try fields())
            }
            return CT.NestedComponent(id: id, nameAnnotation: name, exports: exports, kind: kind, location: location)
        }

        private mutating func coreModule(location: Location) throws(WatParserError) -> CT.CoreModule {
            try enter()
            let (id, name) = try idAndName()
            let exports = try inlineExports()
            if let importName = try inlineImport() {
                let type: CT.TypeUse<[CT.ModuleTypeDecl]>
                if try peekItemRef(["type"]) {
                    type = .ref(try parenItemRef(.coreType, keyword: "type", core: true))
                } else {
                    type = .inline(try moduleTypeDecls())
                }
                return CT.CoreModule(id: id, nameAnnotation: name, exports: exports, kind: .import(name: importName, type: type), location: location)
            }
            var wat = try parseWAT(&p, features: features)
            wat.writesNamedElementTables = true
            if let name {
                wat.id = .annotation(name)
            } else if let id {
                wat.id = .identifier(id.value)
            }
            return CT.CoreModule(id: id, nameAnnotation: name, exports: exports, kind: .inline(wat), location: location)
        }

        private mutating func coreInstance() throws(WatParserError) -> CT.CoreInstance {
            let (id, name) = try idAndName()
            if try peek2("instantiate") {
                try expectLeft()
                try expectKeyword("instantiate")
                let module = try indexOrRef(.coreModule, keyword: "module")
                var args: [(String, CT.CoreInstantiationArg)] = []
                while try takeLeft() {
                    try expectKeyword("with")
                    let argName = try string()
                    try expectLeft()
                    let argLocation = location()
                    try expectKeyword("instance")
                    if try peekIndex() {
                        args.append((argName, .instance(try itemRefBody(.coreInstance, core: true))))
                    } else {
                        args.append((argName, .bundle(try coreInstanceExports(), argLocation)))
                    }
                    try expectRight()
                    try expectRight()
                }
                try expectRight()
                return CT.CoreInstance(id: id, nameAnnotation: name, kind: .instantiate(module: module, args: args))
            }
            return CT.CoreInstance(id: id, nameAnnotation: name, kind: .bundle(try coreInstanceExports()))
        }

        /// `(export "name" (kind idx "name"?))*`
        private mutating func coreInstanceExports() throws(WatParserError) -> [CT.CoreInstanceExport] {
            var exports: [CT.CoreInstanceExport] = []
            while try takeLeft() {
                try expectKeyword("export")
                let name = try string()
                try expectLeft()
                let ns = try coreExportKind()
                exports.append(CT.CoreInstanceExport(name: name, item: try itemRefBody(ns, core: true)))
                try expectRight()
                try expectRight()
            }
            return exports
        }

        private mutating func coreExportKind() throws(WatParserError) -> CT.Namespace {
            let location = location()
            switch try p.expectKeyword() {
            case "func": return .coreFunc
            case "table": return .coreTable
            case "memory": return .coreMemory
            case "global": return .coreGlobal
            case "tag": return .coreTag
            default: throw WatParserError("expected a core export kind", location: location)
            }
        }

        private mutating func instance(location: Location) throws(WatParserError) -> CT.Instance {
            let (id, name) = try idAndName()
            let exports = try inlineExports()
            let kind: CT.InstanceKind
            if let importName = try inlineImport() {
                kind = .import(name: importName, type: try typeUse(declsOf: .instance))
            } else if try peek2("instantiate") {
                try expectLeft()
                try expectKeyword("instantiate")
                let component = try indexOrRef(.component, keyword: "component")
                var args: [(String, CT.InstantiationArg)] = []
                while try takeLeft() {
                    try expectKeyword("with")
                    let argName = try string()
                    if try peekExportKind() {
                        args.append((argName, .item(try exportKind())))
                    } else {
                        try expectLeft()
                        let argLocation = self.location()
                        try expectKeyword("instance")
                        args.append((argName, .bundle(try exportList(), argLocation)))
                        try expectRight()
                    }
                    try expectRight()
                }
                try expectRight()
                kind = .instantiate(component: component, args: args)
            } else {
                kind = .bundle(try exportList())
            }
            return CT.Instance(id: id, nameAnnotation: name, exports: exports, kind: kind, location: location)
        }

        /// `(export ...)*`
        private mutating func exportList() throws(WatParserError) -> [CT.Export] {
            var exports: [CT.Export] = []
            while try takeLeft() {
                try expectKeyword("export")
                exports.append(try export())
                try expectRight()
            }
            return exports
        }

        /// `( kind idx` with a component sort.
        private func peekExportKind() throws(WatParserError) -> Bool {
            let tokens = try ahead(4)
            guard tokens.count >= 3, tokens[0] == .leftParen else { return false }
            switch tokens[1] {
            case .keyword("core"): return tokens.count == 4 && tokens[2] == .keyword("module") && tokens[3] == .index
            case .keyword("func"), .keyword("value"), .keyword("type"), .keyword("component"), .keyword("instance"):
                return tokens[2] == .index
            default: return false
            }
        }

        /// `(kind idx "name"*)` with a component sort.
        private mutating func exportKind() throws(WatParserError) -> CT.ItemRef {
            try expectLeft()
            let location = location()
            let ns: CT.Namespace
            switch try p.expectKeyword() {
            case "core":
                try expectKeyword("module")
                ns = .coreModule
            case "func": ns = .func
            case "value": ns = .value
            case "type": ns = .type
            case "component": ns = .component
            case "instance": ns = .instance
            default: throw WatParserError("expected a component export kind", location: location)
            }
            let ref = try itemRefBody(ns, core: false)
            try expectRight()
            return ref
        }

        /// After `export`: `$id? (@name)? name (kind idx ...) (type ascription)?`
        private mutating func export() throws(WatParserError) -> CT.Export {
            let (id, debugName) = try idAndName()
            let name = try externName()
            let kind = try exportKind()
            var type: CT.ItemSig?
            if try !p.isEndOfParen() {
                try expectLeft()
                type = try itemSig(allowsName: false)
                try expectRight()
            }
            return CT.Export(id: id, debugName: debugName, name: name, kind: kind, type: type)
        }

        /// After `import`: `name (sig)`
        private mutating func importDecl() throws(WatParserError) -> CT.Import {
            let name = try externName()
            try expectLeft()
            let item = try itemSig(allowsName: true)
            try expectRight()
            return CT.Import(name: name, item: item)
        }

        /// The inside of `(kind $id? ...)` in an import or export.
        private mutating func itemSig(allowsName: Bool) throws(WatParserError) -> CT.ItemSig {
            let location = location()
            let keyword = try p.expectKeyword()
            if keyword == "core" { try expectKeyword("module") }
            var id: Name?
            var name: String?
            if allowsName { (id, name) = try idAndName() }
            let kind: CT.ItemSigKind
            switch keyword {
            case "core":
                if try peekItemRef(["type"]) {
                    kind = .coreModule(.ref(try parenItemRef(.coreType, keyword: "type", core: true)))
                } else {
                    kind = .coreModule(.inline(try moduleTypeDecls()))
                }
            case "func":
                if try peekItemRef(["type"]) {
                    kind = .func(.ref(try parenItemRef(.type, keyword: "type", core: false)))
                } else {
                    kind = .func(.inline(try funcType()))
                }
            case "component": kind = .component(try typeUse(declsOf: .component))
            case "instance": kind = .instance(try typeUse(declsOf: .instance))
            case "value":
                if try peekItemRef(["type"]) {
                    kind = .value(.ref(try parenItemRef(.type, keyword: "type", core: false).idx))
                } else {
                    kind = .value(.inline(try inlineValType()))
                }
            case "type":
                try expectLeft()
                let boundLocation = self.location()
                switch try p.expectKeyword() {
                case "eq": kind = .type(.eq(try index()))
                case "sub":
                    try expectKeyword("resource")
                    kind = .type(.subResource)
                default: throw WatParserError("expected `eq` or `sub`", location: boundLocation)
                }
                try expectRight()
            default:
                throw WatParserError("expected an item signature", location: location)
            }
            return CT.ItemSig(id: id, nameAnnotation: name, kind: kind)
        }

        enum DeclContext { case component, instance }

        /// `(type idx)`, or the declarations of a component or instance type.
        private mutating func typeUse(declsOf context: DeclContext) throws(WatParserError) -> CT.TypeUse<[CT.TypeDecl]> {
            if try peekItemRef(["type"]) {
                return .ref(try parenItemRef(.type, keyword: "type", core: false))
            }
            return .inline(try typeDecls(context))
        }

        private mutating func typeDecls(_ context: DeclContext) throws(WatParserError) -> [CT.TypeDecl] {
            try enter()
            var decls: [CT.TypeDecl] = []
            while try takeLeft() {
                let location = location()
                switch try p.expectKeyword() {
                case "core":
                    try expectKeyword("type")
                    decls.append(.coreType(try coreType(location: location)))
                case "type":
                    decls.append(.type(try typeField(location: location, allowsInlineExports: false)))
                case "alias":
                    decls.append(.alias(try alias(location: location)))
                case "import" where context == .component:
                    decls.append(.import(try importDecl()))
                case "export":
                    let name = try externName()
                    try expectLeft()
                    let item = try itemSig(allowsName: true)
                    try expectRight()
                    decls.append(.export(name: name, item: item))
                default:
                    throw WatParserError("expected a type declaration", location: location)
                }
                try expectRight()
            }
            return decls
        }

        private mutating func alias(location: Location) throws(WatParserError) -> CT.Alias {
            let kindLocation = self.location()
            let target: CT.AliasTarget
            let id: Name?
            let name: String?
            switch try p.expectKeyword() {
            case "outer":
                let outer = try index()
                let index = try index()
                try expectLeft()
                let kind = try outerAliasKind()
                (id, name) = try idAndName()
                try expectRight()
                target = .outer(outer: outer, index: index, kind: kind)
            case "export":
                let instance = try index()
                let exportName = try string()
                try expectLeft()
                let kind = try exportAliasKind()
                (id, name) = try idAndName()
                try expectRight()
                target = .export(instance: instance, name: exportName, kind: kind)
            case "core":
                try expectKeyword("export")
                let instance = try index()
                let exportName = try string()
                try expectLeft()
                try expectKeyword("core")
                let kind = try coreExportKind()
                (id, name) = try idAndName()
                try expectRight()
                target = .coreExport(instance: instance, name: exportName, kind: kind)
            default:
                throw WatParserError("expected `outer`, `export` or `core`", location: kindLocation)
            }
            return CT.Alias(id: id, nameAnnotation: name, target: target, location: location)
        }

        private mutating func outerAliasKind() throws(WatParserError) -> CT.Namespace {
            let location = location()
            switch try p.expectKeyword() {
            case "core":
                switch try p.expectKeyword() {
                case "module": return .coreModule
                case "type": return .coreType
                default: throw WatParserError("expected `module` or `type`", location: location)
                }
            case "type": return .type
            case "component": return .component
            default: throw WatParserError("expected an outer alias kind", location: location)
            }
        }

        private mutating func exportAliasKind() throws(WatParserError) -> CT.Namespace {
            let location = location()
            switch try p.expectKeyword() {
            case "core":
                try expectKeyword("module")
                return .coreModule
            case "func": return .func
            case "value": return .value
            case "type": return .type
            case "component": return .component
            case "instance": return .instance
            default: throw WatParserError("expected an export alias kind", location: location)
            }
        }

        /// After `type`.
        private mutating func typeField(location: Location, allowsInlineExports: Bool) throws(WatParserError) -> CT.TypeField {
            let (id, name) = try idAndName()
            let exports = allowsInlineExports ? try inlineExports() : []
            let def: CT.TypeDef
            if try takeLeft() {
                let keywordLocation = self.location()
                switch try p.peekKeyword() {
                case "func":
                    try p.consume()
                    def = .func(try funcType())
                case "component":
                    try p.consume()
                    def = .component(try typeDecls(.component))
                case "instance":
                    try p.consume()
                    def = .instance(try typeDecls(.instance))
                case "resource":
                    try p.consume()
                    try expectLeft()
                    try expectKeyword("rep")
                    let rep = try coreValueType()
                    try expectRight()
                    var dtor: CT.ItemRef?
                    if try takeLeft() {
                        try expectKeyword("dtor")
                        try expectLeft()
                        try expectKeyword("func")
                        dtor = try itemRefBody(.coreFunc, core: true)
                        try expectRight()
                        try expectRight()
                    }
                    def = .resource(rep: rep, dtor: dtor)
                default:
                    _ = keywordLocation
                    def = .defined(try nonPrimitiveDefinedType())
                }
                try expectRight()
            } else {
                def = .defined(.primitive(try primitive()))
            }
            return CT.TypeField(id: id, nameAnnotation: name, exports: exports, def: def, location: location)
        }

        // MARK: - Value types

        static let primitives: [String: UInt8] = [
            "bool": 0x7F, "s8": 0x7E, "u8": 0x7D, "s16": 0x7C, "u16": 0x7B, "s32": 0x7A, "u32": 0x79,
            "s64": 0x78, "u64": 0x77, "f32": 0x76, "float32": 0x76, "f64": 0x75, "float64": 0x75,
            "char": 0x74, "string": 0x73, "error-context": 0x64,
        ]

        static let definedTypeKeywords: Set<String> = [
            "record", "variant", "list", "map", "tuple", "flags", "enum", "option", "result", "own", "borrow",
        ]

        private mutating func primitive() throws(WatParserError) -> UInt8 {
            let location = location()
            guard let keyword = try p.peekKeyword(), let byte = Self.primitives[keyword] else {
                throw WatParserError("expected a primitive value type", location: location)
            }
            try p.consume()
            return byte
        }

        /// Whether a component value type is next.
        private func peekValType() throws(WatParserError) -> Bool {
            let tokens = try ahead(2)
            guard let first = tokens.first else { return false }
            switch first {
            case .index: return true
            case .keyword(let k): return Self.primitives[k] != nil
            case .leftParen:
                if tokens.count == 2, case .keyword(let k) = tokens[1] { return Self.definedTypeKeywords.contains(k) }
                return false
            default: return false
            }
        }

        private mutating func optionalValType() throws(WatParserError) -> CT.ValType? {
            try peekValType() ? try valType() : nil
        }

        mutating func valType() throws(WatParserError) -> CT.ValType {
            if try peekIndex() { return .ref(try index()) }
            return .inline(try inlineValType())
        }

        private mutating func inlineValType() throws(WatParserError) -> CT.DefinedType {
            if try takeLeft() {
                let type = try nonPrimitiveDefinedType()
                try expectRight()
                return type
            }
            return .primitive(try primitive())
        }

        /// The inside of `(record ...)`, `(list ...)`, ...
        private mutating func nonPrimitiveDefinedType() throws(WatParserError) -> CT.DefinedType {
            try enter()
            let location = location()
            switch try p.expectKeyword() {
            case "record": return try record()
            case "variant": return try variant()
            case "list":
                let element = try valType()
                if let count = try p.takeUnsignedInt(UInt32.self) {
                    return .fixedSizeList(element, count)
                }
                return .list(element)
            case "map":
                let key = try valType()
                return .map(key, try valType())
            case "tuple": return try tuple()
            case "flags": return .flags(try names())
            case "enum": return .enum(try names())
            case "option":
                return .option(try valType())
            case "result":
                let ok = try optionalValType()
                var error: CT.ValType?
                if try takeLeft() {
                    try expectKeyword("error")
                    error = try valType()
                    try expectRight()
                }
                return .result(ok: ok, error: error)
            case "own": return .own(try index())
            case "borrow": return .borrow(try index())
            case "stream": return .stream(try optionalValType())
            case "future": return .future(try optionalValType())
            default:
                throw WatParserError("expected a component defined type", location: location)
            }
        }

        @inline(never)
        private mutating func record() throws(WatParserError) -> CT.DefinedType {
            var fields: [(String, CT.ValType)] = []
            while try takeLeft() {
                try expectKeyword("field")
                let name = try string()
                fields.append((name, try valType()))
                try expectRight()
            }
            return .record(fields)
        }

        @inline(never)
        private mutating func variant() throws(WatParserError) -> CT.DefinedType {
            var cases: [CT.VariantCase] = []
            while try takeLeft() {
                try expectKeyword("case")
                let id = try p.takeId()
                let name = try string()
                let type = try optionalValType()
                var refines: CT.Refinement?
                if try !p.isEndOfParen() {
                    try expectLeft()
                    try expectKeyword("refines")
                    refines = .index(try index())
                    try expectRight()
                }
                cases.append(CT.VariantCase(id: id, name: name, type: type, refines: refines))
                try expectRight()
            }
            return .variant(cases)
        }

        @inline(never)
        private mutating func tuple() throws(WatParserError) -> CT.DefinedType {
            var fields: [CT.ValType] = []
            while try !p.isEndOfParen() { fields.append(try valType()) }
            return .tuple(fields)
        }

        @inline(never)
        private mutating func names() throws(WatParserError) -> [String] {
            var names: [String] = []
            while try !p.isEndOfParen() { names.append(try string()) }
            return names
        }

        /// `async? (param "name" type)* (result type)?`
        private mutating func funcType() throws(WatParserError) -> CT.FuncType {
            let isAsync = try p.takeKeyword("async")
            var params: [(String, CT.ValType)] = []
            while try peek2("param") {
                try expectLeft()
                try expectKeyword("param")
                let name = try string()
                params.append((name, try valType()))
                try expectRight()
            }
            var result: CT.ValType?
            if try peek2("result") {
                try expectLeft()
                try expectKeyword("result")
                result = try valType()
                try expectRight()
            }
            return CT.FuncType(isAsync: isAsync, params: params, result: result)
        }

        // MARK: - Item references

        /// After the kind keyword: `idx "name"*` (one name at most for a core item).
        private mutating func itemRefBody(_ ns: CT.Namespace, core: Bool) throws(WatParserError) -> CT.ItemRef {
            let idx = try index()
            var names: [String] = []
            if core {
                if let name = try p.takeString() { names.append(name) }
            } else {
                while try !p.isEndOfParen() { names.append(try string()) }
            }
            return CT.ItemRef(ns: ns, idx: idx, exportNames: names)
        }

        /// `(keyword idx "name"*)`
        private mutating func parenItemRef(_ ns: CT.Namespace, keyword: String, core: Bool) throws(WatParserError) -> CT.ItemRef {
            try expectLeft()
            try expectKeyword(keyword)
            let ref = try itemRefBody(ns, core: core)
            try expectRight()
            return ref
        }

        /// `idx` or `(keyword idx "name"*)`
        private mutating func indexOrRef(_ ns: CT.Namespace, keyword: String, core: Bool = false) throws(WatParserError) -> CT.ItemRef {
            if try peekIndex() { return CT.ItemRef(ns: ns, idx: try index()) }
            return try parenItemRef(ns, keyword: keyword, core: core)
        }

        // MARK: - Functions

        private mutating func function(location: Location) throws(WatParserError) -> CT.Func {
            let (id, name) = try idAndName()
            let exports = try inlineExports()
            let kind: CT.FuncKind
            if let importName = try inlineImport() {
                kind = .import(name: importName, type: try funcTypeUse())
            } else if try peek2("alias") {
                try expectLeft()
                try expectKeyword("alias")
                try expectKeyword("export")
                let instance = try index()
                kind = .alias(instance: instance, name: try string())
                try expectRight()
            } else {
                let type = try funcTypeUse()
                try expectLeft()
                try expectKeyword("canon")
                let info = try canonLift()
                try expectRight()
                kind = .lift(type: type, info: info)
            }
            return CT.Func(id: id, nameAnnotation: name, exports: exports, kind: kind, location: location)
        }

        private mutating func funcTypeUse() throws(WatParserError) -> CT.TypeUse<CT.FuncType> {
            if try peekItemRef(["type"]) {
                return .ref(try parenItemRef(.type, keyword: "type", core: false))
            }
            return .inline(try funcType())
        }

        /// `lift (core func ...) opts`
        private mutating func canonLift() throws(WatParserError) -> CT.CanonLift {
            try expectKeyword("lift")
            try expectLeft()
            try expectKeyword("core")
            try expectKeyword("func")
            let coreFunc = try itemRefBody(.coreFunc, core: true)
            try expectRight()
            return CT.CanonLift(coreFunc: coreFunc, opts: try canonOpts())
        }

        private mutating func coreFunc(location: Location) throws(WatParserError) -> CT.CoreFunc {
            let (id, name) = try idAndName()
            try expectLeft()
            let kind: CT.CoreFuncKind
            let keywordLocation = self.location()
            switch try p.expectKeyword() {
            case "canon":
                kind = .canon(try canonCore())
            case "alias":
                try expectKeyword("core")
                try expectKeyword("export")
                let instance = try index()
                kind = .alias(instance: instance, name: try string())
            default:
                throw WatParserError("expected `canon` or `alias`", location: keywordLocation)
            }
            try expectRight()
            return CT.CoreFunc(id: id, nameAnnotation: name, kind: kind, location: location)
        }

        /// After `canon`.
        private mutating func canonicalFunc() throws(WatParserError) -> CT.CanonicalFunc {
            if try p.peekKeyword() == "lift" {
                let info = try canonLift()
                try expectLeft()
                try expectKeyword("func")
                let (id, name) = try idAndName()
                let type = try funcTypeUse()
                try expectRight()
                return CT.CanonicalFunc(id: id, nameAnnotation: name, kind: .lift(type: type, info: info))
            }
            let core = try canonCore()
            try expectLeft()
            try expectKeyword("core")
            try expectKeyword("func")
            let (id, name) = try idAndName()
            try expectRight()
            return CT.CanonicalFunc(id: id, nameAnnotation: name, kind: .core(core))
        }

        /// A canonical built-in defining a core function, after `canon`.
        private mutating func canonCore() throws(WatParserError) -> CT.CanonCore {
            let location = location()
            let keyword = try p.expectKeyword()
            func op(_ opcode: UInt8, _ operands: [CT.CanonOperand] = []) -> CT.CanonCore {
                CT.CanonCore(opcode: opcode, operands: operands)
            }
            switch keyword {
            case "lower":
                try expectLeft()
                try expectKeyword("func")
                let function = try itemRefBody(.func, core: false)
                try expectRight()
                return op(0x01, [.byte(0x00), .funcRef(function), .opts(try canonOpts())])
            case "resource.new": return op(0x02, [.type(try index())])
            case "resource.drop":
                let type = try index()
                return op(try p.takeKeyword("async") ? 0x07 : 0x03, [.type(type)])
            case "resource.rep": return op(0x04, [.type(try index())])
            case "thread.spawn-ref": return op(0x40, [.coreType(try index())])
            case "thread.spawn-indirect":
                let type = try index()
                return op(0x41, [.coreType(type), .coreItem(try parenItemRef(.coreTable, keyword: "table", core: true))])
            case "thread.available_parallelism": return op(0x42)
            case "backpressure.inc": return op(0x24)
            case "backpressure.dec": return op(0x25)
            case "task.return":
                var result: CT.ValType?
                if try peek2("result") {
                    try expectLeft()
                    try expectKeyword("result")
                    result = try valType()
                    try expectRight()
                }
                return op(0x09, [.resultList(result), .opts(try canonOpts())])
            case "task.cancel": return op(0x05)
            case "context.get", "context.set":
                try expectKeyword("i32")
                return op(keyword == "context.get" ? 0x0A : 0x0B, [.byte(0x7F), .u32(try p.expectUnsignedInt(UInt32.self))])
            case "thread.yield": return op(0x0C, [.byte(try p.takeKeyword("cancellable") ? 1 : 0)])
            case "subtask.drop": return op(0x0D)
            case "subtask.cancel": return op(0x06, [.byte(try p.takeKeyword("async") ? 1 : 0)])
            case "stream.new": return op(0x0E, [.type(try index())])
            case "stream.read", "stream.write", "future.read", "future.write":
                let opcode: UInt8 = ["stream.read": 0x0F, "stream.write": 0x10, "future.read": 0x16, "future.write": 0x17][keyword]!
                let type = try index()
                return op(opcode, [.type(type), .opts(try canonOpts())])
            case "stream.cancel-read", "stream.cancel-write", "future.cancel-read", "future.cancel-write":
                let opcode: UInt8 = ["stream.cancel-read": 0x11, "stream.cancel-write": 0x12, "future.cancel-read": 0x18, "future.cancel-write": 0x19][keyword]!
                let type = try index()
                return op(opcode, [.type(type), .byte(try p.takeKeyword("async") ? 1 : 0)])
            case "stream.drop-readable": return op(0x13, [.type(try index())])
            case "stream.drop-writable": return op(0x14, [.type(try index())])
            case "future.new": return op(0x15, [.type(try index())])
            case "future.drop-readable": return op(0x1A, [.type(try index())])
            case "future.drop-writable": return op(0x1B, [.type(try index())])
            case "error-context.new": return op(0x1C, [.opts(try canonOpts())])
            case "error-context.debug-message": return op(0x1D, [.opts(try canonOpts())])
            case "error-context.drop": return op(0x1E)
            case "waitable-set.new": return op(0x1F)
            case "waitable-set.wait", "waitable-set.poll":
                let cancellable: UInt8 = try p.takeKeyword("cancellable") ? 1 : 0
                let memory = try parenItemRef(.coreMemory, keyword: "memory", core: true)
                return op(keyword == "waitable-set.wait" ? 0x20 : 0x21, [.byte(cancellable), .coreItem(memory)])
            case "waitable-set.drop": return op(0x22)
            case "waitable.join": return op(0x23)
            case "thread.index": return op(0x26)
            case "thread.new-indirect":
                let type = try index()
                return op(0x27, [.coreType(type), .coreItem(try parenItemRef(.coreTable, keyword: "table", core: true))])
            case "thread.switch-to": return op(0x28, [.byte(try p.takeKeyword("cancellable") ? 1 : 0)])
            case "thread.suspend": return op(0x29, [.byte(try p.takeKeyword("cancellable") ? 1 : 0)])
            case "thread.resume-later": return op(0x2A)
            case "thread.yield-to": return op(0x2B, [.byte(try p.takeKeyword("cancellable") ? 1 : 0)])
            default:
                throw WatParserError("unknown canonical built-in `\(keyword)`", location: location)
            }
        }

        private static let flagOptions: [String: UInt8] = [
            "string-encoding=utf8": 0x00, "string-encoding=utf16": 0x01, "string-encoding=latin1+utf16": 0x02,
            "async": 0x06, "gc": 0x09,
        ]

        private mutating func canonOpts() throws(WatParserError) -> [CT.CanonOpt] {
            var opts: [CT.CanonOpt] = []
            while true {
                if let keyword = try p.peekKeyword(), let flag = Self.flagOptions[keyword] {
                    try p.consume()
                    opts.append(.flag(flag))
                    continue
                }
                guard let keyword = try p.peekKeywordAfterLeftParen(),
                    ["memory", "realloc", "post-return", "callback", "core-type"].contains(keyword)
                else { break }
                try expectLeft()
                try p.consume()
                switch keyword {
                case "memory": opts.append(.memory(try itemRefBody(.coreMemory, core: true)))
                case "realloc": opts.append(.realloc(try indexOrRef(.coreFunc, keyword: "func", core: true)))
                case "post-return": opts.append(.postReturn(try indexOrRef(.coreFunc, keyword: "func", core: true)))
                case "callback": opts.append(.callback(try indexOrRef(.coreFunc, keyword: "func", core: true)))
                default: opts.append(.coreType(try indexOrRef(.coreType, keyword: "type", core: true)))
                }
                try expectRight()
            }
            return opts
        }

        private mutating func start() throws(WatParserError) -> CT.Start {
            let function = try index()
            var args: [CT.ItemRef] = []
            while try !p.isEndOfParen(), try !peek2("result") {
                args.append(try parenItemRef(.value, keyword: "value", core: false))
            }
            var results: [Name?] = []
            while try !p.isEndOfParen(), try peek2("result") {
                try expectLeft()
                try expectKeyword("result")
                try expectLeft()
                try expectKeyword("value")
                results.append(try p.takeId())
                try expectRight()
                try expectRight()
            }
            return CT.Start(function: function, args: args, results: results)
        }

        // MARK: - Core types

        private mutating func coreValueType() throws(WatParserError) -> ValueType {
            var watParser = WatParser(parser: p)
            let type = try watParser.valueType()
            p = watParser.parser
            return try type.resolve(Self.noTypeReferences)
        }

        static func noTypeReferences(_ use: Parser.IndexOrId) throws(WatParserError) -> Int {
            switch use {
            case .index(let n, _): return Int(n)
            case .id(_, let location):
                throw WatParserError("a core value type of a component cannot name a type", location: location)
            }
        }

        /// After `core type`.
        private mutating func coreType(location: Location) throws(WatParserError) -> CT.CoreType {
            let (id, name) = try idAndName()
            try expectLeft()
            let keywordLocation = self.location()
            let def: CT.CoreTypeDef
            switch try p.expectKeyword() {
            case "module": def = .module(try moduleTypeDecls())
            case "func": def = .func(try coreFuncSig())
            default: throw WatParserError("unsupported core type definition", location: keywordLocation)
            }
            try expectRight()
            return CT.CoreType(id: id, nameAnnotation: name, def: def, location: location)
        }

        /// `(param ...)* (result ...)*`
        private mutating func coreFuncSig() throws(WatParserError) -> CT.CoreFuncSig {
            let (params, _) = try p.parseParamList(mayHaveName: true) { parser throws(WatParserError) in
                var watParser = WatParser(parser: parser)
                let type = try watParser.valueType()
                parser = watParser.parser
                return type
            }
            let results = try p.parseResultList { parser throws(WatParserError) in
                var watParser = WatParser(parser: parser)
                let type = try watParser.valueType()
                parser = watParser.parser
                return type
            }
            do throws(WatParserError) {
                return CT.CoreFuncSig(
                    params: try params.map { t throws(WatParserError) in try t.resolve(Self.noTypeReferences) },
                    results: try results.map { t throws(WatParserError) in try t.resolve(Self.noTypeReferences) },
                    unresolved: nil)
            } catch {
                return CT.CoreFuncSig(params: [], results: [], unresolved: (params, results))
            }
        }

        private mutating func moduleTypeDecls() throws(WatParserError) -> [CT.ModuleTypeDecl] {
            try enter()
            var decls: [CT.ModuleTypeDecl] = []
            while try takeLeft() {
                let location = location()
                switch try p.expectKeyword() {
                case "type":
                    let (id, _) = try idAndName()
                    try expectLeft()
                    try expectKeyword("func")
                    decls.append(.type(id: id, sig: try coreFuncSig(), location: location))
                    try expectRight()
                case "alias":
                    try expectKeyword("outer")
                    let outer = try index()
                    let index = try index()
                    try expectLeft()
                    let kindLocation = self.location()
                    if try p.takeKeyword("core") {
                        throw WatParserError("expected type for outer alias", location: kindLocation)
                    }
                    try expectKeyword("type")
                    let (id, name) = try idAndName()
                    try expectRight()
                    decls.append(.alias(CT.Alias(id: id, nameAnnotation: name, target: .outer(outer: outer, index: index, kind: .coreType), location: location)))
                case "import":
                    let module = try string()
                    let name = try string()
                    decls.append(.import(module: module, name: name, sig: try coreItemSig()))
                case "export":
                    let name = try string()
                    decls.append(.export(name: name, sig: try coreItemSig()))
                default:
                    throw WatParserError("expected a module type declaration", location: location)
                }
                try expectRight()
            }
            return decls
        }

        /// `(func $id? typeuse)`, `(memory ...)`, ... of a module type's import or export.
        private mutating func coreItemSig() throws(WatParserError) -> CT.CoreItemSig {
            try expectLeft()
            let location = location()
            let keyword = try p.expectKeyword()
            _ = try idAndName()
            var watParser = WatParser(parser: p)
            let sig: CT.CoreItemSig
            switch keyword {
            case "func", "tag":
                var typeIndex: CT.Index?
                if try peek2("type") {
                    try expectLeft()
                    try expectKeyword("type")
                    typeIndex = try index()
                    try expectRight()
                }
                let inline = try coreFuncSig()
                let hasInline = !inline.params.isEmpty || !inline.results.isEmpty || inline.unresolved != nil
                sig =
                    keyword == "func"
                    ? .func(index: typeIndex, inline: hasInline ? inline : nil)
                    : .tag(index: typeIndex, inline: hasInline ? inline : nil)
                watParser = WatParser(parser: p)
            case "table": sig = .table(try watParser.tableType().resolve(Self.noTypeReferences))
            case "memory": sig = .memory(try watParser.memoryType())
            case "global": sig = .global(try watParser.globalType().resolve(Self.noTypeReferences))
            default: throw WatParserError("expected a core item signature", location: location)
            }
            p = watParser.parser
            try expectRight()
            return sig
        }
    }
#endif
