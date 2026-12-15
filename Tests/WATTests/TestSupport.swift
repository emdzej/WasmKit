import Foundation
import WAT
import WasmParser

enum TestSupport {
    struct Error: Swift.Error, CustomStringConvertible {
        let description: String

        init(description: String) {
            self.description = description
        }

        init(errno: Int32) {
            self.init(description: String(cString: strerror(errno)))
        }
    }

    static func withTemporaryDirectory<Result>(
        _ body: (String, _ shouldRetain: inout Bool) throws -> Result
    ) throws -> Result {
        let tempdir = URL(fileURLWithPath: NSTemporaryDirectory())
        let templatePath = tempdir.appendingPathComponent("WasmKit.XXXXXX")
        var template = [UInt8](templatePath.path.utf8).map({ UInt8($0) }) + [UInt8(0)]

        if mkdtemp(&template) == nil {
            throw Error(errno: errno)
        }

        let path = String(decoding: template.dropLast(), as: UTF8.self)
        var shouldRetain = false
        defer {
            if !shouldRetain {
                _ = try? FileManager.default.removeItem(atPath: path)
            }
        }
        return try body(path, &shouldRetain)
    }

    static func lookupExecutable(_ name: String) -> URL? {
        let envName = "\(name.uppercased())_EXEC"
        if let path = ProcessInfo.processInfo.environment[envName] {
            let url = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
            print("Executable path \(url.path) specified by \(envName) is not found or not executable, falling back to PATH lookup")
        }
        let pathEnvVar = "PATH"
        let pathSeparator: Character = ":"

        let paths = ProcessInfo.processInfo.environment[pathEnvVar] ?? ""
        let searchPaths = paths.split(separator: pathSeparator).map(String.init)
        for path in searchPaths {
            let url = URL(fileURLWithPath: path).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    /// The binary module that `source` describes. `features` applies to a quoted module.
    static func encode(
        _ source: ModuleSource, features: WasmFeatureSet = .default, options: EncodeOptions = .default
    ) throws -> [UInt8] {
        switch source {
        case .text(let wat):
            return try wat.encode(options: options)
        case .quote(let text):
            return try wat2wasm(String(decoding: text, as: UTF8.self), features: features, options: options)
        case .binary(let bytes):
            return bytes
        }
    }
}
