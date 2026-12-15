import Foundation
import Testing
import WasmKit
import WasmKitWASI

@Suite
struct IntegrationTests {

    @Test(
        arguments: try IntegrationTests.discoverAllTests()
    )
    func run(test: URL) throws {
        try runTest(path: test)
    }

    struct FailedTest {
        let suite: String
        let name: String
        let path: URL
        let reason: String
    }
    struct SuiteManifest: Codable {
        let name: String
    }

    static var skipTests: [String: Set<String>] {
        ["WASI C tests": []]
    }

    static func discoverAllTests() throws -> [URL] {
        let testDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/wasi-testsuite")
        var tests = [URL]()
        for testSuitePath in ["tests/assemblyscript/testsuite", "tests/c/testsuite", "tests/rust/testsuite"] {
            let suitePath = testDir.appendingPathComponent(testSuitePath)
            tests.append(contentsOf: try discoverTestsFromSuite(path: suitePath))
        }
        return tests
    }

    static func discoverTestsFromSuite(path: URL) throws -> [URL] {
        let manifestPath = path.appendingPathComponent("manifest.json")
        let manifest = try JSONDecoder().decode(SuiteManifest.self, from: Data(contentsOf: manifestPath))

        // Clean up **/*.cleanup
        do {
            let enumerator = FileManager.default.enumerator(at: path, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])!
            for case let url as URL in enumerator {
                if url.pathExtension == "cleanup" {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }

        let tests = try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: nil, options: [])

        let skipTests = Self.skipTests[manifest.name] ?? []

        var testCases = [URL]()
        for test in tests {
            guard test.pathExtension == "wasm" else { continue }
            let testName = test.deletingPathExtension().lastPathComponent
            if skipTests.contains(testName) {
                continue
            }
            testCases.append(test)
        }
        return testCases
    }

    struct CaseManifest: Codable {
        var dirs: [String]?
        var args: [String]?
        var env: [String: String]?
        var exitCode: UInt32?

        static var empty: CaseManifest {
            CaseManifest(dirs: nil, args: nil, env: nil, exitCode: nil)
        }
    }

    func runTest(path: URL) throws {
        let manifestPath = path.deletingPathExtension().appendingPathExtension("json")
        let manifest: CaseManifest
        if FileManager.default.fileExists(atPath: manifestPath.path) {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            manifest = try decoder.decode(CaseManifest.self, from: Data(contentsOf: manifestPath))
        } else {
            manifest = .empty
        }

        let suitePath = path.deletingLastPathComponent()

        let preopens = (manifest.dirs ?? []).map {
            WASIBridgeToHost.Preopen(
                guestPath: $0,
                hostPath: suitePath.appendingPathComponent($0).path
            )
        }

        let wasi = try WASIBridgeToHost(
            args: [path.path] + (manifest.args ?? []),
            environment: manifest.env ?? [:],
            fileSystem: .host().withStdio().withPreopens(preopens)
        )
        try wasi.runAndClose { wasi in
            let engine = Engine()
            let store = Store(engine: engine)
            var imports = Imports()
            wasi.link(to: &imports, store: store)
            let module = try parseWasm(filePath: path.path)
            let instance = try module.instantiate(store: store, imports: imports)
            let exitCode = try wasi.start(instance)
            #expect(exitCode == manifest.exitCode ?? 0, "\(path.path)")
        }
    }
}
