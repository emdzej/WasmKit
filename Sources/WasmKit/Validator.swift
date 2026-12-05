import WasmParser

/// Validates instructions within a given context.
struct InstructionValidator {
    let context: InternalInstance

    /// - Parameter isAtomic: Atomic accesses must be naturally aligned exactly, where other
    ///   accesses may declare a smaller alignment.
    func validateMemArg(_ memarg: MemArg, naturalAlignment: Int, isAtomic: Bool = false) throws(WasmKitError) {
        if memarg.align > naturalAlignment || (isAtomic && memarg.align != naturalAlignment) {
            throw WasmKitError(message: .invalidMemArgAlignment(memarg: memarg, naturalAlignment: naturalAlignment))
        }
        // With memory64 enabled the parser reads every offset as u64, so a 32-bit memory's
        // offset range is checked here.
        if memarg.offset > UInt32.max, try !context.isMemory64(memoryIndex: memarg.memory) {
            throw WasmKitError(message: .memArgOffsetOutOfRange(offset: memarg.offset))
        }
    }

    func validateGlobalSet(_ type: GlobalType) throws(WasmKitError) {
        switch type.mutability {
        case .constant:
            throw WasmKitError(message: .globalSetConstant)
        case .variable:
            break
        }
    }

    func validateTableInit(elemIndex: UInt32, table: UInt32) throws(WasmKitError) {
        let tableType = try context.tableType(table)
        let elementType = try context.elementType(elemIndex)
        guard context.typeRegistry.isSubtype(elementType, of: tableType.elementType) else {
            throw WasmKitError(
                message: .tableElementTypeMismatch(tableType: "\(tableType.elementType)", elementType: "\(elementType)")
            )
        }
    }

    func validateTableCopy(dest: UInt32, source: UInt32) throws(WasmKitError) {
        let tableType1 = try context.tableType(source)
        let tableType2 = try context.tableType(dest)
        guard context.typeRegistry.isSubtype(tableType1.elementType, of: tableType2.elementType) else {
            throw WasmKitError(
                message:
                    .tableElementTypeMismatch(
                        tableType: "\(tableType1.elementType)",
                        elementType: "\(tableType2.elementType)"
                    )
            )
        }
    }

    /// Checks that `call_indirect` can call through the table's elements.
    func validateCallIndirectTable(_ table: UInt32) throws(WasmKitError) {
        let elementType = try context.tableType(table).elementType
        guard context.typeRegistry.isSubtype(elementType, of: .funcRef) else {
            throw WasmKitError(message: .tableElementTypeMismatch(tableType: "\(elementType)", elementType: "funcref"))
        }
    }

    func validateRefFunc(functionIndex: UInt32) throws(WasmKitError) {
        try context.validateFunctionIndex(functionIndex)
    }

    func validateDataSegment(_ dataIndex: DataIndex) throws(WasmKitError) {
        guard let dataCount = context.dataCount else {
            throw WasmKitError(message: .dataCountSectionRequired)
        }
        guard dataIndex < dataCount else {
            throw WasmKitError(message: .indexOutOfBounds("data", dataIndex, max: dataCount))
        }
    }

    func validateReturnCallLike(calleeType: FunctionType, callerType: FunctionType) throws(WasmKitError) {
        guard context.typeRegistry.isSubtype(calleeType.results, of: callerType.results) else {
            throw WasmKitError(
                message: .typeMismatchOnReturnCall(expected: callerType.results, actual: calleeType.results)
            )
        }
    }
}

/// Validates a WebAssembly module.
struct ModuleValidator {
    let module: Module
    init(module: Module) {
        self.module = module
    }

    func validate() throws(WasmKitError) {
        if module.memoryTypes.count > 1 && !module.features.contains(.multiMemory) {
            throw WasmKitError(message: .multipleMemoriesNotPermitted)
        }
        // Multiple tables are allowed with reference types feature
        if module.tableTypes.count > 1 && !module.features.contains(.referenceTypes) {
            throw WasmKitError(message: .multipleTablesNotPermitted)
        }
        for memoryType in module.memoryTypes {
            try Self.checkMemoryType(memoryType, features: module.features)
        }
        for tableType in module.tableTypes {
            try Self.checkTableType(tableType, features: module.features)
        }
        for (tableType, initializer) in zip(module.internalTables, module.tableInitializers) {
            // Without an initializer, elements start out null.
            guard initializer != nil || tableType.elementType.isNullable else {
                throw WasmKitError(message: .nonNullableTableWithoutInitializer(elementType: tableType.elementType))
            }
        }
        for tagTypeIndex in module.tagTypes {
            let tagType = try module.types.functionType(at: tagTypeIndex)
            guard tagType.results.isEmpty else {
                throw WasmKitError(message: .nonEmptyTagResultType)
            }
        }
        try checkStartFunction()
    }

