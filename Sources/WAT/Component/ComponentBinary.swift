#if ComponentModel
    import WasmParser
    import WasmTypes

    extension CT {
        /// Writes resolved fields to the binary format, as `wast`'s `binary.rs` does through
        /// `wasm-encoder`: consecutive items of a section share it, and the name section comes last.
        struct BinaryWriter {
            private(set) var output = Encoder()
            private var currentSection: UInt8?
            private var pending: [UInt8: (count: UInt32, bytes: Encoder)] = [:]
            private var names: [Namespace: [String?]] = [:]
            let options: EncodeOptions

            init(options: EncodeOptions) {
                self.options = options
                output.writeComponentHeader()
            }

            static func encode(id: Name?, nameAnnotation: String?, fields: [Field], options: EncodeOptions) throws(WatParserError) -> [UInt8] {
                var writer = BinaryWriter(options: options)
                for field in fields {
                    // Nested components recurse through here, so the frames they go through stay
                    // small: other fields are written in a frame of their own.
                    if case .component(let c) = field {
                        try writer.nestedComponent(c)
                    } else {
                        try writer.field(field)
                    }
                }
                writer.flush(nil)
                if options.nameSection {
                    writer.writeNames(componentName: Self.name(id, nameAnnotation))
                }
                return writer.output.output
            }

            static func name(_ id: Name?, _ annotation: String?) -> String? {
                if let annotation { return annotation }
                guard let id, !id.isGensym else { return nil }
                return String(id.value.dropFirst())
            }

            private mutating func flush(_ section: UInt8?) {
                if currentSection == section { return }
                if let id = currentSection, let buffer = pending.removeValue(forKey: id) {
                    output.section(id: id) { encoder in
                        encoder.writeUnsignedLEB128(buffer.count)
                        encoder.output.append(contentsOf: buffer.bytes.output)
                    }
                }
                currentSection = section
            }

            /// Adds an item to section `id`.
            private mutating func add(_ id: UInt8, _ item: (inout Encoder) -> Void) {
                var buffer = pending[id] ?? (0, Encoder())
                buffer.count += 1
                item(&buffer.bytes)
                pending[id] = buffer
                flush(id)
            }

            private mutating func name(_ ns: Namespace, _ id: Name?, _ annotation: String?) {
                names[ns, default: []].append(Self.name(id, annotation))
            }

            @inline(never)
            private mutating func nestedComponent(_ c: NestedComponent) throws(WatParserError) {
                name(.component, c.id, c.nameAnnotation)
                flush(nil)
                guard case .inline(let fields) = c.kind else { fatalError("should be expanded already") }
                let bytes = try BinaryWriter.encode(id: c.id, nameAnnotation: c.nameAnnotation, fields: fields, options: options)
                output.section(id: 4) { $0.output.append(contentsOf: bytes) }
            }

            @inline(never)
            private mutating func field(_ field: Field) throws(WatParserError) {
                switch field {
                case .coreModule(let m):
                    flush(nil)
                    name(.coreModule, m.id, m.nameAnnotation)
                    guard case .inline(var wat) = m.kind else { fatalError("should be expanded already") }
                    let bytes = try WAT.encode(module: &wat, options: options)
                    output.section(id: 1) { $0.output.append(contentsOf: bytes) }
                case .coreInstance(let i):
                    name(.coreInstance, i.id, i.nameAnnotation)
                    add(2) { e in
                        switch i.kind {
                        case .instantiate(let module, let args):
                            e.output.append(0x00)
                            e.writeUnsignedLEB128(module.idx.number)
                            e.writeUnsignedLEB128(UInt32(args.count))
                            for (name, arg) in args {
                                guard case .instance(let ref) = arg else { fatalError("should be expanded already") }
                                e.encode(name)
                                e.output.append(0x12)
                                e.writeUnsignedLEB128(ref.idx.number)
                            }
                        case .bundle(let exports):
                            e.output.append(0x01)
                            e.writeUnsignedLEB128(UInt32(exports.count))
                            for export in exports {
                                e.encode(export.name)
                                e.output.append(Self.coreSort(export.item.ns))
                                e.writeUnsignedLEB128(export.item.idx.number)
                            }
                        }
                    }
                case .coreType(let t):
                    name(.coreType, t.id, t.nameAnnotation)
                    add(3) { Self.coreType(t.def, &$0) }
                case .component(let c):
                    try nestedComponent(c)
                case .instance(let i):
                    name(.instance, i.id, i.nameAnnotation)
                    add(5) { e in
                        switch i.kind {
                        case .instantiate(let component, let args):
                            e.output.append(0x00)
                            e.writeUnsignedLEB128(component.idx.number)
                            e.writeUnsignedLEB128(UInt32(args.count))
                            for (name, arg) in args {
                                guard case .item(let ref) = arg else { fatalError("should be expanded already") }
                                e.encode(name)
                                e.output.append(contentsOf: Self.sort(ref.ns))
                                e.writeUnsignedLEB128(ref.idx.number)
                            }
                        case .bundle(let exports):
                            e.output.append(0x01)
                            e.writeUnsignedLEB128(UInt32(exports.count))
                            for export in exports {
                                Self.externName(export.name, &e)
                                e.output.append(contentsOf: Self.sort(export.kind.ns))
                                e.writeUnsignedLEB128(export.kind.idx.number)
                            }
                        case .import:
                            fatalError("should be expanded already")
                        }
                    }
                case .alias(let a):
                    name(a.target.namespace, a.id, a.nameAnnotation)
                    add(6) { Self.alias(a.target, &$0) }
                case .type(let t):
                    name(.type, t.id, t.nameAnnotation)
                    add(7) { Self.typeDef(t.def, &$0) }
                case .canonicalFunc(let f):
                    switch f.kind {
                    case .lift(let type, let info):
                        name(.func, f.id, f.nameAnnotation)
                        add(8) { e in
                            e.output.append(contentsOf: [0x00, 0x00])
                            e.writeUnsignedLEB128(info.coreFunc.idx.number)
                            Self.canonOpts(info.opts, &e)
                            guard case .ref(let ref) = type else { fatalError("should be expanded already") }
                            e.writeUnsignedLEB128(ref.idx.number)
                        }
                    case .core(let core):
                        name(.coreFunc, f.id, f.nameAnnotation)
                        add(8) { e in
                            e.output.append(core.opcode)
                            for operand in core.operands { Self.canonOperand(operand, &e) }
                        }
                    }
                case .start(let s):
                    flush(nil)
                    output.section(id: 9) { e in
                        e.writeUnsignedLEB128(s.function.number)
                        e.writeUnsignedLEB128(UInt32(s.args.count))
                        for arg in s.args { e.writeUnsignedLEB128(arg.idx.number) }
                        e.writeUnsignedLEB128(UInt32(s.results.count))
                    }
                case .import(let i):
                    name(i.item.kind.namespace, i.item.id, i.item.nameAnnotation)
                    add(10) { e in
                        Self.externName(i.name, &e)
                        Self.typeRef(i.item.kind, &e)
                    }
                case .export(let x):
                    name(x.kind.ns, x.id, x.debugName)
                    add(11) { e in
                        Self.externName(x.name, &e)
                        e.output.append(contentsOf: Self.sort(x.kind.ns))
                        e.writeUnsignedLEB128(x.kind.idx.number)
                        if let type = x.type {
                            e.output.append(0x01)
                            Self.typeRef(type.kind, &e)
                        } else {
                            e.output.append(0x00)
                        }
                    }
                case .custom(let name, let content):
                    flush(nil)
                    output.section(id: 0) { e in
                        e.encode(name)
                        e.output.append(contentsOf: content)
                    }
                case .coreFunc, .func:
                    fatalError("should be expanded already")
                }
            }

            // MARK: - Name section

            private mutating func writeNames(componentName: String?) {
                var content = Encoder()
                if let componentName {
                    var sub = Encoder()
                    sub.encode(componentName)
                    content.output.append(0x00)
                    content.encodeByteVector(sub.output)
                }
                let order: [(Namespace, [UInt8])] = [
                    (.coreFunc, [0x00, 0x00]), (.coreTable, [0x00, 0x01]), (.coreMemory, [0x00, 0x02]),
                    (.coreGlobal, [0x00, 0x03]), (.coreTag, [0x00, 0x04]), (.coreType, [0x00, 0x10]),
                    (.coreModule, [0x00, 0x11]), (.coreInstance, [0x00, 0x12]), (.func, [0x01]), (.value, [0x02]),
                    (.type, [0x03]), (.component, [0x04]), (.instance, [0x05]),
                ]
                for (ns, sort) in order {
                    let entries = (names[ns] ?? []).enumerated().compactMap { index, name in name.map { (UInt32(index), $0) } }
                    guard !entries.isEmpty else { continue }
                    var sub = Encoder()
                    sub.output.append(contentsOf: sort)
                    sub.writeUnsignedLEB128(UInt32(entries.count))
                    for (index, name) in entries {
                        sub.writeUnsignedLEB128(index)
                        sub.encode(name)
                    }
                    content.output.append(0x01)
                    content.encodeByteVector(sub.output)
                }
                guard !content.output.isEmpty else { return }
                output.section(id: 0) { e in
                    e.encode("component-name")
                    e.output.append(contentsOf: content.output)
                }
            }

            // MARK: - Encodings

            static func sort(_ ns: Namespace) -> [UInt8] {
                switch ns {
                case .coreModule: return [0x00, 0x11]
                case .coreType: return [0x00, 0x10]
                case .coreInstance: return [0x00, 0x12]
                case .func: return [0x01]
                case .value: return [0x02]
                case .type: return [0x03]
                case .component: return [0x04]
                case .instance: return [0x05]
                case .coreFunc, .coreTable, .coreMemory, .coreGlobal, .coreTag: return [0x00, coreSort(ns)]
                }
            }

            static func coreSort(_ ns: Namespace) -> UInt8 {
                switch ns {
                case .coreFunc: return 0x00
                case .coreTable: return 0x01
                case .coreMemory: return 0x02
                case .coreGlobal: return 0x03
                case .coreTag: return 0x04
                default: fatalError("not a core export kind")
                }
            }

            static func externName(_ name: String, _ e: inout Encoder) {
                e.output.append(0x00)
                e.encode(name)
            }

            static func alias(_ target: AliasTarget, _ e: inout Encoder) {
                switch target {
                case .export(let instance, let name, let kind):
                    e.output.append(contentsOf: sort(kind))
                    e.output.append(0x00)
                    e.writeUnsignedLEB128(instance.number)
                    e.encode(name)
                case .coreExport(let instance, let name, let kind):
                    e.output.append(0x00)
                    e.output.append(coreSort(kind))
                    e.output.append(0x01)
                    e.writeUnsignedLEB128(instance.number)
                    e.encode(name)
                case .outer(let outer, let index, let kind):
                    e.output.append(contentsOf: sort(kind))
                    e.output.append(0x02)
                    e.writeUnsignedLEB128(outer.number)
                    e.writeUnsignedLEB128(index.number)
                }
            }

            static func valType(_ type: ValType, _ e: inout Encoder) {
                switch type {
                case .inline(.primitive(let byte)): e.output.append(byte)
                case .ref(let idx): e.writeSignedLEB128(Int64(idx.number))
                case .inline: fatalError("should be expanded by now")
                }
            }

            static func optionalValType(_ type: ValType?, _ e: inout Encoder) {
                if let type {
                    e.output.append(0x01)
                    valType(type, &e)
                } else {
                    e.output.append(0x00)
                }
            }

            static func definedType(_ type: DefinedType, _ e: inout Encoder) {
                switch type {
                case .primitive(let byte): e.output.append(byte)
                case .record(let fields):
                    e.output.append(0x72)
                    e.writeUnsignedLEB128(UInt32(fields.count))
                    for (name, type) in fields {
                        e.encode(name)
                        valType(type, &e)
                    }
                case .variant(let cases):
                    e.output.append(0x71)
                    e.writeUnsignedLEB128(UInt32(cases.count))
                    for c in cases {
                        e.encode(c.name)
                        optionalValType(c.type, &e)
                        if case .resolved(let n) = c.refines {
                            e.output.append(0x01)
                            e.writeUnsignedLEB128(n)
                        } else {
                            e.output.append(0x00)
                        }
                    }
                case .list(let t):
                    e.output.append(0x70)
                    valType(t, &e)
                case .fixedSizeList(let t, let count):
                    e.output.append(0x67)
                    valType(t, &e)
                    e.writeUnsignedLEB128(count)
                case .map(let k, let v):
                    e.output.append(0x63)
                    valType(k, &e)
                    valType(v, &e)
                case .tuple(let fields):
                    e.output.append(0x6F)
                    e.writeUnsignedLEB128(UInt32(fields.count))
                    for t in fields { valType(t, &e) }
                case .flags(let names):
                    e.output.append(0x6E)
                    e.writeUnsignedLEB128(UInt32(names.count))
                    for n in names { e.encode(n) }
                case .enum(let names):
                    e.output.append(0x6D)
                    e.writeUnsignedLEB128(UInt32(names.count))
                    for n in names { e.encode(n) }
                case .option(let t):
                    e.output.append(0x6B)
                    valType(t, &e)
                case .result(let ok, let error):
                    e.output.append(0x6A)
                    optionalValType(ok, &e)
                    optionalValType(error, &e)
                case .own(let idx):
                    e.output.append(0x69)
                    e.writeUnsignedLEB128(idx.number)
                case .borrow(let idx):
                    e.output.append(0x68)
                    e.writeUnsignedLEB128(idx.number)
                case .stream(let t):
                    e.output.append(0x66)
                    optionalValType(t, &e)
                case .future(let t):
                    e.output.append(0x65)
                    optionalValType(t, &e)
                }
            }

            static func typeDef(_ def: TypeDef, _ e: inout Encoder) {
                switch def {
                case .defined(let d): definedType(d, &e)
                case .func(let f):
                    e.output.append(f.isAsync ? 0x43 : 0x40)
                    e.writeUnsignedLEB128(UInt32(f.params.count))
                    for (name, type) in f.params {
                        e.encode(name)
                        valType(type, &e)
                    }
                    if let result = f.result {
                        e.output.append(0x00)
                        valType(result, &e)
                    } else {
                        e.output.append(contentsOf: [0x01, 0x00])
                    }
                case .component(let decls):
                    e.output.append(0x41)
                    typeDecls(decls, &e)
                case .instance(let decls):
                    e.output.append(0x42)
                    typeDecls(decls, &e)
                case .resource(let rep, let dtor):
                    e.output.append(0x3F)
                    e.encode(rep)
                    if let dtor {
                        e.output.append(0x01)
                        e.writeUnsignedLEB128(dtor.idx.number)
                    } else {
                        e.output.append(0x00)
                    }
                }
            }

            static func typeDecls(_ decls: [TypeDecl], _ e: inout Encoder) {
                e.writeUnsignedLEB128(UInt32(decls.count))
                for decl in decls {
                    switch decl {
                    case .coreType(let t):
                        e.output.append(0x00)
                        coreType(t.def, &e)
                    case .type(let t):
                        e.output.append(0x01)
                        typeDef(t.def, &e)
                    case .alias(let a):
                        e.output.append(0x02)
                        alias(a.target, &e)
                    case .import(let i):
                        e.output.append(0x03)
                        externName(i.name, &e)
                        typeRef(i.item.kind, &e)
                    case .export(let name, let item):
                        e.output.append(0x04)
                        externName(name, &e)
                        typeRef(item.kind, &e)
                    }
                }
            }

            static func typeRef(_ kind: ItemSigKind, _ e: inout Encoder) {
                func ref<T>(_ use: TypeUse<T>) -> UInt32 {
                    guard case .ref(let r) = use else { fatalError("should be expanded already") }
                    return r.idx.number
                }
                switch kind {
                case .coreModule(let use):
                    e.output.append(contentsOf: [0x00, 0x11])
                    e.writeUnsignedLEB128(ref(use))
                case .func(let use):
                    e.output.append(0x01)
                    e.writeUnsignedLEB128(ref(use))
                case .value(let type):
                    e.output.append(0x02)
                    valType(type, &e)
                case .type(.eq(let idx)):
                    e.output.append(contentsOf: [0x03, 0x00])
                    e.writeUnsignedLEB128(idx.number)
                case .type(.subResource):
                    e.output.append(contentsOf: [0x03, 0x01])
                case .component(let use):
                    e.output.append(0x04)
                    e.writeUnsignedLEB128(ref(use))
                case .instance(let use):
                    e.output.append(0x05)
                    e.writeUnsignedLEB128(ref(use))
                }
            }

            static func coreFuncSig(_ sig: CoreFuncSig, _ e: inout Encoder) {
                e.output.append(0x60)
                e.encodeVector(sig.params)
                e.encodeVector(sig.results)
            }

            static func coreType(_ def: CoreTypeDef, _ e: inout Encoder) {
                switch def {
                case .func(let sig): coreFuncSig(sig, &e)
                case .module(let decls):
                    e.output.append(0x50)
                    e.writeUnsignedLEB128(UInt32(decls.count))
                    for decl in decls {
                        switch decl {
                        case .import(let module, let name, let sig):
                            e.output.append(0x00)
                            e.encode(module)
                            e.encode(name)
                            entityType(sig, &e)
                        case .type(_, let sig, _):
                            e.output.append(0x01)
                            coreFuncSig(sig, &e)
                        case .alias(let a):
                            guard case .outer(let outer, let index, _) = a.target else { fatalError("only outer type aliases") }
                            e.output.append(contentsOf: [0x02, 0x10, 0x01])
                            e.writeUnsignedLEB128(outer.number)
                            e.writeUnsignedLEB128(index.number)
                        case .export(let name, let sig):
                            e.output.append(0x03)
                            e.encode(name)
                            entityType(sig, &e)
                        }
                    }
                }
            }

            static func entityType(_ sig: CoreItemSig, _ e: inout Encoder) {
                switch sig {
                case .func(let index, _):
                    e.output.append(0x00)
                    e.writeUnsignedLEB128(index!.number)
                case .tag(let index, _):
                    e.output.append(contentsOf: [0x04, 0x00])
                    e.writeUnsignedLEB128(index!.number)
                case .table(let type):
                    e.output.append(0x01)
                    e.encode(type)
                case .memory(let type):
                    e.output.append(0x02)
                    e.encode(type)
                case .global(let type):
                    e.output.append(0x03)
                    e.encode(type)
                }
            }

            static func canonOpts(_ opts: [CanonOpt], _ e: inout Encoder) {
                e.writeUnsignedLEB128(UInt32(opts.count))
                for opt in opts {
                    switch opt {
                    case .flag(let byte): e.output.append(byte)
                    case .memory(let r):
                        e.output.append(0x03)
                        e.writeUnsignedLEB128(r.idx.number)
                    case .realloc(let r):
                        e.output.append(0x04)
                        e.writeUnsignedLEB128(r.idx.number)
                    case .postReturn(let r):
                        e.output.append(0x05)
                        e.writeUnsignedLEB128(r.idx.number)
                    case .callback(let r):
                        e.output.append(0x07)
                        e.writeUnsignedLEB128(r.idx.number)
                    case .coreType(let r):
                        e.output.append(0x08)
                        e.writeUnsignedLEB128(r.idx.number)
                    }
                }
            }

            static func canonOperand(_ operand: CanonOperand, _ e: inout Encoder) {
                switch operand {
                case .byte(let b): e.output.append(b)
                case .u32(let n): e.writeUnsignedLEB128(n)
                case .type(let idx), .coreType(let idx): e.writeUnsignedLEB128(idx.number)
                case .opts(let opts): canonOpts(opts, &e)
                case .coreItem(let r), .funcRef(let r): e.writeUnsignedLEB128(r.idx.number)
                case .resultList(let type):
                    if let type {
                        e.output.append(0x00)
                        valType(type, &e)
                    } else {
                        e.output.append(contentsOf: [0x01, 0x00])
                    }
                }
            }
        }
    }
#endif
