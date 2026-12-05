import WasmTypes

// MARK: - Core Instance Definitions

/// A core instance definition.
/// `core:instance` production rule at https://github.com/WebAssembly/component-model/blob/3a00c74f6f4035240ed6cd96f25ef0b40b0577ab/design/mvp/Explainer.md#instance-definitions
public enum CoreInstanceDefinition {
    /// Instantiate a core module with arguments
    case instantiate(moduleIndex: UInt32, args: [CoreInstantiateArg])
    /// Inline exports forming an instance
    case exports([CoreInlineExport])
}

/// An argument for core module instantiation.
/// `core:instantiatearg` production rule at https://github.com/WebAssembly/component-model/blob/3a00c74f6f4035240ed6cd96f25ef0b40b0577ab/design/mvp/Explainer.md#instance-definitions
public struct CoreInstantiateArg {
    public let name: String
    public let instanceIndex: UInt32

    public init(name: String, instanceIndex: UInt32) {
        self.name = name
        self.instanceIndex = instanceIndex
    }
}

/// An inline export in a core instance.
/// `core:inlineexport` production rule at https://github.com/WebAssembly/component-model/blob/3a00c74f6f4035240ed6cd96f25ef0b40b0577ab/design/mvp/Explainer.md#instance-definitions
public struct CoreInlineExport {
    public let name: String
    public let sort: CoreDefSort
    public let index: UInt32

    public init(name: String, sort: CoreDefSort, index: UInt32) {
        self.name = name
        self.sort = sort
        self.index = index
    }
}

// MARK: - Component Instance Definitions

/// A component instance definition (from binary section 5).
public enum ComponentInstanceDefinition {
    /// Instantiate a component with arguments
    case instantiate(componentIndex: UInt32, args: [ComponentInstantiateArg])
    /// Inline exports forming an instance
    case exports([ComponentInlineExport])
}

/// An argument for component instantiation.
public struct ComponentInstantiateArg {
    public let name: String
    public let sort: ComponentDefSort
    public let index: UInt32

    public init(name: String, sort: ComponentDefSort, index: UInt32) {
        self.name = name
        self.sort = sort
        self.index = index
    }
}

/// An inline export in a component instance.
public struct ComponentInlineExport {
    public let name: String
    public let sort: ComponentDefSort
    public let index: UInt32

    public init(name: String, sort: ComponentDefSort, index: UInt32) {
        self.name = name
        self.sort = sort
        self.index = index
    }
}

// MARK: - Alias Definitions

/// An alias definition (from binary section 6).
public struct ComponentAlias {
    public let sort: ComponentDefSort
    public let target: ComponentAliasTarget

    public init(sort: ComponentDefSort, target: ComponentAliasTarget) {
        self.sort = sort
        self.target = target
    }
}

/// Target of a component alias.
public enum ComponentAliasTarget {
    /// Export from a component instance
    case export(instanceIndex: UInt32, name: String)
    /// Export from a core instance
    case coreExport(instanceIndex: UInt32, name: String)
    /// Outer scope reference
    case outer(count: UInt32, index: UInt32)
}

// MARK: - Extern Descriptor Types

/// An import declaration in a type.
public struct ComponentImportDecl {
    public let name: String
    public let externDesc: ComponentExternDesc

    public init(name: String, externDesc: ComponentExternDesc) {
        self.name = name
        self.externDesc = externDesc
    }
}

/// An export declaration in a type.
public struct ComponentExportDecl {
    public let name: String
    public let externDesc: ComponentExternDesc

    public init(name: String, externDesc: ComponentExternDesc) {
        self.name = name
        self.externDesc = externDesc
    }
}

/// An extern descriptor for imports/exports.
public enum ComponentExternDesc {
    case coreModule(typeIndex: UInt32)
    case function(typeIndex: UInt32)
    case value(ComponentValueBound)
    case type(ComponentTypeBound)
    case component(typeIndex: UInt32)
    case instance(typeIndex: UInt32)
}

/// A bound on a value type.
public enum ComponentValueBound {
    case eq(valueIndex: UInt32)
    case type(ComponentDefValType)
}

/// A bound on a type.
public enum ComponentTypeBound: Hashable {
    case eq(typeIndex: UInt32)
    case subResource
}

// MARK: - Canonical Definitions

