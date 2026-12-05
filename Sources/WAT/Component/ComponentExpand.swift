#if ComponentModel
    import WasmParser
    import WasmTypes

    extension CT {
        /// Makes up identifiers for the items expansion adds, unique within a component.
        final class Gensym {
            private var next = 0

            func make(_ location: Location) -> Name {
                next += 1
                return .gensym(next, location: location)
            }

            /// The item's identifier, which is made up if it has none.
            func fill(_ id: inout Name?, _ location: Location) -> Name {
                if let id { return id }
                let made = make(location)
                id = made
                return made
            }
        }

        enum AnyType {
            case core(CoreType)
            case component(TypeField)

            var field: Field {
                switch self {
                case .core(let t): return .coreType(t)
                case .component(let t): return .type(t)
                }
            }

            var decl: TypeDecl {
                switch self {
                case .core(let t): return .coreType(t)
                case .component(let t): return .type(t)
                }
            }
        }

        /// Rewrites the abbreviations of the text format into the items they stand for, as
        /// `wast`'s `expand.rs` does: inline types, imports, exports, aliases and instances become
        /// fields of their own.
        struct Expander {
            let gensym: Gensym
            var typesToPrepend: [AnyType] = []
            var fieldsToPrepend: [Field] = []
            var fieldsToAppend: [Field] = []

            init(gensym: Gensym) {
                self.gensym = gensym
            }

            static func expand(_ fields: inout [Field], gensym: Gensym) {
                var expander = Expander(gensym: gensym)
                expander.expandFields(&fields)
            }

            mutating func expandFields(_ fields: inout [Field]) {
                var cur = 0
                while cur < fields.count {
                    expandField(&fields[cur])
                    let amount = typesToPrepend.count + fieldsToPrepend.count
                    fields.insert(contentsOf: fieldsToPrepend, at: cur)
                    fieldsToPrepend.removeAll()
                    fields.insert(contentsOf: typesToPrepend.map(\.field), at: cur)
                    typesToPrepend.removeAll()
                    cur += 1 + amount
                }
                fields.append(contentsOf: fieldsToAppend)
                fieldsToAppend.removeAll()
            }

            mutating func expandDecls(_ decls: inout [TypeDecl]) {
                var cur = 0
                while cur < decls.count {
                    switch decls[cur] {
                    case .coreType(var t):
                        expandCoreType(&t)
                        decls[cur] = .coreType(t)
                    case .type(var t):
                        expandType(&t)
                        decls[cur] = .type(t)
                    case .alias: break
                    case .export(let name, var item):
                        expandItemSig(&item)
                        decls[cur] = .export(name: name, item: item)
                    case .import(var i):
                        expandItemSig(&i.item)
                        decls[cur] = .import(i)
                    }
                    let amount = typesToPrepend.count
                    decls.insert(contentsOf: typesToPrepend.map(\.decl), at: cur)
                    typesToPrepend.removeAll()
                    cur += 1 + amount
                }
            }

            private mutating func appendExports(_ names: [String], of ns: Namespace, id: inout Name?, location: Location) {
                for name in names {
                    let filled = gensym.fill(&id, location)
                    fieldsToAppend.append(
                        .export(Export(id: nil, debugName: nil, name: name, kind: ItemRef(ns: ns, idx: .id(filled)), type: nil)))
                }
            }

            /// Nested components recurse through here, so this frame and theirs stay small: the
            /// other fields are expanded in a frame of their own.
            private mutating func expandField(_ field: inout Field) {
                if case .component(let c) = field {
                    field = expandNestedComponent(c)
                } else {
                    expandOtherField(&field)
                }
            }

            @inline(never)
            private mutating func expandNestedComponent(_ component: NestedComponent) -> Field {
                var c = component
                appendExports(c.exports, of: .component, id: &c.id, location: c.location)
                c.exports = []
                switch c.kind {
                case .inline(var fields):
                    c.kind = .inline([])
                    Expander.expand(&fields, gensym: gensym)
                    c.kind = .inline(fields)
                    return .component(c)
                case .import(let name, var type):
                    let ref = expandDeclsTypeUse(&type, instance: false, location: c.location)
                    return .import(Import(name: name, item: ItemSig(id: c.id, nameAnnotation: nil, kind: .component(.ref(ref)))))
                }
            }

            @inline(never)
            private mutating func expandOtherField(_ field: inout Field) {
                switch field {
                case .coreModule(var m):
                    appendExports(m.exports, of: .coreModule, id: &m.id, location: m.location)
                    m.exports = []
                    switch m.kind {
                    case .inline:
                        field = .coreModule(m)
                    case .import(let name, var type):
                        let ref = expandModuleTypeUse(&type, location: m.location)
                        field = .import(Import(name: name, item: ItemSig(id: m.id, nameAnnotation: nil, kind: .coreModule(.ref(ref)))))
                    }
                case .coreInstance(var i):
                    if case .instantiate(let module, var args) = i.kind {
                        for n in args.indices {
                            guard case .bundle(let exports, let location) = args[n].1 else { continue }
                            let id = gensym.make(location)
                            fieldsToPrepend.append(.coreInstance(CoreInstance(id: id, nameAnnotation: nil, kind: .bundle(exports))))
                            args[n].1 = .instance(ItemRef(ns: .coreInstance, idx: .id(id)))
                        }
                        i.kind = .instantiate(module: module, args: args)
                    }
                    field = .coreInstance(i)
                case .coreType(var t):
                    expandCoreType(&t)
                    field = .coreType(t)
                case .component:
                    fatalError("expanded by expandField")
                case .instance(var i):
                    appendExports(i.exports, of: .instance, id: &i.id, location: i.location)
                    i.exports = []
                    switch i.kind {
                    case .import(let name, var type):
                        let ref = expandDeclsTypeUse(&type, instance: true, location: i.location)
                        field = .import(Import(name: name, item: ItemSig(id: i.id, nameAnnotation: nil, kind: .instance(.ref(ref)))))
                    case .instantiate(let component, var args):
                        for n in args.indices {
                            guard case .bundle(let exports, let location) = args[n].1 else { continue }
                            let id = gensym.make(location)
                            fieldsToPrepend.append(
                                .instance(Instance(id: id, nameAnnotation: nil, exports: [], kind: .bundle(exports), location: location)))
                            args[n].1 = .item(ItemRef(ns: .instance, idx: .id(id)))
                        }
                        i.kind = .instantiate(component: component, args: args)
                        field = .instance(i)
                    case .bundle:
                        field = .instance(i)
                    }
                case .type(var t):
                    expandType(&t)
                    field = .type(t)
                case .canonicalFunc(var f):
                    switch f.kind {
                    case .lift(var type, let info):
                        _ = expandFuncTypeUse(&type, location: info.coreFunc.idx.location)
                        f.kind = .lift(type: type, info: info)
                    case .core(var core):
                        expandCanonCore(&core)
                        f.kind = .core(core)
                    }
                    field = .canonicalFunc(f)
                case .coreFunc(let f):
                    switch f.kind {
                    case .alias(let instance, let name):
                        field = .alias(
                            Alias(id: f.id, nameAnnotation: f.nameAnnotation, target: .coreExport(instance: instance, name: name, kind: .coreFunc), location: f.location))
                    case .canon(var core):
                        expandCanonCore(&core)
                        field = .canonicalFunc(CanonicalFunc(id: f.id, nameAnnotation: f.nameAnnotation, kind: .core(core)))
                    }
                case .func(var f):
                    appendExports(f.exports, of: .func, id: &f.id, location: f.location)
                    f.exports = []
                    switch f.kind {
                    case .import(let name, var type):
                        let ref = expandFuncTypeUse(&type, location: f.location)
                        field = .import(Import(name: name, item: ItemSig(id: f.id, nameAnnotation: nil, kind: .func(.ref(ref)))))
                    case .lift(var type, let info):
                        let ref = expandFuncTypeUse(&type, location: f.location)
                        field = .canonicalFunc(CanonicalFunc(id: f.id, nameAnnotation: f.nameAnnotation, kind: .lift(type: .ref(ref), info: info)))
                    case .alias(let instance, let name):
                        field = .alias(
                            Alias(id: f.id, nameAnnotation: f.nameAnnotation, target: .export(instance: instance, name: name, kind: .func), location: f.location))
                    }
                case .import(var i):
                    expandItemSig(&i.item)
                    field = .import(i)
                case .export(var e):
                    if var sig = e.type {
                        expandItemSig(&sig)
                        e.type = sig
                    }
                    field = .export(e)
                case .start, .alias, .custom:
                    break
                }
            }

            private mutating func expandCanonCore(_ core: inout CanonCore) {
                for n in core.operands.indices {
                    guard case .resultList(var type?) = core.operands[n] else { continue }
                    expandValType(&type)
                    core.operands[n] = .resultList(type)
                }
            }

            mutating func expandCoreType(_ t: inout CoreType) {
                if case .module(var decls) = t.def {
                    expandModuleType(&decls)
                    t.def = .module(decls)
                }
                _ = gensym.fill(&t.id, t.location)
            }

            mutating func expandType(_ t: inout TypeField) {
                switch t.def {
                case .defined(var d):
                    expandDefinedType(&d)
                    t.def = .defined(d)
                case .func(var f):
                    expandFuncType(&f)
                    t.def = .func(f)
                case .component(var decls):
                    var expander = Expander(gensym: gensym)
                    expander.expandDecls(&decls)
                    t.def = .component(decls)
                case .instance(var decls):
                    var expander = Expander(gensym: gensym)
                    expander.expandDecls(&decls)
                    t.def = .instance(decls)
                case .resource:
                    break
                }
                let id = gensym.fill(&t.id, t.location)
                for name in t.exports {
                    fieldsToAppend.append(
                        .export(Export(id: nil, debugName: nil, name: name, kind: ItemRef(ns: .type, idx: .id(id)), type: nil)))
                }
                t.exports = []
            }

            private mutating func expandFuncType(_ f: inout FuncType) {
                for n in f.params.indices {
                    expandValType(&f.params[n].1)
                }
                if var result = f.result {
                    expandValType(&result)
                    f.result = result
                }
            }

            /// A module type's functions and tags written out become types of the module type,
            /// one per signature.
            private func expandModuleType(_ decls: inout [ModuleTypeDecl]) {
                var funcTypeToIndex: [String: Index] = [:]
                var toPrepend: [ModuleTypeDecl] = []
                /// Types naming a type have no key: they are not shared.
                func key(_ sig: CoreFuncSig) -> String? { sig.unresolved == nil ? "\(sig.params)->\(sig.results)" : nil }
                func expandSig(_ sig: CoreItemSig, location: Location) -> CoreItemSig {
                    let isFunc: Bool
                    let index: Index?
                    let inline: CoreFuncSig?
                    switch sig {
                    case .func(let i, let s):
                        (isFunc, index, inline) = (true, i, s)
                    case .tag(let i, let s):
                        (isFunc, index, inline) = (false, i, s)
                    case .table, .memory, .global:
                        return sig
                    }
                    if index != nil { return sig }
                    let type = inline ?? CoreFuncSig(params: [], results: [], unresolved: nil)
                    let resolved: Index
                    if let key = key(type), let existing = funcTypeToIndex[key] {
                        resolved = existing
                    } else {
                        let id = gensym.make(location)
                        toPrepend.append(.type(id: id, sig: type, location: location))
                        resolved = .id(id)
                    }
                    return isFunc ? .func(index: resolved, inline: nil) : .tag(index: resolved, inline: nil)
                }
                var i = 0
                while i < decls.count {
                    switch decls[i] {
                    case .type(var id, let sig, let location):
                        let filled = gensym.fill(&id, location)
                        decls[i] = .type(id: id, sig: sig, location: location)
                        if let key = key(sig) { funcTypeToIndex[key] = .id(filled) }
                    case .alias(let alias):
                        _ = alias
                    case .import(let module, let name, let sig):
                        decls[i] = .import(module: module, name: name, sig: expandSig(sig, location: Self.location(of: decls[i])))
                    case .export(let name, let sig):
                        decls[i] = .export(name: name, sig: expandSig(sig, location: Self.location(of: decls[i])))
                    }
                    decls.insert(contentsOf: toPrepend, at: i)
                    toPrepend.removeAll()
                    i += 1
                }
            }

            /// A location for a declaration made up for one that has none.
            private static func location(of decl: ModuleTypeDecl) -> Location {
                switch decl {
                case .type(_, _, let location): return location
                case .alias(let alias): return alias.location
                case .import(_, _, let sig), .export(_, let sig):
                    switch sig {
                    case .func(let index?, _), .tag(let index?, _): return index.location
                    default: return Location(at: "".unicodeScalars.startIndex, in: "".unicodeScalars)
                    }
                }
            }

            mutating func expandItemSig(_ sig: inout ItemSig) {
                let location = sig.id?.location ?? Self.unknownLocation
                switch sig.kind {
                case .coreModule(var use):
                    _ = expandModuleTypeUse(&use, location: location)
                    sig.kind = .coreModule(use)
                case .func(var use):
                    _ = expandFuncTypeUse(&use, location: location)
                    sig.kind = .func(use)
                case .component(var use):
                    _ = expandDeclsTypeUse(&use, instance: false, location: location)
                    sig.kind = .component(use)
                case .instance(var use):
                    _ = expandDeclsTypeUse(&use, instance: true, location: location)
                    sig.kind = .instance(use)
                case .value(var type):
                    expandValType(&type)
                    sig.kind = .value(type)
                case .type:
                    break
                }
            }

            static let unknownLocation = Location(at: "".unicodeScalars.startIndex, in: "".unicodeScalars)

            private mutating func expandDefinedType(_ type: inout DefinedType) {
                switch type {
                case .primitive, .flags, .enum, .own, .borrow:
                    break
                case .record(var fields):
                    for n in fields.indices { expandValType(&fields[n].1) }
                    type = .record(fields)
                case .variant(var cases):
                    for n in cases.indices {
                        if var t = cases[n].type {
                            expandValType(&t)
                            cases[n].type = t
                        }
                    }
                    type = .variant(cases)
                case .list(var t):
                    expandValType(&t)
                    type = .list(t)
                case .fixedSizeList(var t, let count):
                    expandValType(&t)
                    type = .fixedSizeList(t, count)
                case .map(var k, var v):
                    expandValType(&k)
                    expandValType(&v)
                    type = .map(k, v)
                case .tuple(var fields):
                    for n in fields.indices { expandValType(&fields[n]) }
                    type = .tuple(fields)
                case .option(var t):
                    expandValType(&t)
                    type = .option(t)
                case .result(var ok, var error):
                    if var t = ok {
                        expandValType(&t)
                        ok = t
                    }
                    if var t = error {
                        expandValType(&t)
                        error = t
                    }
                    type = .result(ok: ok, error: error)
                case .stream(var t):
                    if var e = t {
                        expandValType(&e)
                        t = e
                    }
                    type = .stream(t)
                case .future(var t):
                    if var e = t {
                        expandValType(&e)
                        t = e
                    }
                    type = .future(t)
                }
            }

            /// A value type written out, other than a primitive one, becomes a type of its own.
            private mutating func expandValType(_ type: inout ValType) {
                guard case .inline(var inline) = type, !inline.isPrimitive else { return }
                expandDefinedType(&inline)
                let id = gensym.make(Self.unknownLocation)
                typesToPrepend.append(.component(TypeField(id: id, nameAnnotation: nil, exports: [], def: .defined(inline), location: Self.unknownLocation)))
                type = .ref(.id(id))
            }

            private mutating func expandFuncTypeUse(_ use: inout TypeUse<FuncType>, location: Location) -> ItemRef {
                switch use {
                case .ref(let ref): return ref
                case .inline(var f):
                    expandFuncType(&f)
                    let id = gensym.make(location)
                    typesToPrepend.append(.component(TypeField(id: id, nameAnnotation: nil, exports: [], def: .func(f), location: location)))
                    let ref = ItemRef(ns: .type, idx: .id(id))
                    use = .ref(ref)
                    return ref
                }
            }

            private mutating func expandDeclsTypeUse(_ use: inout TypeUse<[TypeDecl]>, instance: Bool, location: Location) -> ItemRef {
                switch use {
                case .ref(let ref): return ref
                case .inline(var decls):
                    var expander = Expander(gensym: gensym)
                    expander.expandDecls(&decls)
                    let id = gensym.make(location)
                    typesToPrepend.append(
                        .component(TypeField(id: id, nameAnnotation: nil, exports: [], def: instance ? .instance(decls) : .component(decls), location: location)))
                    let ref = ItemRef(ns: .type, idx: .id(id))
                    use = .ref(ref)
                    return ref
                }
            }

            private mutating func expandModuleTypeUse(_ use: inout TypeUse<[ModuleTypeDecl]>, location: Location) -> ItemRef {
                switch use {
                case .ref(let ref): return ref
                case .inline(var decls):
                    expandModuleType(&decls)
                    let id = gensym.make(location)
                    typesToPrepend.append(.core(CoreType(id: id, nameAnnotation: nil, def: .module(decls), location: location)))
                    let ref = ItemRef(ns: .coreType, idx: .id(id))
                    use = .ref(ref)
                    return ref
                }
            }
        }
    }
#endif
