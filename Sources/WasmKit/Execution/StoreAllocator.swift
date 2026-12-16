import WasmParser

/// A simple bump allocator for a single type.
class BumpAllocator<T: ~Copyable> {
    private var pages: [UnsafeMutableBufferPointer<T>] = []
    private var currentPage: UnsafeMutableBufferPointer<T>
    private var currentOffset: Int = 0
    private var currentPageSize: Int
    /// The largest page, so that one large store does not reserve far more than it uses.
    private let maxPageSize: Int

    /// Creates a new bump allocator with the given initial capacity.
    init(initialCapacity: Int) {
        currentPageSize = initialCapacity
        maxPageSize = Swift.max(initialCapacity, 1 << 12)
        currentPage = .allocate(capacity: currentPageSize)
    }

    deinit {
        for page in pages {
            page.deinitialize().deallocate()
        }
        for i in 0..<currentOffset {
            currentPage.deinitializeElement(at: i)
        }
        currentPage.deallocate()
    }

    /// Starts a new fresh page.
    private func startNewPage() {
        pages.append(currentPage)
        // Each page doubles the last, so a store with many entities needs few pages.
        currentPageSize = Swift.min(currentPageSize * 2, maxPageSize)
        let page = UnsafeMutableBufferPointer<T>.allocate(capacity: currentPageSize)
        currentPage = page
        currentOffset = 0
    }

    /// Allocates a new value with the given `value` and returns a pointer to it.
    ///
    /// - Parameter value: The value to initialize the allocated memory with.
    /// - Returns: A pointer to the allocated memory.
    func allocate(initializing value: consuming T) -> UnsafeMutablePointer<T> {
        let pointer = allocate()
        pointer.initialize(to: value)
        return pointer
    }

    /// Allocates a new value and returns a pointer to it.
    ///
    /// - Note: The allocated memory must be initialized before
    ///   the allocator is deallocated.
    ///
    /// - Returns: An uninitialized pointer of type `T`.
    func allocate() -> UnsafeMutablePointer<T> {
        if currentOffset == currentPageSize {
            startNewPage()
        }
        let pointer = currentPage.baseAddress!.advanced(by: currentOffset)
        currentOffset += 1
        return pointer
    }

    /// Calls `body` with each allocated value, which must all be initialized.
    func forEach(_ body: (UnsafeMutablePointer<T>) -> Void) {
        for page in pages {
            for index in page.indices {
                body(page.baseAddress!.advanced(by: index))
            }
        }
        for index in 0..<currentOffset {
            body(currentPage.baseAddress!.advanced(by: index))
        }
    }
}

protocol ValidatableEntity: ~Copyable {
    /// Create an error for an out-of-bounds access to the entity.
    static func createOutOfBoundsError(index: Int, count: Int) -> WasmKitError
}

/// A simple bump allocator for immutable arrays with various element types.
private class ImmutableArrayAllocator {
    private var arrayBuffers: [UnsafeMutableRawPointer] = []

    /// Allocates a buffer for an immutable array of `T` with the given `count`.
    ///
    /// - Note: The element type `T` must be a trivial type.
    func allocate<T: ~Copyable>(count: Int) -> UnsafeMutableBufferPointer<T> {
        // We only support trivial types for now. Otherwise, we have to track the element type
        // until the deallocation of this allocator.
        assert(_isPOD(T.self), "ImmutableArrayAllocator only supports trivial element types.")
        let buffer = UnsafeMutableBufferPointer<T>.allocate(capacity: count)
        // If count is zero, don't manage such empty buffer.
        if let baseAddress = buffer.baseAddress {
            arrayBuffers.append(baseAddress)
        }
        return buffer
    }

    deinit {
        for buffer in arrayBuffers {
            buffer.deallocate()
        }
    }
}

/// An immutable array allocated by a bump allocator.
struct ImmutableArray<T> {
    private let buffer: UnsafeBufferPointer<T>

