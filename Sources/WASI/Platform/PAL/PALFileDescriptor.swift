// File descriptor operations for the WASI platform layer. See PALTypes.swift
// for the PAL design rule: declarations here are unconditional; platform
// switches live only inside bodies, with the `#else` arm reporting
// `WASIAbi.Errno.ENOTSUP`.
import Darwin

// MARK: - Internal libc indirections

var _palErrno: CInt {
    return errno
}

var _palENOTSUP: CInt {
    return ENOTSUP
}

func _palStrerror(_ error: CInt) -> String {
    if let message = strerror(error) {
        return String(cString: message)
    }
    return "errno \(error)"
}

/// Runs `body` until it returns a non-negative value, retrying on `EINTR`,
/// and throws the translated WASI error on failure.
@discardableResult
func valueOrErrno<I: FixedWidthInteger>(retryOnInterrupt: Bool = true, _ body: () -> I) throws -> I {
    while true {
        let result = body()
        if result >= 0 { return result }
        let errnoValue = _palErrno
        if retryOnInterrupt && errnoValue == EINTR { continue }
        throw _wasiError(fromErrno: errnoValue)
    }
}

/// A platform file descriptor. On Windows this is a CRT file descriptor.
struct FileDescriptor: Sendable, Hashable {
    let rawValue: CInt
    init(rawValue: CInt) { self.rawValue = rawValue }

    /// The platform's maximum path length, used to size symlink buffers.
    static var maximumPathLength: Int {
        return Int(PATH_MAX)
    }

    // MARK: Opening

    /// Opens the file at an absolute or current-directory-relative host path.
    static func open(
        _ path: String, _ mode: AccessMode,
        options: OpenOptions = [],
        permissions: FilePermissions = []
    ) throws -> FileDescriptor {
        let flags = _posixAccessFlags(mode) | _posixOpenFlags(options)
        let fd = try valueOrErrno {
            path.withCString { _pal_open($0, flags, _palMode(permissions)) }
        }
        return FileDescriptor(rawValue: fd)
    }

    /// Opens a host directory for use as a WASI preopen.
    static func openPreopenDirectory(_ path: String) throws -> FileDescriptor {
        let fd = try valueOrErrno {
            path.withCString { _pal_open($0, O_DIRECTORY, 0) }
        }
        return FileDescriptor(rawValue: fd)
    }

    // MARK: Core IO

    func close() throws {
        try valueOrErrno(retryOnInterrupt: false) { _pal_close(rawValue) }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
        return try valueOrErrno { _pal_read(rawValue, base, buffer.count) }
    }

    func write(_ buffer: UnsafeRawBufferPointer) throws -> Int {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
        return try valueOrErrno { _pal_write(rawValue, base, buffer.count) }
    }

    // MARK: Vectored IO

    /// `readv`: reads into `buffers` in order, and returns the total read.
    func read(into buffers: [UnsafeMutableRawBufferPointer]) throws -> Int {
        return try Self.withIOVecs(buffers) { iovecs, count in
            try valueOrErrno { readv(rawValue, iovecs, count) }
        }
    }

    /// `writev`: writes `buffers` in order, and returns the total written.
    func write(_ buffers: [UnsafeMutableRawBufferPointer]) throws -> Int {
        return try Self.withIOVecs(buffers) { iovecs, count in
            try valueOrErrno { writev(rawValue, iovecs, count) }
        }
    }

    /// `preadv`: reads into `buffers` at the given absolute offset without changing the current
    /// offset, and returns the total read.
    func read(fromAbsoluteOffset offset: Int64, into buffers: [UnsafeMutableRawBufferPointer]) throws -> Int {
        if Self.hasPositionalVectoredIO {
            return try Self.withIOVecs(buffers) { iovecs, count in
                try valueOrErrno { preadv(rawValue, iovecs, count, off_t(offset)) }
            }
        }
        var position = offset
        return try Self.eachBuffer(buffers) { buffer in
            let count = try read(fromAbsoluteOffset: position, into: buffer)
            position += Int64(count)
            return count
        }
    }

