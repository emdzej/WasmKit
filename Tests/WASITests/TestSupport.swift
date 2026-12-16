import Darwin
import Foundation

@_spi(WASIPlatform) @testable import WASI
@testable import WasmKit

enum TestSupport {
    /// `true` selects a host-backed filesystem, `false` the in-memory one.
    static let fileSystemBackings = [true, false]

    #if os(macOS)
        /// Comparing paths rather than descriptor counts keeps assertions immune to whatever tests
        /// run in parallel.
        static func openDescriptorPaths() throws -> Set<String> {
            let fdDirectory = "/dev/fd"
            var paths: Set<String> = []
            for entry in try FileManager.default.contentsOfDirectory(atPath: fdDirectory) {
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
                guard let fd = Int32(entry), fcntl(fd, F_GETPATH, &buffer) != -1 else { continue }
                paths.insert(string(fromCString: buffer))
            }
            return paths
        }

        /// `realpath`, not `URL.resolvingSymlinksInPath()`: the latter leaves a macOS temp path under
        /// `/var/folders`, while the kernel reports descriptors under `/private/var/folders`.
        static func realPath(_ path: String) throws -> String {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard realpath(path, &buffer) != nil else { throw Error(errno: errno) }
            return string(fromCString: buffer)
        }

        private static func string(fromCString buffer: [CChar]) -> String {
            String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    #endif

    struct Error: Swift.Error, CustomStringConvertible {
        let description: String

        init(description: String) {
            self.description = description
        }

        init(errno: Int32) {
            self.init(description: String(cString: strerror(errno)))
        }
    }

    class TestGuestMemory: GuestMemory {
        private var data: [UInt8]

        init(size: Int = 65536) {
            self.data = Array(repeating: 0, count: size)
        }

        func withUnsafeMutableBufferPointer<T>(
            offset: UInt,
            count: Int,
            _ body: (UnsafeMutableRawBufferPointer) throws -> T
        ) throws -> T {
            guard offset <= UInt(data.count), UInt(count) <= UInt(data.count) - offset else {
                throw GuestMemoryError(offset: UInt64(offset), count: UInt64(count))
            }
            return try data.withUnsafeMutableBytes { buffer in
                let start = buffer.baseAddress!.advanced(by: Int(offset))
                let slice = UnsafeMutableRawBufferPointer(start: start, count: count)
                return try body(slice)
            }
        }

        func write(_ bytes: [UInt8], at offset: UInt) {
            data.replaceSubrange(Int(offset)..<Int(offset) + bytes.count, with: bytes)
        }

        func read(count: Int, at offset: UInt = 0) -> [UInt8] {
            Array(data[Int(offset)..<Int(offset) + count])
        }

        func writeIOVecs(_ buffers: [[UInt8]]) throws -> UnsafeGuestBufferPointer<WASIAbi.IOVec> {
            var currentDataOffset: UInt32 = 0
            let iovecOffset: UInt32 = 32768

            for buffer in buffers {
                write(buffer, at: UInt(currentDataOffset))
                currentDataOffset += UInt32(buffer.count)
            }

            var iovecWriteOffset = iovecOffset
            var dataReadOffset: UInt32 = 0
            for buffer in buffers {
                let iovec = WASIAbi.IOVec(
                    buffer: UnsafeGuestRawPointer(offset: dataReadOffset),
                    length: UInt32(buffer.count)
                )
                try WASIAbi.IOVec.writeToGuest(
                    at: UnsafeGuestRawPointer(offset: iovecWriteOffset),
                    in: self,
                    value: iovec
                )
                dataReadOffset += UInt32(buffer.count)
                iovecWriteOffset += WASIAbi.IOVec.sizeInGuest
            }

            return UnsafeGuestBufferPointer<WASIAbi.IOVec>(
                baseAddress: UnsafeGuestPointer(offset: iovecOffset),
                count: UInt32(buffers.count)
            )
        }

        func readIOVecs(sizes: [Int]) throws -> UnsafeGuestBufferPointer<WASIAbi.IOVec> {
            var currentDataOffset: UInt32 = 0
            let iovecOffset: UInt32 = 32768

            var iovecWriteOffset = iovecOffset
            for size in sizes {
                let iovec = WASIAbi.IOVec(
                    buffer: UnsafeGuestRawPointer(offset: currentDataOffset),
                    length: UInt32(size)
                )
                try WASIAbi.IOVec.writeToGuest(
                    at: UnsafeGuestRawPointer(offset: iovecWriteOffset),
                    in: self,
                    value: iovec
                )
                currentDataOffset += UInt32(size)
                iovecWriteOffset += WASIAbi.IOVec.sizeInGuest
            }

            return UnsafeGuestBufferPointer<WASIAbi.IOVec>(
                baseAddress: UnsafeGuestPointer(offset: iovecOffset),
                count: UInt32(sizes.count)
            )
        }

        func loadIOVecs(_ iovecs: UnsafeGuestBufferPointer<WASIAbi.IOVec>) throws -> [[UInt8]] {
            var result: [[UInt8]] = []

            for i in 0..<Int(iovecs.count) {
                let iovec = try (iovecs.baseAddress + UInt32(i)).read(from: self)
                var buffer = [UInt8](repeating: 0, count: Int(iovec.length))

                try iovec.buffer.withHostPointer(in: self, count: Int(iovec.length)) { hostBuffer in
                    buffer.withUnsafeMutableBytes { destBuffer in
                        destBuffer.copyMemory(from: UnsafeRawBufferPointer(hostBuffer))
                    }
                }

                result.append(buffer)
            }

            return result
        }
    }

    class TemporaryDirectory {
        let path: String
        var url: URL { URL(fileURLWithPath: path) }

        init() throws {
            let tempdir = URL(fileURLWithPath: NSTemporaryDirectory())
            let templatePath = tempdir.appendingPathComponent("WasmKit.XXXXXX")
            var template = [UInt8](templatePath.path.utf8).map({ UInt8($0) }) + [UInt8(0)]

            if mkdtemp(&template) == nil {
                throw Error(errno: errno)
            }

            self.path = String(decoding: template.dropLast(), as: UTF8.self)
        }

        func createDir(at relativePath: String) throws {
            let directoryURL = url.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
        }

        func createFile(at relativePath: String, contents: String) throws {
            let fileURL = url.appendingPathComponent(relativePath)
            guard let data = contents.data(using: .utf8) else { return }
            guard FileManager.default.createFile(atPath: fileURL.path, contents: data, attributes: nil) else {
                throw Error(description: "Couldn't create file at \(relativePath)")
            }
        }

        func createSymlink(at relativePath: String, to target: String) throws {
            let linkURL = url.appendingPathComponent(relativePath)
            try FileManager.default.createSymbolicLink(
                atPath: linkURL.path,
                withDestinationPath: target
            )
        }

        /// An opened host file exposing a raw platform file descriptor for
        /// descriptor-based APIs, opened through the WASI module's own
        /// platform layer so tests share its cross-platform open path.
        struct OpenedFile {
            private let fd: WASI.FileDescriptor
            var fileDescriptor: CInt { fd.rawValue }

            init(fd: WASI.FileDescriptor) {
                self.fd = fd
            }

            func close() throws {
                try fd.close()
            }
        }

        /// Opens a file and returns an ``OpenedFile`` carrying a raw
        /// platform file descriptor.
        func openFile(at relativePath: String, _ mode: WASI.FileDescriptor.AccessMode) throws -> OpenedFile {
            let fileURL = url.appendingPathComponent(relativePath)
            do {
                return OpenedFile(fd: try WASI.FileDescriptor.open(fileURL.path, mode))
            } catch {
                throw Error(description: "Failed to open \(fileURL.path): \(error)")
            }
        }

        deinit {
            _ = try? FileManager.default.removeItem(atPath: path)
        }
    }
}
