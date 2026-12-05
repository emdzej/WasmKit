import WasmParser

/// Checks the `metadata.code.branch_hint` custom section of the branch hinting proposal.
///
/// A hint says whether a branch is likely to be taken. It does not change what a module does, so the
/// interpreter makes no use of it. The proposal does have a module with a hint that is not well
/// formed, or that is not on an `if` or `br_if`, be invalid, and so this is checked.
///
/// > Note: <https://github.com/WebAssembly/branch-hinting>
enum BranchHints {
    static let sectionName = "metadata.code.branch_hint"

    /// Checks `section` against the functions of the module.
    ///
    /// - Parameters:
    ///   - section: The contents of the custom section: for each function with hints, the function's
    ///     index, then for each hint the offset of its instruction from the start of the function body,
    ///     which is at its local declarations, the size of the hint, which is 1, and the hint.
    ///   - importedFunctionCount: How many functions are imported, as a hint is by function index.
    ///   - codes: The bodies of the functions the module defines.
    static func validate(section: ArraySlice<UInt8>, importedFunctionCount: Int, codes: [Code]) throws(WasmKitError) {
        var reader = Reader(bytes: section)
        let functionCount = try reader.readU32()
        var lastFunctionIndex: Int?
        for _ in 0..<functionCount {
            let functionIndex = Int(try reader.readU32())
            // Functions come in increasing order, each once, and so do the hints of one.
            guard lastFunctionIndex.map({ functionIndex > $0 }) ?? true else {
                throw WasmKitError("@metadata.code.branch_hint: function \(functionIndex) out of order")
            }
            lastFunctionIndex = functionIndex
            guard functionIndex >= importedFunctionCount, functionIndex - importedFunctionCount < codes.count else {
                throw WasmKitError("@metadata.code.branch_hint: function \(functionIndex) is not defined by the module")
            }
            let code = codes[functionIndex - importedFunctionCount]
            let hintCount = try reader.readU32()
            var offsets: [Int] = []
            for _ in 0..<hintCount {
                let offset = Int(try reader.readU32())
                guard try reader.readU32() == 1 else {
                    throw WasmKitError("@metadata.code.branch_hint: a hint is one byte")
                }
                guard try reader.readByte() <= 1 else {
                    throw WasmKitError("@metadata.code.branch_hint: unknown hint")
                }
                guard offsets.last.map({ offset > $0 }) ?? true else {
                    throw WasmKitError("@metadata.code.branch_hint: offset \(offset) of function \(functionIndex) out of order")
                }
                offsets.append(offset)
            }
            if offsets.isEmpty { continue }
            var scanner = BranchScanner(bodyStart: code.bodyStart)
            var parser = ExpressionParser(code: code)
            while let visit = try WasmKitError.wrap({ () throws(WasmParserError) in try parser.parse() }) {
                try visit(visitor: &scanner)
            }
            for offset in offsets where !scanner.branches.contains(offset) {
                throw WasmKitError("@metadata.code.branch_hint: invalid target, offset \(offset) of function \(functionIndex) is not an `if` or `br_if`")
            }
        }
        guard reader.bytes.isEmpty else {
            throw WasmKitError("@metadata.code.branch_hint: unexpected data after the last function")
        }
    }

    /// Finds the offsets, from the start of the function body, of the instructions a hint can be on.
    private struct BranchScanner: AnyInstructionVisitor {
        typealias VisitorError = WasmKitError
        var binaryOffset: Int = 0
        let bodyStart: Int
        var branches: Set<Int> = []

        mutating func visit(_ instruction: WasmParser.Instruction) {
            switch instruction {
            case .if, .brIf: branches.insert(binaryOffset - bodyStart)
            default: break
            }
        }
    }

    private struct Reader {
        var bytes: ArraySlice<UInt8>

        mutating func readByte() throws(WasmKitError) -> UInt8 {
            guard let byte = bytes.popFirst() else {
                throw WasmKitError("@metadata.code.branch_hint: unexpected end of section")
            }
            return byte
        }

        /// An unsigned LEB128 integer of at most 32 bits.
        mutating func readU32() throws(WasmKitError) -> UInt32 {
            var result: UInt64 = 0
            for index in 0..<5 {
                let byte = try readByte()
                result |= UInt64(byte & 0x7F) << UInt64(7 * index)
                if byte & 0x80 == 0 {
                    guard result <= UInt64(UInt32.max) else { break }
                    return UInt32(result)
                }
            }
            throw WasmKitError("@metadata.code.branch_hint: malformed integer")
        }
    }
}