    /// Writes all of `buffers` at the given absolute offset, with `pwritev`, and returns the
    /// total written.
    func writeAll(toAbsoluteOffset offset: Int64, _ buffers: [UnsafeMutableRawBufferPointer]) throws -> Int {
        if Self.hasPositionalVectoredIO {
            var remaining = buffers.filter { $0.count > 0 }
            var written = 0
            while !remaining.isEmpty {
                let count = try Self.withIOVecs(remaining) { iovecs, count in
                    try valueOrErrno { pwritev(rawValue, iovecs, count, off_t(offset) + off_t(written)) }
                }
                guard count > 0 else { break }
                written += count
                // Drop what was written, so the next call writes the rest.
                var advance = count
                while advance > 0, let first = remaining.first {
                    if advance >= first.count {
                        advance -= first.count
                        remaining.removeFirst()
                    } else {
                        remaining[0] = UnsafeMutableRawBufferPointer(rebasing: first[advance...])
                        advance = 0
                    }
                }
            }
            return written
        }
        var position = offset
        return try Self.eachBuffer(buffers) { buffer in
            let count = try writeAll(toAbsoluteOffset: position, buffer)
            position += Int64(count)
            return count
        }
    }

    /// Runs `body` on each buffer in turn, stopping after one it did not fill, as a vectored
    /// call would.
    private static func eachBuffer(
        _ buffers: [UnsafeMutableRawBufferPointer], _ body: (UnsafeMutableRawBufferPointer) throws -> Int
    ) throws -> Int {
        var total = 0
        for buffer in buffers {
            let count = try body(buffer)
            total += count
            guard count == buffer.count else { break }
        }
        return total
    }

    /// Whether `preadv` and `pwritev` exist: Darwin has them since macOS 11 and iOS 14.
    private static var hasPositionalVectoredIO: Bool {
        if #available(macOS 11.0, iOS 14.0, watchOS 7.0, tvOS 14.0, *) { return true }
        return false
    }

    private static func withIOVecs<R>(
        _ buffers: [UnsafeMutableRawBufferPointer], _ body: (UnsafePointer<iovec>, CInt) throws -> R
    ) throws -> R {
        let iovecs = buffers.map { iovec(iov_base: $0.baseAddress, iov_len: numericCast($0.count)) }
        return try iovecs.withUnsafeBufferPointer { try body($0.baseAddress!, CInt(iovecs.count)) }
    }

    /// Reads at the given absolute offset without changing the current offset
    /// (except on Windows, where the CRT offers no `pread` and the offset moves).
    func read(fromAbsoluteOffset offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
        return try valueOrErrno { pread(rawValue, base, buffer.count, off_t(offset)) }
    }

    /// Writes all of `buffer` at the given absolute offset.
    func writeAll(toAbsoluteOffset offset: Int64, _ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try writeAll(toAbsoluteOffset: offset, UnsafeRawBufferPointer(buffer))
    }

    /// Writes all of `buffer` at the given absolute offset.
    func writeAll(toAbsoluteOffset offset: Int64, _ buffer: UnsafeRawBufferPointer) throws -> Int {
        guard let base = buffer.baseAddress else { return 0 }
        var written = 0
        while written < buffer.count {
            written += try valueOrErrno {
                pwrite(rawValue, base + written, buffer.count - written, off_t(offset) + off_t(written))
            }
        }
        return written
    }

    func seek(offset: Int64, from whence: SeekOrigin) throws -> Int64 {
        return try Int64(valueOrErrno(retryOnInterrupt: false) { lseek(rawValue, off_t(offset), _seekWhence(whence)) })
    }

    func truncate(size: Int64) throws {
        try valueOrErrno { ftruncate(rawValue, off_t(size)) }
    }

    func sync() throws {
        try valueOrErrno(retryOnInterrupt: false) { fcntl(rawValue, F_FULLFSYNC) }
    }

    func datasync() throws {
        try valueOrErrno(retryOnInterrupt: false) { fcntl(rawValue, F_FULLFSYNC) }
    }

    // MARK: Status and metadata

    /// The file status flags, from `fcntl(F_GETFL)` where available. Only
    /// bits representable as `OpenOptions` are reported.
    func status() throws -> OpenOptions {
        let flags = try valueOrErrno(retryOnInterrupt: false) { fcntl(rawValue, F_GETFL) }
        return _neutralOpenOptions(posixFlags: flags)
    }