/// A canonical definition (from binary section 8).
public enum CanonicalDefinition {
    /// Lift a core function to a component function
    case lift(
        coreFuncIndex: UInt32,
        options: [CanonicalOption],
        typeIndex: UInt32
    )
    /// Lower a component function to a core function
    case lower(
        funcIndex: UInt32,
        options: [CanonicalOption]
    )
    /// Create a new resource
    case resourceNew(typeIndex: UInt32)
    /// Drop a resource
    case resourceDrop(typeIndex: UInt32)
    /// Get resource representation
    case resourceRep(typeIndex: UInt32)

    // Component Model async built-ins, each a core function. A type index is a `stream` or
    // `future` type's; `cancellable` and `isAsync` are the built-in's `cancellable` and
    // `async` immediates.

    case backpressureSet
    case backpressureInc
    case backpressureDec
    /// `task.return` of a function with the given result type.
    case taskReturn(result: ComponentDefValType?, options: [CanonicalOption])
    case taskCancel
    case contextGet(index: UInt32)
    case contextSet(index: UInt32)
    case threadYield(cancellable: Bool)
    case subtaskCancel(isAsync: Bool)
    case subtaskDrop
    case streamNew(typeIndex: UInt32)
    case streamRead(typeIndex: UInt32, options: [CanonicalOption])
    case streamWrite(typeIndex: UInt32, options: [CanonicalOption])
    case streamCancelRead(typeIndex: UInt32, isAsync: Bool)
    case streamCancelWrite(typeIndex: UInt32, isAsync: Bool)
    case streamDropReadable(typeIndex: UInt32)
    case streamDropWritable(typeIndex: UInt32)
    case futureNew(typeIndex: UInt32)
    case futureRead(typeIndex: UInt32, options: [CanonicalOption])
    case futureWrite(typeIndex: UInt32, options: [CanonicalOption])
    case futureCancelRead(typeIndex: UInt32, isAsync: Bool)
    case futureCancelWrite(typeIndex: UInt32, isAsync: Bool)
    case futureDropReadable(typeIndex: UInt32)
    case futureDropWritable(typeIndex: UInt32)
    case errorContextNew(options: [CanonicalOption])
    case errorContextDebugMessage(options: [CanonicalOption])
    case errorContextDrop
    case waitableSetNew
    case waitableSetWait(cancellable: Bool, memoryIndex: UInt32)
    case waitableSetPoll(cancellable: Bool, memoryIndex: UInt32)
    case waitableSetDrop
    case waitableJoin
    case threadIndex
    /// `thread.new-indirect` of a core function type, calling through a core table.
    case threadNewIndirect(typeIndex: UInt32, tableIndex: UInt32)
    case threadSwitchTo(cancellable: Bool)
    case threadSuspend(cancellable: Bool)
    case threadResumeLater
    case threadYieldTo(cancellable: Bool)
}

/// A canonical option.
public enum CanonicalOption {
    case utf8
    case utf16
    case latin1UTF16
    case memory(memoryIndex: UInt32)
    case realloc(funcIndex: UInt32)
    case postReturn(funcIndex: UInt32)
    case async
    case callback(funcIndex: UInt32)
}

// MARK: - Start Definition

/// A start definition (from binary section 9).
public struct ComponentStart {
    public let funcIndex: UInt32
    public let args: [UInt32]
    public let resultCount: UInt32

    public init(funcIndex: UInt32, args: [UInt32], resultCount: UInt32) {
        self.funcIndex = funcIndex
        self.args = args
        self.resultCount = resultCount
    }
}

// MARK: - Import/Export Definitions

/// An import definition (from binary section 10).
public struct ComponentImportDef {
    public let name: String
    public let externDesc: ComponentExternDesc

    public init(name: String, externDesc: ComponentExternDesc) {
        self.name = name
        self.externDesc = externDesc
    }
}

/// An export definition (from binary section 11).
public struct ComponentExportDef {
    public let name: String
    public let sort: ComponentDefSort
    public let index: UInt32
    public let externDesc: ComponentExternDesc?

    public init(name: String, sort: ComponentDefSort, index: UInt32, externDesc: ComponentExternDesc?) {
        self.name = name
        self.sort = sort
        self.index = index
        self.externDesc = externDesc
    }
}

/// A value definition (from binary section 12).
public struct ComponentValueDef {
    public let type: ComponentDefValType
    public let value: [UInt8]  // Raw bytes, interpretation depends on type

    public init(type: ComponentDefValType, value: [UInt8]) {
        self.type = type
        self.value = value
    }
}
