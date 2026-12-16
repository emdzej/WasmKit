import Foundation
import Testing
@_spi(Fuzzing) import WasmKit

/// Replays inputs that once crashed the translator, found by the former fuzzing setup.
@Suite
struct FuzzTranslatorRegressionTests {

    struct Case: CustomStringConvertible {
        let path: URL
        let description: String
    }

    static let sourceRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func failCases() throws -> [Case] {
        let failCasesDir = sourceRoot.appendingPathComponent("Tests/WasmKitTests/FuzzTranslatorFailCases")
        return try FileManager.default.contentsOfDirectory(atPath: failCasesDir.path).map {
            let url = failCasesDir.appendingPathComponent($0)
            return Case(path: url, description: String(url.path.dropFirst(sourceRoot.path.count + 1)))
        }
    }

    @Test(
        arguments: try failCases()
    )
    func run(test: Case) throws {
        let data = try Data(contentsOf: test.path)
        do {
            try fuzzInstantiation(bytes: Array(data))
        } catch {
            // Skip exceptions without crash
        }
    }
}

/// A resource limiter that restricts allocations to fuzzer limits.
private final class FuzzerResourceLimiter: ResourceLimiter {
    func limitMemoryGrowth(to desired: Int) throws -> Bool {
        return desired < 1024 * 1024 * 1024
    }
    func limitTableGrowth(to desired: Int) throws -> Bool {
        return desired < 1024 * 1024
    }
}

/// Instantiates a module with dummy imports, as the translator fuzzer did, to check it does not crash.
///
/// - Parameter bytes: The bytes of the Wasm module.
private func fuzzInstantiation(bytes: [UInt8]) throws {
    var module = try WasmKit.parseWasm(bytes: bytes, features: .all)
    // To ensure that the module instantiation will stop eventually.
    module.dropStartFunction()

    let engine = Engine(configuration: EngineConfiguration(compilationMode: .eager))
    let store = Store(engine: engine)
    store.resourceLimiter = FuzzerResourceLimiter()

    // Prepare dummy imports
    var imports = Imports()
    for importEntry in module.imports {
        let value: ExternalValueConvertible
        switch importEntry.descriptor {
        case .function(let typeIndex), .exactFunction(let typeIndex):
            guard let type = module.functionType(at: typeIndex) else {
                // Skip if import type index does not name a function type
                return
            }
            value = Function(store: store, type: type) { _, _ in
                // Provide "start function" with empty results
                if type.results.isEmpty { return [] }
                fatalError("Unexpected function call")
            }
        case .global(let globalType):
            value = try Global(store: store, type: globalType, value: .i32(0))
        case .memory(let memoryType):
            value = try Memory(store: store, type: memoryType)
        case .table(let tableType):
            value = try Table(store: store, type: tableType)
        case .tag(let typeIndex):
            guard let type = module.functionType(at: typeIndex) else { return }
            value = Tag(store: store, type: type)
        }
        imports.define(module: importEntry.module, name: importEntry.name, value.externalValue)
    }

    // Instantiate the module
    _ = try module.instantiate(store: store, imports: imports)
}