    func setStatus(_ options: OpenOptions) throws {
        try valueOrErrno(retryOnInterrupt: false) { fcntl(rawValue, F_SETFL, _posixOpenFlags(options)) }
    }

    /// Queries file metadata; the C equivalent is `fstat`.
    func attributes() throws -> Attributes {
        var statBuffer = stat()
        try valueOrErrno(retryOnInterrupt: false) { fstat(rawValue, &statBuffer) }
        return Attributes(stat: statBuffer)
    }

    /// Sets the access/modification timestamps; the C equivalent is `futimens`.
    func setTimes(access: FileTime = .omit, modification: FileTime = .omit) throws {
        let times = ContiguousArray([_posixTimespec(access), _posixTimespec(modification)])
        _ = try times.withUnsafeBufferPointer { timesPtr in
            try valueOrErrno(retryOnInterrupt: false) { futimens(rawValue, timesPtr.baseAddress!) }
        }
    }

    /// Announces an intent to read the given region ahead of time.
    /// Best-effort: platforms without a read-advisory syscall treat this
    /// as a no-op, as do offsets or lengths the platform call can't represent.
    func adviseWillNeedRead(offset: UInt64, length: UInt64) throws {
        guard let offset = Int64(exactly: offset), let length = Int32(exactly: length) else { return }
        var advisory = radvisory(ra_offset: off_t(offset), ra_count: length)
        try valueOrErrno(retryOnInterrupt: false) { fcntl(rawValue, F_RDADVISE, &advisory) }
    }

    // MARK: Directory-relative operations

    /// Opens a path relative to this directory descriptor; the C equivalent
    /// is `openat`.
    func open(
        at path: String, _ mode: AccessMode,
        options: OpenOptions = [],
        permissions: FilePermissions = []
    ) throws -> FileDescriptor {
        let flags = _posixAccessFlags(mode) | _posixOpenFlags(options)
        let fd = try valueOrErrno {
            path.withCString { openat(rawValue, $0, flags, _palMode(permissions)) }
        }
        return FileDescriptor(rawValue: fd)
    }

    /// Queries metadata of a path relative to this directory descriptor;
    /// the C equivalent is `fstatat`.
    func attributes(at path: String, options: AtOptions = []) throws -> Attributes {
        var statBuffer = stat()
        try valueOrErrno(retryOnInterrupt: false) {
            path.withCString { fstatat(rawValue, $0, &statBuffer, options.contains(.noFollow) ? AT_SYMLINK_NOFOLLOW : 0) }
        }
        return Attributes(stat: statBuffer)
    }

    /// Removes a file or directory entry relative to this directory
    /// descriptor; the C equivalent is `unlinkat`.
    func remove(at path: String, options: RemoveOptions = []) throws {
        try valueOrErrno(retryOnInterrupt: false) {
            path.withCString { unlinkat(rawValue, $0, options.contains(.removeDirectory) ? AT_REMOVEDIR : 0) }
        }
    }

    /// Creates a directory relative to this directory descriptor; the C
    /// equivalent is `mkdirat`.
    func createDirectory(at path: String, permissions: FilePermissions) throws {
        try valueOrErrno(retryOnInterrupt: false) {
            path.withCString { mkdirat(rawValue, $0, _palMode(permissions)) }
        }
    }

    /// Creates a symlink at `link` (relative to this directory descriptor)
    /// pointing to `original`; the C equivalent is `symlinkat`.
    func createSymlink(original: String, link: String) throws {
        try valueOrErrno(retryOnInterrupt: false) {
            original.withCString { originalCStr in
                link.withCString { linkCStr in
                    symlinkat(originalCStr, rawValue, linkCStr)
                }
            }
        }
    }

    /// Creates a hard link at `newPath` (relative to `newDir`) to `path` (relative to this
    /// directory descriptor), without following a symlink at `path`; the C equivalent is
    /// `linkat` with no flags.
    func createHardLink(at path: String, to newDir: FileDescriptor, at newPath: String) throws {
        try valueOrErrno(retryOnInterrupt: false) {
            path.withCString { oldCStr in
                newPath.withCString { newCStr in
                    linkat(rawValue, oldCStr, newDir.rawValue, newCStr, 0)
                }
            }
        }
    }