    /// Initializes an immutable array with the given `count` and `initialize` closure.
    ///
    /// - Parameters:
    ///   - allocator: An allocator to allocate the buffer. The returned array should not outlive the allocator.
    ///   - count: The number of elements in the array.
    ///   - initialize: A closure to initialize the buffer.
    fileprivate init(allocator: ImmutableArrayAllocator, count: Int, initialize: (UnsafeMutableBufferPointer<T>) throws -> Void) rethrows {
        let mutable: UnsafeMutableBufferPointer<T> = allocator.allocate(count: count)
        try initialize(mutable)
        buffer = UnsafeBufferPointer(mutable)
    }

    /// Initializes an empty immutable array.
    init() {
        buffer = UnsafeBufferPointer(start: nil, count: 0)
    }

    /// Accesses the element at the specified position.
    subscript(index: Int) -> T {
        buffer[index]
    }

    subscript<R>(range: R) -> Slice<UnsafeBufferPointer<Element>> where R: RangeExpression, R.Bound == Int {
        buffer[range]
    }

    /// Accesses the element at the specified position, with bounds checking.
    subscript(validating index: Int) -> T where T: ValidatableEntity {
        get throws(WasmKitError) {
            return try self[validating: index, T.createOutOfBoundsError]
        }
    }

    /// Accesses the element at the specified position, with bounds checking
    /// and a custom error creation function.
    subscript(validating index: Int, createError: (_ index: Int, _ count: Int) -> WasmKitError) -> T {
        get throws(WasmKitError) {
            guard index >= 0 && index < buffer.count else {
                throw createError(index, buffer.count)
            }
            return buffer[index]
        }
    }

    /// The first element of the array.
    var first: T? { buffer.first }

    /// The number of elements in the array.
    var count: Int { buffer.count }
}

extension ImmutableArray: Sequence {
    typealias Element = T
    typealias Iterator = UnsafeBufferPointer<T>.Iterator

    func makeIterator() -> Iterator {
        buffer.makeIterator()
    }
}

/// A type that can be interned into a unique identifier.
/// Used for efficient equality comparison.
protocol Internable {
    /// Storage representation of an interned value.
    associatedtype Offset: UnsignedInteger & Sendable
}

/// An interned value of type `T`.
/// Two interned values should be equal if their corresponding `T` values are equal.
struct Interned<T: Internable>: Equatable, Hashable, Sendable {
    let id: T.Offset
}

extension FunctionType: Internable {
    typealias Offset = UInt32
}

/// The canonical ID ``TypeRegistry`` gives a defined type; for a function or a tag, the ID of
/// its function type.
typealias InternedFuncType = Interned<FunctionType>

/// A bump allocator associated with a ``Store``.
/// An allocator should live as long as the store it is associated with.
class StoreAllocator {
    private var instances: BumpAllocator<InstanceEntity>
    private var functions: BumpAllocator<WasmFunctionEntity>
    private var hostFunctions: BumpAllocator<HostFunctionEntity>
    private var tables: BumpAllocator<TableEntity>
    private var memories: BumpAllocator<MemoryEntity>
    private var globals: BumpAllocator<GlobalEntity>
    private var tags: BumpAllocator<TagEntity>
    private var elements: BumpAllocator<ElementSegmentEntity>
    private var datas: BumpAllocator<DataSegmentEntity>
    private var codes: BumpAllocator<Code>
    private let arrayAllocator: ImmutableArrayAllocator
    let iseqAllocator: ISeqAllocator

    #if ComponentModel
        private var componentInstances: BumpAllocator<ComponentInstanceEntity>
        private var componentFunctions: BumpAllocator<ComponentFunctionEntity>
    #endif

    /// The structs and arrays of the store.
    let gcHeap = GCHeap()

    /// The engine's canonical types, shared across its stores.
    let typeRegistry: TypeRegistry

