// Minimal platform shim for the read-only file access needed by
// `FileHandleStreamSource`. Not a general-purpose file API: WasmParser only
// ever opens a binary for sequential reading.
#if FileSystem

    import Darwin

    enum FileIO {
        /// Opens the file at `path` for reading in binary mode and returns a
        /// platform file descriptor owned by the caller.
        static func openForReading(path: String) throws(WasmParserError) -> CInt {
            while true {
                let fd = path.withCString { open($0, O_RDONLY) }
                if fd >= 0 { return fd }
                if errno == EINTR { continue }
                throw WasmParserError("failed to open file \(path): \(errorMessage(errno))", offset: 0)
            }
        }

        /// The most memory a single read reserves ahead of the data actually arriving.
        static let readChunkSize = 1 << 20

        /// Reads up to `maxLength` bytes from the current offset of `fd`.
        /// A result shorter than `maxLength` means end-of-file was reached.
        ///
        /// `maxLength` usually comes from a size field in the binary, so memory is reserved a
        /// chunk at a time as the data arrives rather than up front. A short `read`, as pipes
        /// give, is followed by another rather than taken for end-of-file.
        static func readBytes(_ fd: CInt, upToCount maxLength: Int) throws(WasmParserError) -> [UInt8] {
            var result: [UInt8] = []
            while result.count < maxLength {
                let chunk = min(maxLength - result.count, readChunkSize)
                let start = result.count
                result.append(contentsOf: repeatElement(0, count: chunk))
                let readCount = result.withUnsafeMutableBytes {
                    rawRead(fd, into: UnsafeMutableRawBufferPointer(rebasing: $0[start...]))
                }
                guard readCount >= 0 else {
                    throw WasmParserError("I/O error: \(errorMessage(CInt(-readCount)))", offset: 0)
                }
                result.removeLast(chunk - readCount)
                if readCount == 0 { break }
            }
            return result
        }

        /// Returns the number of bytes read (>= 0), or a negative errno value
        /// on failure.
        private static func rawRead(_ fd: CInt, into buffer: UnsafeMutableRawBufferPointer) -> Int {
            guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
            while true {
                let count = read(fd, base, buffer.count)
                if count >= 0 { return Int(count) }
                if errno == EINTR { continue }
                return -Int(errno)
            }
        }

        /// Closes a file descriptor previously returned by `openForReading`.
        /// Errors are ignored; the descriptor was opened read-only, so no
        /// buffered data can be lost.
        static func closeFile(_ fd: CInt) {
            _ = close(fd)
        }

        private static func errorMessage(_ error: CInt) -> String {
            guard let message = strerror(error) else { return "errno \(error)" }
            return String(cString: message)
        }
    }

#endif