    /// Sets the access/modification timestamps of a path relative to this directory
    /// descriptor; the C equivalent is `utimensat`.
    func setTimes(
        at path: String, access: FileTime = .omit, modification: FileTime = .omit,
        options: AtOptions = []
    ) throws {
        let times = ContiguousArray([_posixTimespec(access), _posixTimespec(modification)])
        let flags = options.contains(.noFollow) ? AT_SYMLINK_NOFOLLOW : 0
        _ = try times.withUnsafeBufferPointer { timesPtr in
            try valueOrErrno(retryOnInterrupt: false) {
                path.withCString { utimensat(rawValue, $0, timesPtr.baseAddress!, flags) }
            }
        }
    }

    /// Makes the file at least `offset + length` bytes long, allocating its blocks where the
    /// platform can; the C equivalent is `posix_fallocate`. A region already within the file
    /// leaves it as it is.
    func allocate(offset: Int64, length: Int64) throws {
        guard offset >= 0, length > 0 else { throw WASIAbi.Errno.EINVAL }
        let (end, overflow) = offset.addingReportingOverflow(length)
        guard !overflow else { throw WASIAbi.Errno.EFBIG }
        // Darwin has no posix_fallocate, so the file is grown, which leaves the new region
        // a hole the file system fills in as it is written.
        var statBuffer = stat()
        try valueOrErrno(retryOnInterrupt: false) { fstat(rawValue, &statBuffer) }
        guard (statBuffer.st_mode & S_IFMT) == S_IFREG else { throw WASIAbi.Errno.EBADF }
        if Int64(statBuffer.st_size) < end {
            try valueOrErrno { ftruncate(rawValue, off_t(end)) }
        }
    }

    /// Renames `path` (relative to this descriptor) to `newPath` relative
    /// to `newDir`; the C equivalent is `renameat`.
    func rename(at path: String, to newDir: FileDescriptor, at newPath: String) throws {
        try valueOrErrno(retryOnInterrupt: false) {
            path.withCString { oldCStr in
                newPath.withCString { newCStr in
                    renameat(rawValue, oldCStr, newDir.rawValue, newCStr)
                }
            }
        }
    }

    /// Reads the target of a symlink relative to this directory descriptor
    /// into `buffer`; the C equivalent is `readlinkat`. Returns the number
    /// of bytes written (no NUL terminator is added).
    func readSymlink(at path: String, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let base = buffer.baseAddress else { throw WASIAbi.Errno.EINVAL }
        return try valueOrErrno(retryOnInterrupt: false) {
            path.withCString {
                readlinkat(rawValue, $0, base.assumingMemoryBound(to: CChar.self), buffer.count)
            }
        }
    }

    // MARK: Sockets