    func checkStartFunction() throws(WasmKitError) {
        if let startFunction = module.start {
            let type = try module.resolveFunctionType(startFunction)
            guard type.parameters.isEmpty, type.results.isEmpty else {
                throw WasmKitError(message: .startFunctionInvalidParameters())
            }
        }
    }

    static func checkMemoryType(_ type: MemoryType, features: WasmFeatureSet) throws(WasmKitError) {
        try checkLimit(type)

        if type.isMemory64 {
            guard features.contains(.memory64) else {
                throw WasmKitError(message: .memory64FeatureRequired)
            }
        }

        if type.pageSizeLog2 != Limits.defaultPageSizeLog2 {
            guard features.contains(.customPageSizes) else {
                throw WasmKitError(message: .customPageSizesFeatureRequired)
            }
            guard type.pageSizeLog2 == 0 else {
                throw WasmKitError(message: .invalidCustomPageSize(log2: type.pageSizeLog2))
            }
        }

        let hardMax = MemoryEntity.maxPageCount(isMemory64: type.isMemory64, pageSizeLog2: type.pageSizeLog2)

        if type.min > hardMax {
            throw WasmKitError(message: .sizeMinimumExceeded(max: hardMax))
        }

        if let max = type.max, max > hardMax {
            throw WasmKitError(message: .sizeMaximumExceeded(max: hardMax))
        }

        if type.shared {
            guard features.contains(.threads) else {
                throw WasmKitError(message: .threadsFeatureRequiredForSharedMemories)
            }
            guard type.max != nil else {
                throw WasmKitError(message: .sharedMemoryMustHaveMaximum)
            }
        }
    }

    static func checkTableType(_ type: TableType, features: WasmFeatureSet) throws(WasmKitError) {
        if type.elementType != .funcRef, !features.contains(.referenceTypes) {
            throw WasmKitError(message: .referenceTypesFeatureRequiredForNonFuncrefTables)
        }
        try checkLimit(type.limits)

        if type.limits.isMemory64 {
            guard features.contains(.memory64) else {
                throw WasmKitError(message: .memory64FeatureRequired)
            }
        }

        let hardMax = TableEntity.maxSize(isMemory64: type.limits.isMemory64)

        if type.limits.min > hardMax {
            throw WasmKitError(message: .sizeMinimumExceeded(max: hardMax))
        }

        if let max = type.limits.max, max > hardMax {
            throw WasmKitError(message: .sizeMaximumExceeded(max: hardMax))
        }
    }

    private static func checkLimit(_ limit: Limits) throws(WasmKitError) {
        guard let max = limit.max else { return }
        if limit.min > max {
            throw WasmKitError(message: .sizeMinimumMustNotExceedMaximum)
        }
    }
}

extension WasmTypes.Reference {
    /// Whether the reference is a value of the given canonical reference type.
    func matches(_ type: WasmTypes.ReferenceType, in registry: TypeRegistry) -> Bool {
        let top = registry.top(of: type.heapType)
        switch self {
        case .function(nil), .extern(nil), .exception(nil), .any(nil):
            // Every hierarchy has the same null, so only the type's hierarchy tells which it is.
            guard type.isNullable else { return false }
            switch self {
            case .function: return top == .funcRef
            case .exception: return top == .exnRef
            default: return top == .any || top == .externRef
            }
        case .function(let address?):
            guard top == .funcRef else { return false }
            let value = UntypedValue(storage: UInt64(UInt(bitPattern: address)))
            return CastTarget(type, registry: registry).matches(value, registry: registry)
        case .exception:
            return top == .exnRef && type.heapType == .abstract(.exnRef)
        case .extern, .any:
            // `extern.convert_any` and `any.convert_extern` keep a value as it is, so the value
            // of either hierarchy is one of the other too.
            guard top == .any || top == .externRef else { return false }
            if top == .externRef { return type.heapType == .abstract(.externRef) }
            return CastTarget(type, registry: registry).matches(UntypedValue(.ref(self)), registry: registry)
        }
    }

    /// Checks if the reference type matches the expected type.
    func checkType(_ type: WasmTypes.ReferenceType, in registry: TypeRegistry) throws(WasmKitError) {
        guard matches(type, in: registry) else {
            throw WasmKitError(message: .expectTypeButGot(expected: "\(type)", got: "\(self)"))
        }
    }
}

extension Value {
    /// Whether the value is a value of the given canonical type.
    func matches(_ type: WasmTypes.ValueType, in registry: TypeRegistry) -> Bool {
        switch (self, type) {
        case (.i32, .i32), (.i64, .i64), (.f32, .f32), (.f64, .f64), (.v128, .v128): return true
        case (.ref(let ref), .ref(let refType)): return ref.matches(refType, in: registry)
        default: return false
        }
    }

    /// Checks if the value type matches the expected type.
    func checkType(_ type: WasmTypes.ValueType, in registry: TypeRegistry) throws(WasmKitError) {
        guard matches(type, in: registry) else {
            throw WasmKitError(message: .expectTypeButGot(expected: "\(type)", got: "\(self)"))
        }
    }
}
