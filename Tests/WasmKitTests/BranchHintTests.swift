import Testing
import WAT
import WasmParser

@testable import WasmKit

/// A module's `metadata.code.branch_hint` section is checked, and the hints change nothing it does.
@Suite
struct BranchHintTests {
    /// A function with an `if` at offset 5 of its body, a `br_if` at offset 12, and a `nop` at 14.
    static let body = """
        (func (export "f") (param i32) (result i32)
          local.get 0
          (@metadata.code.branch_hint "\\01") if
            nop
          end
          i32.const 7)
        """

    static func sectionBytes(function: UInt8 = 0, offset: UInt8, size: UInt8 = 1, hint: UInt8 = 1) -> [UInt8] {
        [UInt8(Array("metadata.code.branch_hint".utf8).count)] + Array("metadata.code.branch_hint".utf8)
            + [0x01, function, 0x01, offset, size, hint]
    }

    /// `bytes` with a hint section, with the given contents, placed before its code section.
    static func moduleWith(hint: [UInt8], in bytes: [UInt8]) throws -> [UInt8] {
        // A module without hints, as `(module (func ...))` has its code section last.
        let codeSection = try #require(bytes.firstIndex(of: 0x0a))
        return Array(bytes[..<codeSection]) + [0x00, UInt8(hint.count)] + hint + Array(bytes[codeSection...])
    }

    @Test
    func hintsDoNotChangeBehavior() throws {
        let module = try parseWasm(bytes: wat2wasm("(module \(Self.body))"))
        let store = Store(engine: Engine())
        let instance = try module.instantiate(store: store)
        let f = try #require(instance.exports[function: "f"])
        #expect(try f([.i32(0)]) == [.i32(7)])
        #expect(try f([.i32(1)]) == [.i32(7)])
    }

    @Test
    func hintsOnABranchAreValid() throws {
        // `local.get 0` is at offset 2 of the body, after one `0x00` local declaration count.
        let plain = try wat2wasm("(module (func (param i32) local.get 0 if end))")
        _ = try parseWasm(bytes: Self.moduleWith(hint: Self.sectionBytes(offset: 3), in: plain))
    }

    @Test(arguments: [
        ("a hint on an instruction that is no branch", BranchHintTests.sectionBytes(offset: 1)),
        ("an offset in the middle of an instruction", BranchHintTests.sectionBytes(offset: 4)),
        ("an offset past the function", BranchHintTests.sectionBytes(offset: 100)),
        ("a function that is not there", BranchHintTests.sectionBytes(function: 1, offset: 3)),
        ("a hint of a size other than one", BranchHintTests.sectionBytes(offset: 3, size: 2)),
        ("a hint that is neither 0 nor 1", BranchHintTests.sectionBytes(offset: 3, hint: 2)),
    ])
    func invalidHintsAreRejected(reason: String, section: [UInt8]) throws {
        let plain = try wat2wasm("(module (func (param i32) local.get 0 if end))")
        let bytes = try Self.moduleWith(hint: section, in: plain)
        #expect(throws: (any Error).self, "\(reason)") { try parseWasm(bytes: bytes) }
    }

    @Test
    func truncatedSectionIsRejected() throws {
        let plain = try wat2wasm("(module (func (param i32) local.get 0 if end))")
        let section = Array(Self.sectionBytes(offset: 3).dropLast())
        let bytes = try Self.moduleWith(hint: section, in: plain)
        #expect(throws: (any Error).self) { try parseWasm(bytes: bytes) }
    }

    /// The section's name, then `functions`: each a function index and its hints, by offset.
    static func section(_ functions: [(index: UInt8, offsets: [UInt8])]) -> [UInt8] {
        var bytes = [UInt8(Array(BranchHints.sectionName.utf8).count)] + Array(BranchHints.sectionName.utf8)
        bytes.append(UInt8(functions.count))
        for function in functions {
            bytes += [function.index, UInt8(function.offsets.count)]
            for offset in function.offsets { bytes += [offset, 0x01, 0x01] }
        }
        return bytes
    }

    /// Two functions, each with an `if` at offset 3 of its body and a `br_if` at offset 8.
    static let twoFunctions = "(module (func (param i32) local.get 0 if end local.get 0 br_if 0) (func (param i32) local.get 0 if end local.get 0 br_if 0))"

    @Test
    func orderedHintsAreValid() throws {
        let plain = try wat2wasm(Self.twoFunctions)
        _ = try parseWasm(bytes: Self.moduleWith(hint: Self.section([(0, [3, 8]), (1, [3, 8])]), in: plain))
    }

    /// Functions come in increasing order, each once, and so do the hints of one.
    @Test(arguments: [
        ("functions out of order", BranchHintTests.section([(1, [3]), (0, [3])])),
        ("a function twice", BranchHintTests.section([(0, [3]), (0, [8])])),
        ("offsets out of order", BranchHintTests.section([(0, [8, 3])])),
        ("an offset twice", BranchHintTests.section([(0, [3, 3])])),
    ])
    func hintsOutOfOrderAreRejected(reason: String, section: [UInt8]) throws {
        let bytes = try Self.moduleWith(hint: section, in: try wat2wasm(Self.twoFunctions))
        #expect(throws: (any Error).self, "\(reason)") { try parseWasm(bytes: bytes) }
    }

    @Test
    func hintsAfterTheCodeSectionOrTwiceAreRejected() throws {
        let plain = try wat2wasm(Self.twoFunctions)
        let section = Self.section([(0, [3])])
        let after = plain + [0x00, UInt8(section.count)] + section
        #expect(throws: (any Error).self) { try parseWasm(bytes: after) }
        let twice = try Self.moduleWith(hint: section + [0x00, UInt8(section.count)] + section, in: plain)
        #expect(throws: (any Error).self) { try parseWasm(bytes: twice) }
    }
}