    /// Accepts a connection on this listening socket; the C equivalent is `accept`.
    func acceptConnection(nonBlocking: Bool) throws -> FileDescriptor {
        let accepted = FileDescriptor(rawValue: try valueOrErrno { accept(rawValue, nil, nil) })
        do {
            // Darwin's accepted socket inherits the listener's status flags, Linux's does not.
            try accepted.setStatus(nonBlocking ? .nonBlocking : [])
            // A send to a peer that has gone raises SIGPIPE unless the socket says not to.
            var on: CInt = 1
            try valueOrErrno(retryOnInterrupt: false) {
                setsockopt(accepted.rawValue, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<CInt>.size))
            }
        } catch {
            try? accepted.close()
            throw error
        }
        return accepted
    }

    /// Receives into `buffers` in order; the C equivalent is `recvmsg`. Returns the total
    /// received, and whether the message was longer than the buffers.
    func receive(
        into buffers: [UnsafeMutableRawBufferPointer], peek: Bool, waitAll: Bool
    ) throws -> (count: Int, truncated: Bool) {
        var iovecs = buffers.map { iovec(iov_base: $0.baseAddress, iov_len: numericCast($0.count)) }
        var flags: CInt = 0
        if peek { flags |= CInt(MSG_PEEK) }
        if waitAll { flags |= CInt(MSG_WAITALL) }
        return try iovecs.withUnsafeMutableBufferPointer { iovecs in
            var message = msghdr()
            message.msg_iov = iovecs.baseAddress
            message.msg_iovlen = numericCast(iovecs.count)
            let count = try valueOrErrno { recvmsg(rawValue, &message, flags) }
            return (count, message.msg_flags & CInt(MSG_TRUNC) != 0)
        }
    }

    /// Sends `buffers` in order; the C equivalent is `sendmsg`. Returns the total sent. A peer
    /// that has gone makes it fail with `EPIPE` rather than raise `SIGPIPE`.
    func send(_ buffers: [UnsafeMutableRawBufferPointer]) throws -> Int {
        var iovecs = buffers.map { iovec(iov_base: $0.baseAddress, iov_len: numericCast($0.count)) }
        // Darwin has no MSG_NOSIGNAL: the socket is set not to raise it instead.
        var on: CInt = 1
        try valueOrErrno(retryOnInterrupt: false) {
            setsockopt(rawValue, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<CInt>.size))
        }
        let flags: CInt = 0
        return try iovecs.withUnsafeMutableBufferPointer { iovecs in
            var message = msghdr()
            message.msg_iov = iovecs.baseAddress
            message.msg_iovlen = numericCast(iovecs.count)
            return try valueOrErrno { sendmsg(rawValue, &message, flags) }
        }
    }

    /// Shuts down the receiving or sending side of this socket, or both; the C equivalent is
    /// `shutdown`.
    func shutdownSocket(read: Bool, write: Bool) throws {
        let how: CInt = read && write ? CInt(SHUT_RDWR) : read ? CInt(SHUT_RD) : CInt(SHUT_WR)
        try valueOrErrno(retryOnInterrupt: false) { shutdown(rawValue, how) }
    }

    // MARK: Directory enumeration

    struct DirectoryStream: IteratorProtocol, Sequence {
        fileprivate let dirp: UnsafeMutablePointer<DIR>

        /// Closes the stream and the file descriptor it took ownership of.
        func close() {
            _ = closedir(dirp)
        }

        func next() -> Result<DirectoryEntry, any Error>? {
            // readdir returns NULL both at end-of-stream and on error;
            // reset errno first to tell the two apart.
            _palSetErrno(0)
            if let entry = readdir(dirp) {
                return .success(DirectoryEntry(dirent: entry))
            }
            let errnoValue = _palErrno
            if errnoValue == 0 { return nil }
            return .failure(_wasiError(fromErrno: errnoValue))
        }
    }

    /// Opens a directory stream over this descriptor; the C equivalent is
    /// `fdopendir`. The stream takes ownership of the descriptor, and
    /// closing the stream closes it.
    func contentsOfDirectory() throws -> DirectoryStream {
        guard let dirp = fdopendir(rawValue) else {
            throw _wasiError(fromErrno: _palErrno)
        }
        return DirectoryStream(dirp: dirp)
    }
}

/// Thread scheduling primitives.
enum PlatformScheduler {
    /// Yields execution of the calling thread; the C equivalent is `sched_yield`.
    static func yieldCurrentThread() throws {
        try valueOrErrno(retryOnInterrupt: false) { sched_yield() }
    }
}

// MARK: - Platform representation conversions

private func _posixAccessFlags(_ mode: FileDescriptor.AccessMode) -> CInt {
    switch mode {
    case .readOnly: return O_RDONLY
    case .writeOnly: return O_WRONLY
    case .readWrite: return O_RDWR
    }
}

private func _posixOpenFlags(_ options: FileDescriptor.OpenOptions) -> CInt {
    var flags: CInt = 0
    if options.contains(.append) { flags |= O_APPEND }
    if options.contains(.nonBlocking) { flags |= O_NONBLOCK }
    if options.contains(.noFollow) { flags |= O_NOFOLLOW }
    if options.contains(.directory) { flags |= O_DIRECTORY }
    if options.contains(.create) { flags |= O_CREAT }
    if options.contains(.exclusiveCreate) { flags |= O_EXCL }
    if options.contains(.truncate) { flags |= O_TRUNC }
    if options.contains(.dataSync) { flags |= O_DSYNC }
    if options.contains(.fileSync) { flags |= O_SYNC }
    return flags
}

