/// A type representing a `canonopt` values supplied to currently-executing
/// `canon lift` or `canon lower`.
/// > Note:
/// <https://github.com/WebAssembly/component-model/blob/main/design/mvp/CanonicalABI.md#runtime-state>
public struct CanonicalOptions {
    /// A type of string encoding used in the Component Model.
    public enum StringEncoding {
        /// UTF-8
        case utf8
        /// UTF-16
        case utf16
        /// Dynamic encoding of Latin-1 or UTF-16
        case latin1OrUTF16
    }

    /// The memory address used for lifting or lowering operations.
    public let memory: Memory
    /// The string encoding used for lifting or lowering string values.
    public let stringEncoding: StringEncoding
    /// The realloc function address used for lifting or lowering values.
    public let realloc: Function?
    /// The function address called when a lifted/lowered function returns.
    public let postReturn: Function?

    public init(
        memory: Memory, stringEncoding: StringEncoding,
        realloc: Function?, postReturn: Function?
    ) {
        self.memory = memory
        self.stringEncoding = stringEncoding
        self.realloc = realloc
        self.postReturn = postReturn
    }

    /// Guesses the options of a core module that follows the `cabi_*` naming convention: its
    /// `memory`, `cabi_realloc` and `cabi_post_<export>` exports, and UTF-8 strings. Host code
    /// that WITOverlayGenerator generates calls such modules directly. A component carries its
    /// real options in its `(canon lift)` and `(canon lower)`, which `ComponentLoader` uses.
    ///
    /// - Throws: `CanonicalABIError` if the instance exports no `memory`.
    public static func _derive(from instance: Instance, exportName: String) throws -> CanonicalOptions {
        guard case .memory(let memory) = instance.exports["memory"] else {
            throw CanonicalABIError(description: "Missing required \"memory\" export")
        }
        return CanonicalOptions(
            memory: memory, stringEncoding: .utf8,
            realloc: instance.exportedFunction(name: "cabi_realloc"),
            postReturn: instance.exportedFunction(name: "cabi_post_\(exportName)"))
    }
}