    init(typeRegistry: TypeRegistry) {
        instances = BumpAllocator(initialCapacity: 2)
        functions = BumpAllocator(initialCapacity: 64)
        hostFunctions = BumpAllocator(initialCapacity: 32)
        codes = BumpAllocator(initialCapacity: 64)
        tables = BumpAllocator(initialCapacity: 2)
        memories = BumpAllocator(initialCapacity: 2)
        globals = BumpAllocator(initialCapacity: 256)
        tags = BumpAllocator(initialCapacity: 2)
        elements = BumpAllocator(initialCapacity: 2)
        datas = BumpAllocator(initialCapacity: 64)
        arrayAllocator = ImmutableArrayAllocator()
        iseqAllocator = ISeqAllocator()
        self.typeRegistry = typeRegistry

        #if ComponentModel
            componentInstances = BumpAllocator(initialCapacity: 2)
            componentFunctions = BumpAllocator(initialCapacity: 16)
        #endif
        gcHeap.rootScanner = { [unowned(unsafe) self] marker in
            self.scanGCRoots(&marker)
        }
    }
}

extension StoreAllocator {
    /// Reports the references in the store's globals and tables to a garbage collection.
    ///
    /// Both are allocated initialized, so every one can be read.
    fileprivate func scanGCRoots(_ marker: inout GCMarker) {
        globals.forEach { global in
            guard case .ref = global.pointee.globalType.valueType else { return }
            marker.visit(global.pointee.rawStorage.lo)
        }
        tables.forEach { table in
            switch table.pointee.elementTop {
            case .any, .externRef:
                table.pointee.elements.withUnsafeBufferPointer { slots in
                    for slot in slots {
                        marker.visit(slot)
                    }
                }
            default:
                break
            }
        }
    }
}

extension StoreAllocator: Equatable {
    static func == (lhs: StoreAllocator, rhs: StoreAllocator) -> Bool {
        /// Use reference identity for equality comparison.
        return lhs === rhs
    }
}