private func _neutralOpenOptions(posixFlags flags: CInt) -> FileDescriptor.OpenOptions {
    var options: FileDescriptor.OpenOptions = []
    if flags & O_APPEND != 0 { options.insert(.append) }
    if flags & O_NONBLOCK != 0 { options.insert(.nonBlocking) }
    if flags & O_DSYNC != 0 { options.insert(.dataSync) }
    if flags & O_SYNC != 0 { options.insert(.fileSync) }
    return options
}

private func _palMode(_ permissions: FileDescriptor.FilePermissions) -> mode_t {
    mode_t(permissions.rawValue)
}

private func _seekWhence(_ whence: FileDescriptor.SeekOrigin) -> CInt {
    switch whence {
    case .start: return SEEK_SET
    case .current: return SEEK_CUR
    case .end: return SEEK_END
    }
}

private func _posixTimespec(_ time: FileTime) -> timespec {
    switch time.representation {
    case .absolute(let seconds, let nanoseconds):
        return timespec(tv_sec: time_t(seconds), tv_nsec: Int(nanoseconds))
    case .now:
        return timespec(tv_sec: 0, tv_nsec: Int(UTIME_NOW))
    case .omit:
        return timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT))
    }
}

private func _palSetErrno(_ value: CInt) {
    errno = value
}

extension FileDescriptor.FileType {
    fileprivate init(mode: mode_t) {
        switch mode & S_IFMT {
        case S_IFDIR: self = .directory
        case S_IFREG: self = .regular
        case S_IFLNK: self = .symlink
        case S_IFCHR: self = .characterDevice
        case S_IFBLK: self = .blockDevice
        case S_IFSOCK: self = .socket
        default: self = .unknown
        }
    }
}

extension FileTime {
    fileprivate init(timespec value: timespec) {
        self.init(seconds: Int(value.tv_sec), nanoseconds: Int(value.tv_nsec))
    }
}

extension FileDescriptor.Attributes {
    fileprivate init(stat statBuffer: stat) {
        // Preserve the bit pattern: dev_t may be signed or unsigned
        // depending on the platform.
        var device: UInt64 = 0
        withUnsafeBytes(of: statBuffer.st_dev) { bytes in
            let copyCount = min(bytes.count, MemoryLayout<UInt64>.size)
            withUnsafeMutableBytes(of: &device) { deviceBytes in
                deviceBytes.prefix(copyCount).copyBytes(from: bytes.prefix(copyCount))
            }
        }
        let accessTime = statBuffer.st_atimespec
        let modificationTime = statBuffer.st_mtimespec
        let creationTime = statBuffer.st_ctimespec
        self.init(
            device: device,
            inode: UInt64(statBuffer.st_ino),
            fileType: FileDescriptor.FileType(mode: statBuffer.st_mode),
            linkCount: UInt64(statBuffer.st_nlink),
            size: Int64(statBuffer.st_size),
            accessTime: FileTime(timespec: accessTime),
            modificationTime: FileTime(timespec: modificationTime),
            creationTime: FileTime(timespec: creationTime)
        )
    }
}

extension FileDescriptor.DirectoryEntry {
    fileprivate init(dirent entry: UnsafeMutablePointer<dirent>) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) { dName in
            dName.withMemoryRebound(to: UInt8.self, capacity: MemoryLayout.size(ofValue: dName)) {
                String(cString: $0)
            }
        }
        let fileType: FileDescriptor.FileType
        switch CInt(entry.pointee.d_type) {
        case CInt(DT_DIR): fileType = .directory
        case CInt(DT_REG): fileType = .regular
        case CInt(DT_LNK): fileType = .symlink
        case CInt(DT_CHR): fileType = .characterDevice
        case CInt(DT_BLK): fileType = .blockDevice
        case CInt(DT_SOCK): fileType = .socket
        default: fileType = .unknown
        }
        self.init(name: name, fileType: fileType)
    }
}

// Unshadowed libc entry points: inside `FileDescriptor` methods,
// unqualified `open`/`read`/`write`/`close` would resolve to the methods
// themselves.
private func _pal_open(_ path: UnsafePointer<CChar>, _ oflag: CInt, _ mode: mode_t) -> CInt {
    open(path, oflag, mode)
}
private func _pal_read(_ fd: CInt, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
    read(fd, buffer, count)
}
private func _pal_write(_ fd: CInt, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
private func _pal_close(_ fd: CInt) -> CInt {
    close(fd)
}
