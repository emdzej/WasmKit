import Foundation
import Synchronization
import Testing
import WAT
import WasmParser

@testable import WasmKit

/// Memories of 1-byte pages, from the custom page sizes proposal.
@Suite
struct CustomPageSizeTests {
    static let features = WasmFeatureSet.default.union([.customPageSizes, .threads])
    /// Shared memories need mprotect-based bounds checking, which the engine turns off under
    /// the address sanitizer.
    static let sharedMemoryAvailable = !Engine.isAddressSanitizerEnabled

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

    #if os(macOS) || os(Linux)
        /// A shared memory of 1-byte pages is bounded exactly, though it ends inside a host page
        /// where no guard page can bound it, by every kind of access, across growths that cross
        /// host pages.
        @Test(.enabled(if: Self.sharedMemoryAvailable, "shared memory needs mprotect bounds checking, off under ASan"))
        func sharedMemoryBoundsAreExact() throws {
            var configuration = EngineConfiguration(features: Self.features.union(.simd))
            configuration.memoryBoundsChecking = .mprotect
            let store = Store(engine: Engine(configuration: configuration))
            let wat = """
                (module
                  (memory 3 200000 shared (pagesize 1))
                  (func (export "grow") (param i32) (result i32) (memory.grow (local.get 0)))
                  (func (export "load") (param i32) (result i32) (i32.load8_u (local.get 0)))
                  (func (export "store") (param i32) (i32.store8 (local.get 0) (i32.const 7)))
                  (func (export "atomic") (param i32) (result i32) (i32.atomic.rmw8.add_u (local.get 0) (i32.const 1)))
                  (func (export "simd") (param i32) (result i32) (i8x16.extract_lane_u 0 (v128.load (local.get 0))))
                  (func (export "notify") (param i32) (result i32) (memory.atomic.notify (local.get 0) (i32.const 1))))
                """
            let features = configuration.features
            let instance = try parseWasm(bytes: wat2wasm(wat, features: features), features: features).instantiate(store: store)
            func call(_ name: String, _ argument: Int) throws -> [Value] {
                let function: Function = instance.exports[function: name]!
                return try function([.i32(UInt32(argument))])
            }
            var size = 3
            for growth in [0, 1, 70_000, 5] {
                #expect(try call("grow", growth) == [.i32(UInt32(size))])
                size += growth
                _ = try call("store", size - 1)
                #expect(try call("load", size - 1) == [.i32(7)])
                #expect(try call("atomic", size - 1) == [.i32(7)])
                #expect(throws: Trap.self) { try call("load", size) }
                #expect(throws: Trap.self) { try call("store", size) }
                #expect(throws: Trap.self) { try call("atomic", size) }
                #expect(throws: Trap.self) { try call("simd", max(0, size - 15)) }
                if size >= 16 { #expect(try call("simd", size - 16) == [.i32(0)]) }
                #expect(throws: Trap.self) { try call("notify", size / 4 * 4 + 4) }
            }
        }

        /// A guest sees the bytes a host function adds to a shared memory of 1-byte pages.
        @Test(.enabled(if: Self.sharedMemoryAvailable, "shared memory needs mprotect bounds checking, off under ASan"))
        func sharedMemoryGrownElsewhereIsSeen() throws {
            var configuration = EngineConfiguration(features: Self.features)
            configuration.memoryBoundsChecking = .mprotect
            let engine = Engine(configuration: configuration)
            let store = Store(engine: engine)
            let type = MemoryType(min: 10, max: 100, shared: true, pageSizeLog2: 0)
            let shared = try SharedMemory(engine: engine, type: type, resourceLimiter: DefaultResourceLimiter())
            let grow = Function(store: store, type: FunctionType(parameters: [], results: [])) { _, _ in
                _ = try shared.grow(by: 5)
                return []
            }
            let wat = """
                (module
                  (import "env" "memory" (memory 10 100 shared (pagesize 1)))
                  (import "env" "grow" (func $grow))
                  (func (export "f") (result i32)
                    (i32.store8 (i32.const 9) (i32.const 1))
                    (call $grow)
                    (i32.store8 (i32.const 14) (i32.const 2))
                    (i32.add (i32.load8_u (i32.const 14)) (i32.atomic.load8_u (i32.const 13)))))
                """
            let module = try parseWasm(bytes: wat2wasm(wat, features: Self.features), features: Self.features)
            let imports: Imports = ["env": ["memory": Memory(store: store, sharedMemory: shared), "grow": grow]]
            let instance = try module.instantiate(store: store, imports: imports)
            let f = try #require(instance.exports[function: "f"])
            #expect(try f() == [.i32(2)])
            #expect(shared.byteCount == 15)
        }

        #if MultiThread
            /// A guest sees the bytes another thread adds to a shared memory of 1-byte pages, though
            /// the bound it holds, read before, is the size before.
            @Test(.enabled(if: Self.sharedMemoryAvailable, "shared memory needs mprotect bounds checking, off under ASan"))
            func sharedMemoryGrownByAnotherThreadIsSeen() throws {
                var configuration = EngineConfiguration(features: Self.features)
                configuration.memoryBoundsChecking = .mprotect
                let engine = Engine(configuration: configuration)
                let type = MemoryType(min: 10, max: 100, shared: true, pageSizeLog2: 0)
                let shared = try SharedMemory(engine: engine, type: type, resourceLimiter: DefaultResourceLimiter())
                let wat = """
                    (module
                      (import "env" "memory" (memory 10 100 shared (pagesize 1)))
                      ;; Says it started, waits for the growth, then uses its bytes.
                      (func (export "spin") (result i32)
                        (i32.atomic.store8 (i32.const 4) (i32.const 1))
                        (loop $l (br_if $l (i32.eqz (i32.atomic.load8_u (i32.const 0)))))
                        (i32.store8 (i32.const 25) (i32.const 9))
                        (i32.atomic.load8_u (i32.const 25)))
                      (func (export "started") (result i32) (i32.atomic.load8_u (i32.const 4)))
                      (func (export "grow") (drop (memory.grow (i32.const 20))) (i32.atomic.store8 (i32.const 0) (i32.const 1))))
                    """
                let module = try parseWasm(bytes: wat2wasm(wat, features: Self.features), features: Self.features)
                let result = Mutex<Result<[Value], any Error>?>(nil)
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    let outcome = Result { () throws -> [Value] in
                        let store = Store(engine: engine)
                        let instance = try module.instantiate(store: store, imports: ["env": ["memory": Memory(store: store, sharedMemory: shared)]])
                        return try instance.exports[function: "spin"]!()
                    }
                    result.withLock { $0 = outcome }
                    done.signal()
                }
                let store = Store(engine: engine)
                let instance = try module.instantiate(store: store, imports: ["env": ["memory": Memory(store: store, sharedMemory: shared)]])
                let started = try #require(instance.exports[function: "started"])
                while try started() != [.i32(1)] {}
                let grow = try #require(instance.exports[function: "grow"])
                try grow()
                done.wait()
                #expect(try result.withLock { try $0!.get() } == [.i32(9)])
            }
        #endif
    #endif
}
