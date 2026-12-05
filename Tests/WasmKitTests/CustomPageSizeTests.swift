import Testing
import WAT
import WasmParser

@testable import WasmKit

/// Memories of 1-byte pages, from the custom page sizes proposal.
@Suite
struct CustomPageSizeTests {
    static let features = WasmFeatureSet.default.union([.customPageSizes, .threads])

    static let module = """
        (module
          (memory (export "m") 3 (pagesize 1))
          (func (export "size") (result i32) memory.size)
          (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
          (func (export "load") (param i32) (result i32) (i32.load8_u (local.get 0))))
        """

    /// Bounds are exact under every bounds checking mode, though `mprotect` commits whole host
    /// pages: a memory of 1-byte pages is not backed by it.
    @Test(arguments: [EngineConfiguration.MemoryBoundsChecking.software, .mprotect])
    func boundsAreExact(boundsChecking: EngineConfiguration.MemoryBoundsChecking) throws {
        var configuration = EngineConfiguration(features: Self.features)
        configuration.memoryBoundsChecking = boundsChecking
        let store = Store(engine: Engine(configuration: configuration))
        let module = try parseWasm(bytes: wat2wasm(Self.module, features: Self.features), features: Self.features)
        let instance = try module.instantiate(store: store)
        let load = try #require(instance.exports[function: "load"])
        let grow = try #require(instance.exports[function: "grow"])
        let size = try #require(instance.exports[function: "size"])

        #expect(try load([.i32(2)]) == [.i32(0)])
        #expect(throws: Trap.self) { try load([.i32(3)]) }
        #expect(try grow([.i32(1)]) == [.i32(3)])
        #expect(try size() == [.i32(4)])
        #expect(try load([.i32(3)]) == [.i32(0)])
        #expect(throws: Trap.self) { try load([.i32(4)]) }
        #expect(try #require(instance.exports[memory: "m"]).byteCount == 4)
    }

    @Test
    func featureIsRequired() throws {
        let bytes = try wat2wasm("(module (memory 1 (pagesize 1)))", features: Self.features)
        #expect(throws: (any Error).self) { try parseWasm(bytes: bytes) }
    }

    @Test
    func hostCreatedMemoryHasThePageSize() throws {
        let store = Store(engine: Engine(configuration: EngineConfiguration(features: Self.features)))
        let memory = try Memory(store: store, type: MemoryType(min: 5, max: 10, pageSizeLog2: 0))
        #expect(memory.byteCount == 5)
        #expect(memory.type.pageSize == 1)
    }

    @Test
    func sharedMemoryWithCustomPageSizeIsRefused() throws {
        let store = Store(engine: Engine(configuration: EngineConfiguration(features: Self.features)))
        #expect(throws: (any Error).self) {
            try Memory(store: store, type: MemoryType(min: 1, max: 1, shared: true, pageSizeLog2: 0))
        }
    }
}
