#if ComponentModel
    import WasmParser
    import WasmTypes

    extension CT.Namespace {
        var description: String {
            switch self {
            case .coreFunc: return "core func"
            case .coreTable: return "core table"
            case .coreMemory: return "core memory"
            case .coreGlobal: return "core global"
            case .coreTag: return "core tag"
            case .coreType: return "core type"
            case .coreModule: return "core module"
            case .coreInstance: return "core instance"
            case .func: return "func"
            case .value: return "value"
            case .type: return "type"
            case .component: return "component"
            case .instance: return "instance"
            }
        }
    }

    extension CT {
        /// The identifiers of one index space.
        struct Names {
            var names: [String: UInt32] = [:]
            var count: UInt32 = 0

            mutating func register(_ id: Name?, _ description: String) throws(WatParserError) -> UInt32 {
                let index = count
                count += 1
                if let id {
                    if names.updateValue(index, forKey: id.value) != nil {
                        throw WatParserError("duplicate \(description) identifier", location: id.location)
                    }
                }
                return index
            }

            func resolve(_ idx: inout Index, _ description: String) throws(WatParserError) -> UInt32 {
                switch idx {
                case .num(let n, _): return n
                case .id(let id):
                    guard let n = names[id.value] else {
                        throw WatParserError("unknown \(description): failed to find name `\(id.value)`", location: id.location)
                    }
                    idx = .num(n, id.location)
                    return n
                }
            }
        }

        /// The index spaces of a component, or of a component, instance or module type.
        struct ScopeState {
            var id: Name?
            var spaces: [Namespace: Names] = [:]

            mutating func register(_ ns: Namespace, _ id: Name?) throws(WatParserError) -> UInt32 {
                try spaces[ns, default: Names()].register(id, ns.description)
            }

            func resolve(_ ns: Namespace, _ idx: inout Index) throws(WatParserError) -> UInt32 {
                try (spaces[ns] ?? Names()).resolve(&idx, ns.description)
            }

            mutating func registerAlias(_ alias: Alias) throws(WatParserError) -> UInt32 {
                try register(alias.target.namespace, alias.id)
            }

            mutating func registerItemSig(_ sig: ItemSig) throws(WatParserError) -> UInt32 {
                try register(sig.kind.namespace, sig.id)
            }

            mutating func register(_ field: Field) throws(WatParserError) {
                switch field {
                case .coreModule(let m): _ = try register(.coreModule, m.id)
                case .coreInstance(let i): _ = try register(.coreInstance, i.id)
                case .coreType(let t):
                    // A function type is registered as it is resolved.
                    if case .module = t.def { _ = try register(.coreType, t.id) }
                case .component(let c): _ = try register(.component, c.id)
                case .instance(let i): _ = try register(.instance, i.id)
                case .alias(let a): _ = try registerAlias(a)
                case .type(let t): _ = try register(.type, t.id)
                case .canonicalFunc(let f):
                    switch f.kind {
                    case .lift: _ = try register(.func, f.id)
                    case .core: _ = try register(.coreFunc, f.id)
                    }
                case .start(let s):
                    for result in s.results { _ = try register(.value, result) }
                case .import(let i): _ = try registerItemSig(i.item)
                case .export(let e): _ = try register(e.kind.ns, e.id)
                case .coreFunc, .func:
                    fatalError("should be expanded already")
                case .custom:
                    break
                }
            }
        }

        /// Turns identifiers into indices, as `wast`'s `resolve.rs` does. An item of an enclosing
        /// component, or one an instance exports, gets an alias of its own, inserted before the
        /// item that refers to it.
        final class Resolver {
            var stack: [ScopeState] = []
            var aliasesToInsert: [Alias] = []

            var current: ScopeState {
                get { stack[stack.count - 1] }
                _modify { yield &stack[stack.count - 1] }
            }

            func resolveComponent(id: Name?, _ fields: inout [Field]) throws(WatParserError) {
                stack.append(ScopeState(id: id))
                try resolvePrependingAliases(
                    &fields,
                    resolve: { (resolver, field) throws(WatParserError) in
                        // Nested components recurse through here, so the frames they go through
                        // stay small: other fields are resolved in a frame of their own.
                        if case .component(let c) = field {
                            field = .component(try resolver.nestedComponent(c))
                        } else {
                            try resolver.field(&field)
                        }
                    },
                    register: { (state, field) throws(WatParserError) in try state.register(field) },
                    fromAlias: { .alias($0) })
                stack.removeLast()
            }

            private func resolvePrependingAliases<T>(
                _ items: inout [T],
                resolve: (Resolver, inout T) throws(WatParserError) -> Void,
                register: (inout ScopeState, T) throws(WatParserError) -> Void,
                fromAlias: (Alias) -> T
            ) throws(WatParserError) {
                precondition(aliasesToInsert.isEmpty)
                var i = 0
                while i < items.count {
                    try resolve(self, &items[i])
                    let amount = aliasesToInsert.count
                    items.insert(contentsOf: aliasesToInsert.map(fromAlias), at: i)
                    aliasesToInsert.removeAll()
                    i += amount
                    try register(&stack[stack.count - 1], items[i])
                    i += 1
                }
            }

            @inline(never)
            private func nestedComponent(_ component: NestedComponent) throws(WatParserError) -> NestedComponent {
                var c = component
                guard case .inline(var fields) = c.kind else { fatalError("should be expanded already") }
                c.kind = .inline([])
                try resolveComponent(id: c.id, &fields)
                c.kind = .inline(fields)
                return c
            }

            @inline(never)
            private func field(_ field: inout Field) throws(WatParserError) {
                switch field {
                case .coreModule:
                    break  // resolved as it was parsed
                case .coreInstance(var i):
                    switch i.kind {
                    case .instantiate(var module, var args):
                        try componentItemRef(&module)
                        for n in args.indices {
                            guard case .instance(var ref) = args[n].1 else { fatalError("should be expanded already") }
                            try coreItemRef(&ref)
                            args[n].1 = .instance(ref)
                        }
                        i.kind = .instantiate(module: module, args: args)
                    case .bundle(var exports):
                        for n in exports.indices { try coreItemRef(&exports[n].item) }
                        i.kind = .bundle(exports)
                    }
                    field = .coreInstance(i)
                case .coreType(var t):
                    try coreType(&t)
                    field = .coreType(t)
                case .component:
                    fatalError("resolved by nestedComponent")
                case .instance(var i):
                    switch i.kind {
                    case .instantiate(var component, var args):
                        try componentItemRef(&component)
                        for n in args.indices {
                            guard case .item(var ref) = args[n].1 else { fatalError("should be expanded already") }
                            try componentItemRef(&ref)
                            args[n].1 = .item(ref)
                        }
                        i.kind = .instantiate(component: component, args: args)
                    case .bundle(var exports):
                        for n in exports.indices { try componentItemRef(&exports[n].kind) }
                        i.kind = .bundle(exports)
                    case .import:
                        fatalError("should be expanded already")
                    }
                    field = .instance(i)
                case .alias(var a):
                    try alias(&a)
                    field = .alias(a)
                case .type(var t):
                    try type(&t)
                    field = .type(t)
                case .canonicalFunc(var f):
                    switch f.kind {
                    case .lift(var type, var info):
                        guard case .ref(var ref) = type else { fatalError("should be expanded already") }
                        try componentItemRef(&ref)
                        type = .ref(ref)
                        try coreItemRef(&info.coreFunc)
                        try canonOpts(&info.opts)
                        f.kind = .lift(type: type, info: info)
                    case .core(var core):
                        for n in core.operands.indices {
                            switch core.operands[n] {
                            case .byte, .u32: break
                            case .type(var idx):
                                _ = try resolveNs(&idx, .type)
                                core.operands[n] = .type(idx)
                            case .coreType(var idx):
                                _ = try resolveNs(&idx, .coreType)
                                core.operands[n] = .coreType(idx)
                            case .opts(var opts):
                                try canonOpts(&opts)
                                core.operands[n] = .opts(opts)
                            case .coreItem(var ref):
                                try coreItemRef(&ref)
                                core.operands[n] = .coreItem(ref)
                            case .funcRef(var ref):
                                try componentItemRef(&ref)
                                core.operands[n] = .funcRef(ref)
                            case .resultList(var type):
                                if var t = type {
                                    try valType(&t)
                                    type = t
                                }
                                core.operands[n] = .resultList(type)
                            }
                        }
                        f.kind = .core(core)
                    }
                    field = .canonicalFunc(f)
                case .start(var s):
                    _ = try resolveNs(&s.function, .func)
                    for n in s.args.indices { try componentItemRef(&s.args[n]) }
                    field = .start(s)
                case .import(var i):
                    try itemSig(&i.item)
                    field = .import(i)
                case .export(var e):
                    if var sig = e.type {
                        try itemSig(&sig)
                        e.type = sig
                    }
                    try componentItemRef(&e.kind)
                    field = .export(e)
                case .coreFunc, .func:
                    fatalError("should be expanded already")
                case .custom:
                    break
                }
            }

            private func canonOpts(_ opts: inout [CanonOpt]) throws(WatParserError) {
                for n in opts.indices {
                    switch opts[n] {
                    case .flag: break
                    case .memory(var r):
                        try coreItemRef(&r)
                        opts[n] = .memory(r)
                    case .realloc(var r):
                        try coreItemRef(&r)
                        opts[n] = .realloc(r)
                    case .postReturn(var r):
                        try coreItemRef(&r)
                        opts[n] = .postReturn(r)
                    case .callback(var r):
                        try coreItemRef(&r)
                        opts[n] = .callback(r)
                    case .coreType(var r):
                        try coreItemRef(&r)
                        opts[n] = .coreType(r)
                    }
                }
            }

            private func itemSig(_ sig: inout ItemSig) throws(WatParserError) {
                switch sig.kind {
                case .coreModule(.ref(var ref)):
                    try coreItemRef(&ref)
                    sig.kind = .coreModule(.ref(ref))
                case .func(.ref(var ref)):
                    try componentItemRef(&ref)
                    sig.kind = .func(.ref(ref))
                case .component(.ref(var ref)):
                    try componentItemRef(&ref)
                    sig.kind = .component(.ref(ref))
                case .instance(.ref(var ref)):
                    try componentItemRef(&ref)
                    sig.kind = .instance(.ref(ref))
                case .value(var type):
                    try valType(&type)
                    sig.kind = .value(type)
                case .type(.eq(var idx)):
                    _ = try resolveNs(&idx, .type)
                    sig.kind = .type(.eq(idx))
                case .type(.subResource):
                    break
                case .coreModule(.inline), .func(.inline), .component(.inline), .instance(.inline):
                    fatalError("inline type-use should be expanded by now")
                }
            }

            private func outerAlias(_ outer: inout Index, _ index: inout Index, _ kind: Namespace, location: Location) throws(WatParserError) {
                if case .num = outer, case .num = index { return }
                let depth: UInt32
                switch outer {
                case .id(let id):
                    var d = 0
                    for state in stack.reversed() {
                        if state.id?.value == id.value { break }
                        d += 1
                    }
                    if d == stack.count {
                        throw WatParserError("outer component `\(id.value.dropFirst())` not found", location: location)
                    }
                    depth = UInt32(d)
                case .num(let n, _):
                    depth = n
                }
                if Int(depth) >= stack.count {
                    throw WatParserError("outer count of `\(depth)` is too large", location: location)
                }
                outer = .num(depth, location)
                _ = try stack[stack.count - 1 - Int(depth)].resolve(kind, &index)
            }

            private func alias(_ alias: inout Alias) throws(WatParserError) {
                switch alias.target {
                case .export(var instance, let name, let kind):
                    _ = try resolveNs(&instance, .instance)
                    alias.target = .export(instance: instance, name: name, kind: kind)
                case .coreExport(var instance, let name, let kind):
                    _ = try resolveNs(&instance, .coreInstance)
                    alias.target = .coreExport(instance: instance, name: name, kind: kind)
                case .outer(var outer, var index, let kind):
                    try outerAlias(&outer, &index, kind, location: alias.location)
                    alias.target = .outer(outer: outer, index: index, kind: kind)
                }
            }

            private func definedType(_ type: inout DefinedType) throws(WatParserError) {
                switch type {
                case .primitive, .flags, .enum: break
                case .record(var fields):
                    for n in fields.indices { try valType(&fields[n].1) }
                    type = .record(fields)
                case .variant(var cases):
                    var names = Names()
                    for n in cases.indices {
                        let index = try names.register(cases[n].id, "variant case")
                        if var t = cases[n].type {
                            try valType(&t)
                            cases[n].type = t
                        }
                        if case .index(var idx) = cases[n].refines {
                            let resolved = try names.resolve(&idx, "variant case")
                            if resolved == index {
                                throw WatParserError("variant case cannot refine itself", location: idx.location)
                            }
                            cases[n].refines = .resolved(resolved)
                        }
                    }
                    type = .variant(cases)
                case .list(var t):
                    try valType(&t)
                    type = .list(t)
                case .fixedSizeList(var t, let count):
                    try valType(&t)
                    type = .fixedSizeList(t, count)
                case .map(var k, var v):
                    try valType(&k)
                    try valType(&v)
                    type = .map(k, v)
                case .tuple(var fields):
                    for n in fields.indices { try valType(&fields[n]) }
                    type = .tuple(fields)
                case .option(var t):
                    try valType(&t)
                    type = .option(t)
                case .result(var ok, var error):
                    if var t = ok {
                        try valType(&t)
                        ok = t
                    }
                    if var t = error {
                        try valType(&t)
                        error = t
                    }
                    type = .result(ok: ok, error: error)
                case .own(var idx):
                    _ = try resolveNs(&idx, .type)
                    type = .own(idx)
                case .borrow(var idx):
                    _ = try resolveNs(&idx, .type)
                    type = .borrow(idx)
                case .stream(var t):
                    if var e = t {
                        try valType(&e)
                        t = e
                    }
                    type = .stream(t)
                case .future(var t):
                    if var e = t {
                        try valType(&e)
                        t = e
                    }
                    type = .future(t)
                }
            }

            private func valType(_ type: inout ValType) throws(WatParserError) {
                switch type {
                case .ref(var idx):
                    _ = try resolveNs(&idx, .type)
                    type = .ref(idx)
                case .inline(let defined):
                    guard defined.isPrimitive else { fatalError("should be expanded by now") }
                }
            }

            /// Resolves the types of `sig` that name a core type of the current scope.
            private func coreFuncSig(_ sig: inout CoreFuncSig) throws(WatParserError) {
                guard let (params, results) = sig.unresolved else { return }
                let state = current
                func resolveIndex(_ use: Parser.IndexOrId) throws(WatParserError) -> Int {
                    var idx = Index(use)
                    return Int(try state.resolve(.coreType, &idx))
                }
                sig.params = try params.map { t throws(WatParserError) in try t.resolve(resolveIndex) }
                sig.results = try results.map { t throws(WatParserError) in try t.resolve(resolveIndex) }
                sig.unresolved = nil
            }

            private func coreType(_ t: inout CoreType) throws(WatParserError) {
                switch t.def {
                case .func(var sig):
                    _ = try current.register(.coreType, t.id)
                    try coreFuncSig(&sig)
                    t.def = .func(sig)
                case .module(var decls):
                    stack.append(ScopeState(id: t.id))
                    defer { stack.removeLast() }
                    try moduleType(&decls)
                    t.def = .module(decls)
                }
            }

            private func type(_ t: inout TypeField) throws(WatParserError) {
                switch t.def {
                case .defined(var d):
                    try definedType(&d)
                    t.def = .defined(d)
                case .func(var f):
                    for n in f.params.indices { try valType(&f.params[n].1) }
                    if var result = f.result {
                        try valType(&result)
                        f.result = result
                    }
                    t.def = .func(f)
                case .component(var decls):
                    stack.append(ScopeState(id: t.id))
                    defer { stack.removeLast() }
                    try typeDecls(&decls)
                    t.def = .component(decls)
                case .instance(var decls):
                    stack.append(ScopeState(id: t.id))
                    defer { stack.removeLast() }
                    try typeDecls(&decls)
                    t.def = .instance(decls)
                case .resource(let rep, var dtor):
                    if var d = dtor {
                        try coreItemRef(&d)
                        dtor = d
                    }
                    t.def = .resource(rep: rep, dtor: dtor)
                }
            }

            private func typeDecls(_ decls: inout [TypeDecl]) throws(WatParserError) {
                try resolvePrependingAliases(
                    &decls,
                    resolve: { (resolver, decl) throws(WatParserError) in
                        switch decl {
                        case .alias(var a):
                            try resolver.alias(&a)
                            decl = .alias(a)
                        case .coreType(var t):
                            try resolver.coreType(&t)
                            decl = .coreType(t)
                        case .type(var t):
                            try resolver.type(&t)
                            decl = .type(t)
                        case .import(var i):
                            try resolver.itemSig(&i.item)
                            decl = .import(i)
                        case .export(let name, var item):
                            try resolver.itemSig(&item)
                            decl = .export(name: name, item: item)
                        }
                    },
                    register: { (state, decl) throws(WatParserError) in
                        switch decl {
                        case .alias(let a): _ = try state.registerAlias(a)
                        case .coreType(let t): _ = try state.register(.coreType, t.id)
                        case .type(let t): _ = try state.register(.type, t.id)
                        case .import(let i): _ = try state.registerItemSig(i.item)
                        case .export(_, let item): _ = try state.registerItemSig(item)
                        }
                    },
                    fromAlias: { .alias($0) })
            }

            private func moduleType(_ decls: inout [ModuleTypeDecl]) throws(WatParserError) {
                func sig(_ resolver: Resolver, _ sig: CoreItemSig) throws(WatParserError) -> CoreItemSig {
                    switch sig {
                    case .func(var index?, let inline):
                        _ = try resolver.current.resolve(.coreType, &index)
                        return .func(index: index, inline: inline)
                    case .tag(var index?, let inline):
                        _ = try resolver.current.resolve(.coreType, &index)
                        return .tag(index: index, inline: inline)
                    default:
                        return sig
                    }
                }
                try resolvePrependingAliases(
                    &decls,
                    resolve: { (resolver, decl) throws(WatParserError) in
                        switch decl {
                        case .alias(var a):
                            try resolver.alias(&a)
                            decl = .alias(a)
                        case .type(let id, var s, let location):
                            _ = try resolver.current.register(.coreType, id)
                            try resolver.coreFuncSig(&s)
                            decl = .type(id: id, sig: s, location: location)
                        case .import(let module, let name, let s):
                            decl = .import(module: module, name: name, sig: try sig(resolver, s))
                        case .export(let name, let s):
                            decl = .export(name: name, sig: try sig(resolver, s))
                        }
                    },
                    register: { (state, decl) throws(WatParserError) in
                        if case .alias(let a) = decl { _ = try state.registerAlias(a) }
                    },
                    fromAlias: { .alias($0) })
            }

            /// A reference to a core item, or to one a core instance exports, which gets an alias.
            private func coreItemRef(_ item: inout ItemRef) throws(WatParserError) {
                guard let exportName = item.exportNames.first else {
                    _ = try resolveNs(&item.idx, item.ns)
                    return
                }
                var index = item.idx
                _ = try resolveNs(&index, .coreInstance)
                let alias = Alias(
                    id: nil, nameAnnotation: nil, target: .coreExport(instance: index, name: exportName, kind: item.ns), location: item.idx.location)
                index = .num(try current.registerAlias(alias), item.idx.location)
                aliasesToInsert.append(alias)
                item.idx = index
                item.exportNames = []
            }

            /// A reference to an item, or to one an instance exports, which gets an alias for each
            /// name of the path to it.
            private func componentItemRef(_ item: inout ItemRef) throws(WatParserError) {
                if item.exportNames.isEmpty {
                    _ = try resolveNs(&item.idx, item.ns)
                    return
                }
                var index = item.idx
                _ = try resolveNs(&index, .instance)
                for (position, name) in item.exportNames.enumerated() {
                    let kind: Namespace = position == item.exportNames.count - 1 ? item.ns : .instance
                    let alias = Alias(id: nil, nameAnnotation: nil, target: .export(instance: index, name: name, kind: kind), location: item.idx.location)
                    index = .num(try current.registerAlias(alias), item.idx.location)
                    aliasesToInsert.append(alias)
                }
                item.idx = index
                item.exportNames = []
            }

            /// Resolves `idx` in this scope or, through an outer alias it adds, in an enclosing one.
            @discardableResult
            private func resolveNs(_ idx: inout Index, _ ns: Namespace) throws(WatParserError) -> UInt32 {
                for (depth, state) in stack.reversed().enumerated() {
                    var clone = idx
                    let found: UInt32
                    do {
                        found = try state.resolve(ns, &clone)
                    } catch {
                        continue
                    }
                    if depth == 0 {
                        idx = clone
                        return found
                    }
                    guard case .id(let id) = idx else { break }
                    let kind: Namespace
                    switch ns {
                    case .coreModule, .coreType, .type, .component: kind = ns
                    default:
                        throw WatParserError(
                            "outer item `\(id.value.dropFirst())` is not a module, type, or component", location: id.location)
                    }
                    let alias = Alias(
                        id: id, nameAnnotation: nil,
                        target: .outer(outer: .num(UInt32(depth), id.location), index: .num(found, id.location), kind: kind),
                        location: id.location)
                    let local = try current.registerAlias(alias)
                    aliasesToInsert.append(alias)
                    idx = .num(local, id.location)
                    return local
                }
                return try current.resolve(ns, &idx)
            }
        }
    }
#endif