extension StoreAllocator {
    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#alloc-module>
    func allocate(
        module: Module,
        engine: Engine,
        resourceLimiter: any ResourceLimiter,
        imports: Imports,
        isDebuggable: Bool
    ) throws -> InternalInstance {
        // Step 1 of module allocation algorithm, according to Wasm 2.0 spec.

        let canonicalizer = try TypeCanonicalizer(typeSection: module.types, features: module.features, registry: typeRegistry)
        var importedFunctions: [InternalFunction] = []
        var importedTables: [InternalTable] = []
        var importedMemories: [InternalMemory] = []
        var importedGlobals: [InternalGlobal] = []
        var importedGlobalTypes: [GlobalType] = []
        var importedTags: [InternalTag] = []
        // The imported functions a reference to does not have their exact type.
        var inexactFunctionImports: Set<FunctionIndex> = []

        // External values imported in this module should be included in corresponding index spaces before definitions
        // local to to the module are added.
        for importEntry in module.imports {
            guard let (external, allocator) = imports.lookup(module: importEntry.module, name: importEntry.name) else {
                throw WasmKitError(message: .missing(moduleName: importEntry.module, externalName: importEntry.name))
            }
            guard allocator === self else {
                throw WasmKitError(message: .importedEntityFromDifferentStore(importEntry))
            }

            switch (importEntry.descriptor, external) {
            case (.function(let typeIndex), .function(let externalFunc)),
                (.exactFunction(let typeIndex), .function(let externalFunc)):
                let type = externalFunc.type
                guard typeIndex < module.types.count else {
                    throw WasmKitError(message: .indexOutOfBounds("type", typeIndex, max: module.types.count))
                }
                let expected = try canonicalizer.canonicalID(of: typeIndex)
                // An exact import, from the custom descriptors proposal, takes that type only.
                let isExact: Bool
                if case .exactFunction = importEntry.descriptor { isExact = true } else { isExact = false }
                if !isExact {
                    inexactFunctionImports.insert(FunctionIndex(importedFunctions.count))
                }
                guard isExact ? type.id == expected.id : typeRegistry.isSubtype(type.id, of: expected.id) else {
                    throw WasmKitError(
                        message: .incompatibleFunctionType(importEntry, actual: engine.resolveType(type), expected: engine.resolveType(expected))
                    )
                }
                importedFunctions.append(externalFunc)

            case (.table(let tableType), .table(let table)):
                let tableType = try canonicalizer.canonicalize(tableType)
                let provided = table.tableType
                let incompatible = WasmKitError(
                    message: .incompatibleTableType(importEntry, actual: provided, expected: tableType))
                guard tableType.limits.isMemory64 == provided.limits.isMemory64 else { throw incompatible }
                // The table may have grown already, so compare against its current size.
                guard UInt64(table.elementCount) >= tableType.limits.min else { throw incompatible }
                if let importedMax = tableType.limits.max {
                    guard let providedMax = provided.limits.max, providedMax <= importedMax else { throw incompatible }
                }
                // Element types must be equivalent: a table can be both read and written.
                guard tableType.elementType == provided.elementType else { throw incompatible }
                importedTables.append(table)

            case (.memory(let memoryType), .memory(let memory)):
                let limit = memory.withValue { $0.limit }

                // Check shared flag matches
                guard memoryType.shared == limit.shared else {
                    throw WasmKitError(message: .incompatibleMemoryType(importEntry, actual: memoryType, expected: limit))
                }
                // Check memory64 flag matches
                guard memoryType.isMemory64 == limit.isMemory64 else {
                    throw WasmKitError(message: .incompatibleMemoryType(importEntry, actual: memoryType, expected: limit))
                }
                // Page sizes must be the same, as the limits count pages.
                guard memoryType.pageSizeLog2 == limit.pageSizeLog2 else {
                    throw WasmKitError(message: .incompatibleMemoryType(importEntry, actual: memoryType, expected: limit))
                }
                // Check limits compatibility: provided memory must satisfy imported memory type requirements.
                // Note: The memory may have grown already, so compare against the current size.
                let currentSizeInPages = UInt64(memory.withValue { $0.pageCount })
                guard currentSizeInPages >= memoryType.min else {
                    throw WasmKitError(message: .incompatibleMemoryType(importEntry, actual: memoryType, expected: limit))
                }
                // If the imported memory type has a max, the provided memory must have a max and be <= imported max.
                if let importedMax = memoryType.max {
                    guard let providedMax = limit.max, providedMax <= importedMax else {
                        throw WasmKitError(message: .incompatibleMemoryType(importEntry, actual: memoryType, expected: limit))
                    }
                }
                importedMemories.append(memory)

            case (.global(let globalType), .global(let global)):
                let globalType = try canonicalizer.canonicalize(globalType)
                let provided = global.globalType
                // A mutable global can be both read and written, so its type must be
                // equivalent; an immutable one may provide a subtype.
                let matches =
                    switch globalType.mutability {
                    case .variable: provided == globalType
                    case .constant: provided.mutability == .constant && typeRegistry.isSubtype(provided.valueType, of: globalType.valueType)
                    }
                guard matches else {
                    throw WasmKitError(message: .incompatibleGlobalType(importEntry, actual: provided, expected: globalType))
                }
                importedGlobals.append(global)
                importedGlobalTypes.append(globalType)

            case (.tag(let typeIndex), .tag(let tag)):
                guard typeIndex < module.types.count else {
                    throw WasmKitError(message: .indexOutOfBounds("type", typeIndex, max: module.types.count))
                }
                let expected = try canonicalizer.canonicalID(of: typeIndex)
                guard expected == tag.type else {
                    throw WasmKitError(
                        message: .incompatibleFunctionType(importEntry, actual: engine.resolveType(tag.type), expected: engine.resolveType(expected))
                    )
                }
                importedTags.append(tag)

            default:
                throw WasmKitError(message: .incompatibleType(importEntry, entity: external))
            }
        }

        func allocateEntities<EntityHandle, Internals: Collection>(
            imports: [EntityHandle],
            internals: Internals, allocateHandle: (Internals.Element, Int) throws -> EntityHandle
        ) rethrows -> ImmutableArray<EntityHandle> {
            return try ImmutableArray<EntityHandle>(allocator: arrayAllocator, count: imports.count + internals.count) { buffer in
                for (index, importedEntity) in imports.enumerated() {
                    buffer.initializeElement(at: index, to: importedEntity)
                }
                for (internalIndex, internalEntity) in internals.enumerated() {
                    let index = imports.count + internalIndex
                    let allocated = try allocateHandle(internalEntity, index)
                    buffer.initializeElement(at: index, to: allocated)
                }
            }
        }

        // Uninitialized instance
        let instancePointer = instances.allocate()
        var instanceInitialized = false
        defer {
            // If the instance is not initialized due to an exception, initialize it with an empty instance
            // to allow bump deallocation by the bump allocator.
            // This is not optimal as it leaves an empty instance without deallocating the space but
            // good at code simplicity.
            if !instanceInitialized {
                instancePointer.initialize(to: .empty)
            }
        }
        let instanceHandle = InternalInstance(unsafe: instancePointer)

        // Step 2.
        let functions = try allocateEntities(
            imports: importedFunctions,
            internals: module.functions,
            allocateHandle: { f, index in
                let type = try canonicalizer.canonicalID(of: f.typeIndex)
                return allocate(function: f, type: type, index: FunctionIndex(index), instance: instanceHandle)
            }
        )

        // Function indices `ref.func` may name. Indices rather than functions: the same host
        // function imported twice is two indices, and only a declared one may be referenced.
        var functionRefs: Set<FunctionIndex> = []
        // Table initializers can only read imported globals, a global initializer can also read
        // the globals defined before it, and element segments can read every global. Both
        // contexts gain each global as it is allocated.
        var constEvalContext = ConstEvaluationContext(
            typeRegistry: typeRegistry,
            canonicalizer: canonicalizer,
            gcHeap: gcHeap,
            functions: functions,
            globals: importedGlobals,
            onFunctionReferenced: { index in
                functionRefs.insert(index)
            }
        )
        var constTypeContext = ConstExpressionTypeContext(
            canonicalizer: canonicalizer, typeRegistry: typeRegistry, functions: functions, globalTypes: importedGlobalTypes,
            hasExactTypes: module.features.contains(.customDescriptors), inexactFunctionImports: inexactFunctionImports
        )

        // Step 3.
        let tables = try allocateEntities(
            imports: importedTables,
            internals: Array(zip(module.internalTables, module.tableInitializers)),
            allocateHandle: { table, _ in
                let (tableType, initializer) = table
                let canonicalType = try canonicalizer.canonicalize(tableType)
                var initialValue: Reference?
                if let initializer {
                    let expectedType = ValueType.ref(canonicalType.elementType)
                    try initializer.checkType(expectedType, context: constTypeContext)
                    guard case .ref(let reference) = try initializer.evaluate(context: constEvalContext, expectedType: expectedType) else {
                        preconditionFailure("a reference-typed constant expression produced a non-reference")
                    }
                    initialValue = reference
                }
                return try allocate(tableType: canonicalType, initialValue: initialValue, resourceLimiter: resourceLimiter)
            }
        )

        // Step 4.
        let memories = try allocateEntities(
            imports: importedMemories,
            internals: module.internalMemories,
            allocateHandle: { m, _ in try allocate(memoryType: m, engineConfiguration: engine.configuration, resourceLimiter: resourceLimiter) }
        )

        // Step 5.
        let globals = try allocateEntities(
            imports: importedGlobals,
            internals: module.globals,
            allocateHandle: { global, _ in
                let globalType = try canonicalizer.canonicalize(global.type)
                try global.initializer.checkType(globalType.valueType, context: constTypeContext)
                let initialValue = try global.initializer.evaluate(
                    context: constEvalContext, expectedType: globalType.valueType
                )
                let allocated = try allocate(globalType: globalType, initialValue: initialValue)
                constEvalContext.globals.append(allocated)
                constTypeContext.globalTypes.append(globalType)
                return allocated
            }
        )

        // Allocate tags.
        let tags = try allocateEntities(
            imports: importedTags,
            internals: module.tagTypes[module.moduleImports.numberOfTags...],
            allocateHandle: { typeIndex, _ in
                return allocate(tagType: try canonicalizer.canonicalID(of: typeIndex))
            }
        )

        // Step 6.
        let elements = try ImmutableArray<InternalElementSegment>(allocator: arrayAllocator, count: module.elements.count) { buffer in
            for (index, element) in module.elements.enumerated() {
                let elementType = try canonicalizer.canonicalize(element.type)
                for item in element.initializer {
                    try item.checkType(.ref(elementType), context: constTypeContext)
                }
                let references: [Reference]
                switch element.mode {
                case .passive:
                    references = try element.evaluateInits(context: constEvalContext, type: elementType)
                case .active, .declarative:
                    // Both are dropped once the module is instantiated. `Module.instantiate`
                    // evaluates the active ones as it writes them into their tables. The
                    // functions they name are declared for `ref.func` all the same.
                    for item in element.initializer {
                        for case .refFunc(let functionIndex) in item {
                            functionRefs.insert(functionIndex)
                        }
                    }
                    references = []
                }
                let handle = allocate(elementType: elementType, references: references)
                buffer.initializeElement(at: index, to: handle)
            }
        }

        // Step 13.
        let dataSegments = ImmutableArray<InternalDataSegment>(allocator: arrayAllocator, count: module.data.count) { buffer in
            for (index, datum) in module.data.enumerated() {
                let segment: InternalDataSegment
                switch datum {
                case .passive(let bytes):
                    segment = allocate(bytes: bytes)
                case .active:
                    // Active segments are copied into memories while instantiation
                    // They are semantically dropped after instantiation, so we don't
                    // need them at runtime
                    segment = allocate(bytes: [])
                }
                buffer.initializeElement(at: index, to: segment)
            }
        }

        func createExportValue(_ export: WasmParser.Export) throws -> InternalExternalValue {
            switch export.descriptor {
            case .function(let index):
                let handle = try functions[validating: Int(index)]
                return .function(handle)
            case .table(let index):
                let handle = try tables[validating: Int(index)]
                return .table(handle)
            case .memory(let index):
                let handle = try memories[validating: Int(index), MemoryEntity.createOutOfBoundsError]
                return .memory(handle)
            case .global(let index):
                let handle = try globals[validating: Int(index)]
                return .global(handle)
            case .tag(let index):
                let handle = try tags[validating: Int(index)]
                return .tag(handle)
            }
        }

        let exports: [ExternalName: InternalExternalValue] = try module.exports.reduce(into: [:]) { result, export in
            let name = ExternalName(export.name)
            guard result[name] == nil else {
                throw WasmKitError(message: .duplicateExportName(name: export.name))
            }
            result[name] = try createExportValue(export)
            // An exported function counts as declared for `ref.func`.
            if case .function(let index) = export.descriptor {
                functionRefs.insert(index)
            }
        }

        // Steps 20-21.
        let instanceEntity = InstanceEntity(
            types: canonicalizer.typeIDs.map { typeRegistry.definition(of: $0.id).composite },
            typeIDs: canonicalizer.typeIDs,
            typeRegistry: typeRegistry,
            functions: functions,
            tables: tables,
            memories: memories,
            globals: globals,
            globalTypes: importedGlobalTypes + globals.dropFirst(importedGlobals.count).map(\.globalType),
            tags: tags,
            elementSegments: elements,
            dataSegments: dataSegments,
            exports: exports,
            functionRefs: functionRefs,
            inexactFunctionImports: inexactFunctionImports,
            features: module.features,
            dataCount: module.dataCount,
            isDebuggable: isDebuggable,
            instructionMapping: .init()
        )
        instancePointer.initialize(to: instanceEntity)
        instanceInitialized = true
        return instanceHandle
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#alloc-func>
    private func allocate(
        function: GuestFunction,
        type: InternedFuncType,
        index: FunctionIndex,
        instance: InternalInstance
    ) -> InternalFunction {
        let code = InternalUncompiledCode(unsafe: codes.allocate(initializing: function.code))
        let pointer = functions.allocate(
            initializing: WasmFunctionEntity(
                index: index, type: type,
                code: code,
                instance: instance
            )
        )
        return InternalFunction.wasm(EntityHandle(unsafe: pointer))
    }

    internal func allocate(
        type: FunctionType,
        implementation: @escaping Function.RawImplementation,
        engine: Engine
    ) -> InternalFunction {
        let pointer = hostFunctions.allocate(
            initializing: HostFunctionEntity(
                type: engine.internType(type),
                parameterTypes: type.parameters,
                resultTypes: type.results,
                layout: ParameterAreaLayout(type: type),
                implementation: implementation
            )
        )
        return InternalFunction.host(EntityHandle(unsafe: pointer))
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#alloc-table>
    func allocate(tableType: TableType, initialValue: Reference? = nil, resourceLimiter: any ResourceLimiter) throws -> InternalTable {
        let pointer = try tables.allocate(
            initializing: TableEntity(tableType, elementTop: typeRegistry.top(of: tableType.elementType.heapType), initialValue: initialValue, resourceLimiter: resourceLimiter))
        return InternalTable(unsafe: pointer)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#alloc-mem>
    func allocate(memoryType: MemoryType, engineConfiguration: EngineConfiguration, resourceLimiter: any ResourceLimiter) throws -> InternalMemory {
        let pointer = try memories.allocate(initializing: MemoryEntity(memoryType, engineConfiguration: engineConfiguration, resourceLimiter: resourceLimiter))
        return InternalMemory(unsafe: pointer)
    }

    #if os(macOS)
        /// Allocate a memory entity wrapping an existing shared memory storage.
        ///
        /// Used by `wasi_thread_spawn` to provide the same shared memory as an
        /// import to child Store instances.
        func allocate(memoryType: MemoryType, sharedStorage: SharedMemoryStorage) -> InternalMemory {
            let pointer = memories.allocate(
                initializing: MemoryEntity(memoryType, sharedStorage: sharedStorage)
            )
            return InternalMemory(unsafe: pointer)
        }
    #endif

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#alloc-global>
    func allocate(globalType: GlobalType, initialValue: Value) throws -> InternalGlobal {
        let pointer = try globals.allocate(initializing: GlobalEntity(globalType: globalType, initialValue: initialValue, typeRegistry: typeRegistry))
        return InternalGlobal(unsafe: pointer)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#alloc-tag>
    func allocate(tagType: InternedFuncType) -> InternalTag {
        let pointer = tags.allocate(initializing: TagEntity(type: tagType))
        return InternalTag(unsafe: pointer)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#element-segments>
    private func allocate(elementType: ReferenceType, references: [Reference]) -> InternalElementSegment {
        let pointer = elements.allocate(initializing: ElementSegmentEntity(type: elementType, references: references))
        return InternalElementSegment(unsafe: pointer)
    }

    /// > Note:
    /// <https://webassembly.github.io/spec/core/exec/modules.html#data-segments>
    private func allocate(bytes: ArraySlice<UInt8>) -> InternalDataSegment {
        let pointer = datas.allocate(initializing: DataSegmentEntity(data: bytes))
        return EntityHandle(unsafe: pointer)
    }
}

// MARK: - Component Model Allocation

#if ComponentModel
    extension StoreAllocator {
        /// Allocates a new component instance with the given entity.
        func allocate(componentInstance: ComponentInstanceEntity) -> InternalComponentInstance {
            let pointer = componentInstances.allocate(initializing: componentInstance)
            return InternalComponentInstance(unsafe: pointer)
        }

        /// Allocates a new component function with the given entity.
        func allocate(componentFunction: ComponentFunctionEntity) -> InternalComponentFunction {
            let pointer = componentFunctions.allocate(initializing: componentFunction)
            return InternalComponentFunction(unsafe: pointer)
        }

        /// Allocates a synthetic core instance with the given exports.
        /// Used for inline export instances in Component Model.
        func allocateSyntheticCoreInstance(exports: [ExternalName: InternalExternalValue]) -> InternalInstance {
            // Create a minimal InstanceEntity with only the exports
            // All other fields are empty/default since this is purely for aggregating exports
            let entity = InstanceEntity(
                types: [],
                typeIDs: [],
                typeRegistry: typeRegistry,
                functions: ImmutableArray(),
                tables: ImmutableArray(),
                memories: ImmutableArray(),
                globals: ImmutableArray(),
                globalTypes: [],
                tags: ImmutableArray(),
                elementSegments: ImmutableArray(),
                dataSegments: ImmutableArray(),
                exports: exports,
                functionRefs: [],
                features: .default,
                dataCount: nil,
                isDebuggable: false,
                instructionMapping: DebuggerInstructionMapping()
            )
            let pointer = instances.allocate(initializing: entity)
            return InternalInstance(unsafe: pointer)
        }
    }
#endif
