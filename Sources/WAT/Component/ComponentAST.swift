#if ComponentModel
    import WasmParser
    import WasmTypes

    /// The component model text format, as `wast` 244 reads it: parsed into these types, expanded
    /// (`ComponentExpand.swift`), resolved (`ComponentResolve.swift`), then encoded
    /// (`ComponentBinary.swift`) to the same bytes as `wasm-tools`.
    enum CT {
        /// An index or an identifier; every one is a number once resolved.
        enum Index {
            case num(UInt32, Location)
            case id(Name)

            var location: Location {
                switch self {
                case .num(_, let location): return location
                case .id(let name): return name.location
                }
            }

            /// The resolved index.
            var number: UInt32 {
                guard case .num(let n, _) = self else { fatalError("unresolved index") }
                return n
            }

            init(_ indexOrId: Parser.IndexOrId) {
                switch indexOrId {
                case .index(let n, let location): self = .num(n, location)
                case .id(let name, _): self = .id(name)
                }
            }
        }

        /// The index spaces of a component.
        enum Namespace: Hashable {
            case coreFunc, coreTable, coreMemory, coreGlobal, coreTag, coreType, coreModule, coreInstance
            case `func`, value, type, component, instance
        }

        /// `(kind idx "name"*)`: an item, or one exported by an instance (for a core item, by a core
        /// instance, with one name at most).
        struct ItemRef {
            var ns: Namespace
            var idx: Index
            var exportNames: [String] = []
        }

        indirect enum TypeUse<T> {
            case ref(ItemRef)
            case inline(T)
        }

        indirect enum ValType {
            case ref(Index)
            case inline(DefinedType)
        }

        struct VariantCase {
            var id: Name?
            var name: String
            var type: ValType?
            var refines: Refinement?
        }

        enum Refinement {
            case index(Index)
            case resolved(UInt32)
        }

        indirect enum DefinedType {
            /// A primitive value type, as the byte that encodes it.
            case primitive(UInt8)
            case record([(String, ValType)])
            case variant([VariantCase])
            case list(ValType)
            case fixedSizeList(ValType, UInt32)
            case map(ValType, ValType)
            case tuple([ValType])
            case flags([String])
            case `enum`([String])
            case option(ValType)
            case result(ok: ValType?, error: ValType?)
            case own(Index)
            case borrow(Index)
            case stream(ValType?)
            case future(ValType?)

            var isPrimitive: Bool {
                if case .primitive = self { return true }
                return false
            }
        }

        struct FuncType {
            var isAsync: Bool
            var params: [(String, ValType)]
            var result: ValType?
        }

        indirect enum TypeDef {
            case defined(DefinedType)
            case `func`(FuncType)
            case component([TypeDecl])
            case instance([TypeDecl])
            case resource(rep: ValueType, dtor: ItemRef?)
        }

        struct TypeField {
            var id: Name?
            var nameAnnotation: String?
            var exports: [String]
            var def: TypeDef
            var location: Location
        }

        /// A declaration of a component type or, without imports, of an instance type.
        indirect enum TypeDecl {
            case coreType(CoreType)
            case type(TypeField)
            case alias(Alias)
            case `import`(Import)
            case export(name: String, item: ItemSig)
        }

        struct CoreFuncSig {
            var params: [ValueType]
            var results: [ValueType]
            /// The types, when one names a core type: they are resolved with the rest of the
            /// component.
            var unresolved: (params: [WatParser.UnresolvedType<ValueType>], results: [WatParser.UnresolvedType<ValueType>])?
        }

        enum CoreTypeDef {
            case `func`(CoreFuncSig)
            case module([ModuleTypeDecl])
        }

        struct CoreType {
            var id: Name?
            var nameAnnotation: String?
            var def: CoreTypeDef
            var location: Location
        }

        /// What a module type imports or exports.
        enum CoreItemSig {
            /// A function or tag: its type by index, or written out.
            case `func`(index: Index?, inline: CoreFuncSig?)
            case tag(index: Index?, inline: CoreFuncSig?)
            case table(TableType)
            case memory(MemoryType)
            case global(GlobalType)
        }

        enum ModuleTypeDecl {
            case type(id: Name?, sig: CoreFuncSig, location: Location)
            case alias(Alias)
            case `import`(module: String, name: String, sig: CoreItemSig)
            case export(name: String, sig: CoreItemSig)
        }

        enum TypeBounds {
            case eq(Index)
            case subResource
        }

        indirect enum ItemSigKind {
            case coreModule(TypeUse<[ModuleTypeDecl]>)
            case `func`(TypeUse<FuncType>)
            case component(TypeUse<[TypeDecl]>)
            case instance(TypeUse<[TypeDecl]>)
            case value(ValType)
            case type(TypeBounds)

            var namespace: Namespace {
                switch self {
                case .coreModule: return .coreModule
                case .func: return .func
                case .component: return .component
                case .instance: return .instance
                case .value: return .value
                case .type: return .type
                }
            }
        }

        struct ItemSig {
            var id: Name?
            var nameAnnotation: String?
            var kind: ItemSigKind
        }

        struct Import {
            var name: String
            var item: ItemSig
        }

        struct Export {
            var id: Name?
            var debugName: String?
            var name: String
            var kind: ItemRef
            var type: ItemSig?
        }

        enum AliasTarget {
            case export(instance: Index, name: String, kind: Namespace)
            case coreExport(instance: Index, name: String, kind: Namespace)
            case outer(outer: Index, index: Index, kind: Namespace)

            var namespace: Namespace {
                switch self {
                case .export(_, _, let kind), .coreExport(_, _, let kind), .outer(_, _, let kind): return kind
                }
            }
        }

        struct Alias {
            var id: Name?
            var nameAnnotation: String?
            var target: AliasTarget
            var location: Location
        }

        enum CanonOpt {
            /// An option without an operand: a string encoding, `async` or `gc`.
            case flag(UInt8)
            case memory(ItemRef)
            case realloc(ItemRef)
            case postReturn(ItemRef)
            case callback(ItemRef)
            case coreType(ItemRef)
        }

        /// What a canonical built-in takes, in the order the binary format writes it.
        enum CanonOperand {
            case byte(UInt8)
            case u32(UInt32)
            /// A component type.
            case type(Index)
            /// A core type.
            case coreType(Index)
            case opts([CanonOpt])
            /// A core memory or table.
            case coreItem(ItemRef)
            /// A component function.
            case funcRef(ItemRef)
            case resultList(ValType?)
        }

        /// A canonical built-in defining a core function: `canon lower`, `canon resource.new`, ...
        struct CanonCore {
            var opcode: UInt8
            var operands: [CanonOperand]
        }

        struct CanonLift {
            var coreFunc: ItemRef
            var opts: [CanonOpt]
        }

        enum CanonicalFuncKind {
            case lift(type: TypeUse<FuncType>, info: CanonLift)
            case core(CanonCore)
        }

        struct CanonicalFunc {
            var id: Name?
            var nameAnnotation: String?
            var kind: CanonicalFuncKind
        }

        enum CoreFuncKind {
            case canon(CanonCore)
            case alias(instance: Index, name: String)
        }

        struct CoreFunc {
            var id: Name?
            var nameAnnotation: String?
            var kind: CoreFuncKind
            var location: Location
        }

        enum FuncKind {
            case `import`(name: String, type: TypeUse<FuncType>)
            case lift(type: TypeUse<FuncType>, info: CanonLift)
            case alias(instance: Index, name: String)
        }

        struct Func {
            var id: Name?
            var nameAnnotation: String?
            var exports: [String]
            var kind: FuncKind
            var location: Location
        }

        enum InstantiationArg {
            case item(ItemRef)
            case bundle([Export], Location)
        }

        enum InstanceKind {
            case `import`(name: String, type: TypeUse<[TypeDecl]>)
            case instantiate(component: ItemRef, args: [(String, InstantiationArg)])
            case bundle([Export])
        }

        struct Instance {
            var id: Name?
            var nameAnnotation: String?
            var exports: [String]
            var kind: InstanceKind
            var location: Location
        }

        struct CoreInstanceExport {
            var name: String
            var item: ItemRef
        }

        enum CoreInstantiationArg {
            case instance(ItemRef)
            case bundle([CoreInstanceExport], Location)
        }

        enum CoreInstanceKind {
            case instantiate(module: ItemRef, args: [(String, CoreInstantiationArg)])
            case bundle([CoreInstanceExport])
        }

        struct CoreInstance {
            var id: Name?
            var nameAnnotation: String?
            var kind: CoreInstanceKind
        }

        enum CoreModuleKind {
            case `import`(name: String, type: TypeUse<[ModuleTypeDecl]>)
            case inline(Wat)
        }

        struct CoreModule {
            var id: Name?
            var nameAnnotation: String?
            var exports: [String]
            var kind: CoreModuleKind
            var location: Location
        }

        indirect enum NestedComponentKind {
            case `import`(name: String, type: TypeUse<[TypeDecl]>)
            case inline([Field])
        }

        struct NestedComponent {
            var id: Name?
            var nameAnnotation: String?
            var exports: [String]
            var kind: NestedComponentKind
            var location: Location
        }

        struct Start {
            var function: Index
            var args: [ItemRef]
            var results: [Name?]
        }

        indirect enum Field {
            case coreModule(CoreModule)
            case coreInstance(CoreInstance)
            case coreType(CoreType)
            case component(NestedComponent)
            case instance(Instance)
            case alias(Alias)
            case type(TypeField)
            case canonicalFunc(CanonicalFunc)
            case coreFunc(CoreFunc)
            case `func`(Func)
            case start(Start)
            case `import`(Import)
            case export(Export)
            case custom(name: String, content: [UInt8])
        }
    }

    extension Name {
        /// An identifier `wast` makes up for an item that has none, which no `$id` can spell.
        static func gensym(_ n: Int, location: Location) -> Name {
            Name(value: "\u{0}gensym\(n)", location: location)
        }

        var isGensym: Bool { !value.hasPrefix("$") }
    }
#endif
