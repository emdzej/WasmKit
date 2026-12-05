import WasmTypes

@_spi(WASIPlatform) public enum WASIAbi {
    public enum Errno: UInt16, Error, GuestPointee {
        /// No error occurred. System call completed successfully.
        case SUCCESS = 0
        /// Argument list too long.
        case E2BIG = 1
        /// Permission denied.
        case EACCES = 2
        /// Address in use.
        case EADDRINUSE = 3
        /// Address not available.
        case EADDRNOTAVAIL = 4
        /// Address family not supported.
        case EAFNOSUPPORT = 5
        /// Resource unavailable, or operation would block.
        case EAGAIN = 6
        /// Connection already in progress.
        case EALREADY = 7
        /// Bad file descriptor.
        case EBADF = 8
        /// Bad message.
        case EBADMSG = 9
        /// Device or resource busy.
        case EBUSY = 10
        /// Operation canceled.
        case ECANCELED = 11
        /// No child processes.
        case ECHILD = 12
        /// Connection aborted.
        case ECONNABORTED = 13
        /// Connection refused.
        case ECONNREFUSED = 14
        /// Connection reset.
        case ECONNRESET = 15
        /// Resource deadlock would occur.
        case EDEADLK = 16
        /// Destination address required.
        case EDESTADDRREQ = 17
        /// Mathematics argument out of domain of function.
        case EDOM = 18
        /// Reserved.
        case EDQUOT = 19
        /// File exists.
        case EEXIST = 20
        /// Bad address.
        case EFAULT = 21
        /// File too large.
        case EFBIG = 22
        /// Host is unreachable.
        case EHOSTUNREACH = 23
        /// Identifier removed.
        case EIDRM = 24
        /// Illegal byte sequence.
        case EILSEQ = 25
        /// Operation in progress.
        case EINPROGRESS = 26
        /// Interrupted function.
        case EINTR = 27
        /// Invalid argument.
        case EINVAL = 28
        /// I/O error.
        case EIO = 29
        /// Socket is connected.
        case EISCONN = 30
        /// Is a directory.
        case EISDIR = 31
        /// Too many levels of symbolic links.
        case ELOOP = 32
        /// File descriptor value too large.
        case EMFILE = 33
        /// Too many links.
        case EMLINK = 34
        /// Message too large.
        case EMSGSIZE = 35
        /// Reserved.
        case EMULTIHOP = 36
        /// Filename too long.
        case ENAMETOOLONG = 37
        /// Network is down.
        case ENETDOWN = 38
        /// Connection aborted by network.
        case ENETRESET = 39
        /// Network unreachable.
        case ENETUNREACH = 40
        /// Too many files open in system.
        case ENFILE = 41
        /// No buffer space available.
        case ENOBUFS = 42
        /// No such device.
        case ENODEV = 43
        /// No such file or directory.
        case ENOENT = 44
        /// Executable file format error.
        case ENOEXEC = 45
        /// No locks available.
        case ENOLCK = 46
        /// Reserved.
        case ENOLINK = 47
        /// Not enough space.
        case ENOMEM = 48
        /// No message of the desired type.
        case ENOMSG = 49
        /// Protocol not available.
        case ENOPROTOOPT = 50
        /// No space left on device.
        case ENOSPC = 51
        /// Function not supported.
        case ENOSYS = 52
        /// The socket is not connected.
        case ENOTCONN = 53
        /// Not a directory or a symbolic link to a directory.
        case ENOTDIR = 54
        /// Directory not empty.
        case ENOTEMPTY = 55
        /// State not recoverable.
        case ENOTRECOVERABLE = 56
        /// Not a socket.
        case ENOTSOCK = 57
        /// Not supported, or operation not supported on socket.
        case ENOTSUP = 58
        /// Inappropriate I/O control operation.
        case ENOTTY = 59
        /// No such device or address.
        case ENXIO = 60
        /// Value too large to be stored in data type.
        case EOVERFLOW = 61
        /// Previous owner died.
        case EOWNERDEAD = 62
        /// Operation not permitted.
        case EPERM = 63
        /// Broken pipe.
        case EPIPE = 64
        /// Protocol error.
        case EPROTO = 65
        /// Protocol not supported.
        case EPROTONOSUPPORT = 66
        /// Protocol wrong type for socket.
        case EPROTOTYPE = 67
        /// Result too large.
        case ERANGE = 68
        /// Read-only file system.
        case EROFS = 69
        /// Invalid seek.
        case ESPIPE = 70
        /// No such process.
        case ESRCH = 71
        /// Reserved.
        case ESTALE = 72
        /// Connection timed out.
        case ETIMEDOUT = 73
        /// Text file busy.
        case ETXTBSY = 74
        /// Cross-device link.
        case EXDEV = 75
        /// Extension: Capabilities insufficient.
        case ENOTCAPABLE = 76
    }

    public typealias Size = UInt32

    /// Non-negative file size or length of a region within a file.
    public typealias FileSize = UInt64

    /// A 16-bit ABI flag field, or `EINVAL` if the guest sent a wider value.
    static func flagsField(_ value: Value) throws -> UInt16 {
        guard let field = UInt16(exactly: value.i32) else {
            throw Errno.EINVAL
        }
        return field
    }

    /// A host file offset or size, or `EINVAL` if the guest's value does not fit
    /// one. Sizes and offsets cross the ABI unsigned and are signed on the host.
    static func hostOffset(_ value: FileSize) throws -> Int64 {
        guard let offset = Int64(exactly: value) else {
            throw Errno.EINVAL
        }
        return offset
    }

    typealias Fd = UInt32

    public struct IOVec: GuestPointee {
        public let buffer: UnsafeGuestRawPointer
        public let length: WASIAbi.Size

        public func withHostBufferPointer<M: GuestMemory, R>(in memory: M, _ body: (UnsafeMutableRawBufferPointer) throws -> R) throws -> R {
            try buffer.withHostPointer(in: memory, count: Int(length)) { hostPointer in
                try body(hostPointer)
            }
        }

        public static var sizeInGuest: UInt32 {
            return UnsafeGuestRawPointer.sizeInGuest + WASIAbi.Size.sizeInGuest
        }

        public static var alignInGuest: UInt32 {
            max(UnsafeGuestRawPointer.alignInGuest, WASIAbi.Size.alignInGuest)
        }

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> IOVec {
            return IOVec(
                buffer: try .readFromGuest(pointer, in: memory),
                length: try .readFromGuest(pointer.advanced(by: UnsafeGuestRawPointer.sizeInGuest), in: memory)
            )
        }

        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: IOVec) throws {
            try UnsafeGuestRawPointer.writeToGuest(at: pointer, in: memory, value: value.buffer)
            try WASIAbi.Size.writeToGuest(at: pointer.advanced(by: UnsafeGuestRawPointer.sizeInGuest), in: memory, value: value.length)
        }
    }

    /// Relative offset within a file.
    public typealias FileDelta = Int64

    /// The position relative to which to set the offset of the file descriptor.
    public enum Whence: UInt8 {
        /// Seek relative to start-of-file.
        case SET = 0
        /// Seek relative to current position.
        case CUR = 1
        /// Seek relative to end-of-file.
        case END = 2
    }

    struct Clock: Equatable, GuestPointee {
        public struct Flags: OptionSet, GuestPointee, Sendable {
            public let rawValue: UInt16

            public init(rawValue: UInt16) { self.rawValue = rawValue }

            public static let isAbsoluteTime = Self(rawValue: 1)
        }

        public let id: ClockId
        public let timeout: Timestamp
        public let precision: Timestamp
        public let flags: Flags

        public static let sizeInGuest: UInt32 = 32
        public static let alignInGuest: UInt32 = max(ClockId.alignInGuest, Timestamp.alignInGuest, Flags.alignInGuest)

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> Self {
            var pointer = pointer
            return .init(
                id: try .readFromGuest(&pointer, in: memory),
                timeout: try .readFromGuest(&pointer, in: memory),
                precision: try .readFromGuest(&pointer, in: memory),
                flags: try .readFromGuest(&pointer, in: memory)
            )
        }

        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: Self) throws {
            var pointer = pointer
            try ClockId.writeToGuest(at: &pointer, in: memory, value: value.id)
            try Timestamp.writeToGuest(at: &pointer, in: memory, value: value.timeout)
            try Timestamp.writeToGuest(at: &pointer, in: memory, value: value.precision)
            try Flags.writeToGuest(at: &pointer, in: memory, value: value.flags)
        }
    }

    enum EventType: UInt8, GuestPointee {
        case clock
        case fdRead
        case fdWrite
    }

    typealias UserData = UInt64

    struct Subscription: Equatable, GuestPointee {
        public enum Union: Equatable, GuestPointee {
            case clock(Clock)
            case fdRead(Fd)
            case fdWrite(Fd)
            /// A tag the guest chose that names no `eventtype`. Reading cannot
            /// fail, so the tag is carried through and rejected by the caller.
            case unknown(UInt8)

            public static let sizeInGuest: UInt32 = 40
            public static let alignInGuest: UInt32 = max(Clock.alignInGuest, Fd.alignInGuest)

            public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> Self {
                var pointer = pointer
                let tag = try UInt8.readFromGuest(&pointer, in: memory)
                // Align to variant content area (max alignment of all variant payloads)
                pointer = pointer.alignedUp(toMultipleOf: Clock.alignInGuest)

                switch tag {
                case 0:
                    return .clock(try .readFromGuest(&pointer, in: memory))

                case 1:
                    return .fdRead(try .readFromGuest(&pointer, in: memory))

                case 2:
                    return .fdWrite(try .readFromGuest(&pointer, in: memory))

                default:
                    return .unknown(tag)
                }
            }

            public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: Self) throws {
                var pointer = pointer
                switch value {
                case .clock(let clock):
                    try UInt8.writeToGuest(at: &pointer, in: memory, value: 0)
                    pointer = pointer.alignedUp(toMultipleOf: Clock.alignInGuest)
                    try Clock.writeToGuest(at: &pointer, in: memory, value: clock)
                case .fdRead(let fd):
                    try UInt8.writeToGuest(at: &pointer, in: memory, value: 1)
                    pointer = pointer.alignedUp(toMultipleOf: Clock.alignInGuest)
                    try Fd.writeToGuest(at: &pointer, in: memory, value: fd)
                case .fdWrite(let fd):
                    try UInt8.writeToGuest(at: &pointer, in: memory, value: 2)
                    pointer = pointer.alignedUp(toMultipleOf: Clock.alignInGuest)
                    try Fd.writeToGuest(at: &pointer, in: memory, value: fd)
                case .unknown(let tag):
                    try UInt8.writeToGuest(at: &pointer, in: memory, value: tag)
                }
            }
        }

        public let userData: UserData
        public let union: Union
        public static let sizeInGuest: UInt32 = 48
        public static let alignInGuest: UInt32 = max(UserData.alignInGuest, Union.alignInGuest)

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> Self {
            var pointer = pointer
            return .init(userData: try .readFromGuest(&pointer, in: memory), union: try .readFromGuest(&pointer, in: memory))
        }

        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: Self) throws {
            var pointer = pointer
            try UserData.writeToGuest(at: &pointer, in: memory, value: value.userData)
            try Union.writeToGuest(at: &pointer, in: memory, value: value.union)
        }
    }

    struct Event: Equatable, GuestPointee {
        public struct FdReadWrite: Equatable, GuestPointee {
            public struct Flags: OptionSet, GuestPointee, Sendable {
                public let rawValue: UInt16

                public init(rawValue: UInt16) { self.rawValue = rawValue }
                public static let hangup = Self(rawValue: 1)
            }
            public let nBytes: FileSize
            public let flags: Flags
            public static let sizeInGuest: UInt32 = 16
            public static let alignInGuest: UInt32 = 8

            public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> Self {
                var pointer = pointer
                return .init(nBytes: try FileSize.readFromGuest(&pointer, in: memory), flags: try Flags.readFromGuest(&pointer, in: memory))
            }
            public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: Self) throws {
                var pointer = pointer
                try FileSize.writeToGuest(at: &pointer, in: memory, value: value.nBytes)
                try Flags.writeToGuest(at: &pointer, in: memory, value: value.flags)
            }
        }

        public let userData: UserData
        public let error: Errno
        public let eventType: EventType
        public let fdReadWrite: FdReadWrite
        public static let sizeInGuest: UInt32 = 32
        public static let alignInGuest: UInt32 = 8

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> Self {
            var pointer = pointer
            return .init(
                userData: try .readFromGuest(&pointer, in: memory),
                error: try .readFromGuest(&pointer, in: memory),
                eventType: try .readFromGuest(&pointer, in: memory),
                fdReadWrite: try .readFromGuest(&pointer, in: memory)
            )
        }
        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: Self) throws {
            var pointer = pointer
            try UserData.writeToGuest(at: &pointer, in: memory, value: value.userData)
            try Errno.writeToGuest(at: &pointer, in: memory, value: value.error)
            try EventType.writeToGuest(at: &pointer, in: memory, value: value.eventType)
            try FdReadWrite.writeToGuest(at: &pointer, in: memory, value: value.fdReadWrite)
        }
    }

    struct ClockId: Equatable, RawRepresentable, GuestPointee, Sendable {
        public let rawValue: UInt32

        public init(rawValue: UInt32) { self.rawValue = rawValue }
        /// The clock measuring real time. Time value zero corresponds with
        /// 1970-01-01T00:00:00Z.
        public static let REALTIME = Self(rawValue: 0)
        /// The store-wide monotonic clock, which is defined as a clock measuring
        /// real time, whose value cannot be adjusted and which cannot have negative
        /// clock jumps. The epoch of this clock is undefined. The absolute time
        /// value of this clock therefore has no meaning.
        public static let MONOTONIC = Self(rawValue: 1)
        /// The CPU-time clock associated with the current process.
        public static let PROCESS_CPUTIME_ID = Self(rawValue: 2)
        /// The CPU-time clock associated with the current thread.
        public static let THREAD_CPUTIME_ID = Self(rawValue: 3)

        /// The number of defined clock IDs, which are numbered from zero.
        static var count: Int { Int(THREAD_CPUTIME_ID.rawValue) + 1 }
    }

    public typealias Timestamp = UInt64

    public struct Fdflags: OptionSet, GuestPrimitivePointee, Sendable {
        public var rawValue: UInt16

        public init(rawValue: UInt16) { self.rawValue = rawValue }
        /// Append mode: Data written to the file is always appended to the file's end.
        public static let APPEND = Fdflags(rawValue: 1 << 0)
        /// Write according to synchronized I/O data integrity completion. Only the data stored in the file is synchronized.
        public static let DSYNC = Fdflags(rawValue: 1 << 1)
        /// Non-blocking mode.
        public static let NONBLOCK = Fdflags(rawValue: 1 << 2)
        /// Synchronized read I/O operations.
        public static let RSYNC = Fdflags(rawValue: 1 << 3)
        /// Write according to synchronized I/O file integrity completion. In
        /// addition to synchronizing the data stored in the file, the implementation
        /// may also synchronously update the file's metadata.
        public static let SYNC = Fdflags(rawValue: 1 << 4)
    }

    /// Flags for `sock_recv`.
    public struct Riflags: OptionSet, Sendable {
        public var rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        /// Returns the message without removing it from the socket's receive queue.
        public static let RECV_PEEK = Riflags(rawValue: 1 << 0)
        /// On byte-stream sockets, block until the full amount of data can be returned.
        public static let RECV_WAITALL = Riflags(rawValue: 1 << 1)
    }

    /// Flags `sock_recv` returns.
    public struct Roflags: OptionSet, GuestPrimitivePointee, Sendable {
        public var rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        /// The message data was truncated.
        public static let RECV_DATA_TRUNCATED = Roflags(rawValue: 1 << 0)
    }

    /// Which channels of a socket `sock_shutdown` shuts down.
    public struct Sdflags: OptionSet, Sendable {
        public var rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// Disables further receive operations.
        public static let RD = Sdflags(rawValue: 1 << 0)
        /// Disables further send operations.
        public static let WR = Sdflags(rawValue: 1 << 1)
    }

    public struct Rights: OptionSet, GuestPrimitivePointee, Sendable {
        public let rawValue: UInt64

        public init(rawValue: UInt64) { self.rawValue = rawValue }

        /// The right to invoke `fd_datasync`.
        /// If `path_open` is set, includes the right to invoke
        /// `path_open` with `fdflags::dsync`.
        public static let FD_DATASYNC = Rights(rawValue: 1 << 0)
        /// The right to invoke `fd_read` and `sock_recv`.
        /// If `rights::fd_seek` is set, includes the right to invoke `fd_pread`.
        public static let FD_READ = Rights(rawValue: 1 << 1)
        /// The right to invoke `fd_seek`. This flag implies `rights::fd_tell`.
        public static let FD_SEEK = Rights(rawValue: 1 << 2)
        /// The right to invoke `fd_fdstat_set_flags`.
        public static let FD_FDSTAT_SET_FLAGS = Rights(rawValue: 1 << 3)
        /// The right to invoke `fd_sync`.
        /// If `path_open` is set, includes the right to invoke
        /// `path_open` with `fdflags::rsync` and `fdflags::dsync`.
        public static let FD_SYNC = Rights(rawValue: 1 << 4)
        /// The right to invoke `fd_seek` in such a way that the file offset
        /// remains unaltered (i.e., `whence::cur` with offset zero), or to
        /// invoke `fd_tell`.
        public static let FD_TELL = Rights(rawValue: 1 << 5)
        /// The right to invoke `fd_write` and `sock_send`.
        /// If `rights::fd_seek` is set, includes the right to invoke `fd_pwrite`.
        public static let FD_WRITE = Rights(rawValue: 1 << 6)
        /// The right to invoke `fd_advise`.
        public static let FD_ADVISE = Rights(rawValue: 1 << 7)
        /// The right to invoke `fd_allocate`.
        public static let FD_ALLOCATE = Rights(rawValue: 1 << 8)
        /// The right to invoke `path_create_directory`.
        public static let PATH_CREATE_DIRECTORY = Rights(rawValue: 1 << 9)
        /// If `path_open` is set, the right to invoke `path_open` with `oflags::creat`.
        public static let PATH_CREATE_FILE = Rights(rawValue: 1 << 10)
        /// The right to invoke `path_link` with the file descriptor as the
        /// source directory.
        public static let PATH_LINK_SOURCE = Rights(rawValue: 1 << 11)
        /// The right to invoke `path_link` with the file descriptor as the
        /// target directory.
        public static let PATH_LINK_TARGET = Rights(rawValue: 1 << 12)
        /// The right to invoke `path_open`.
        public static let PATH_OPEN = Rights(rawValue: 1 << 13)
        /// The right to invoke `fd_readdir`.
        public static let FD_READDIR = Rights(rawValue: 1 << 14)
        /// The right to invoke `path_readlink`.
        public static let PATH_READLINK = Rights(rawValue: 1 << 15)
        /// The right to invoke `path_rename` with the file descriptor as the source directory.
        public static let PATH_RENAME_SOURCE = Rights(rawValue: 1 << 16)
        /// The right to invoke `path_rename` with the file descriptor as the target directory.
        public static let PATH_RENAME_TARGET = Rights(rawValue: 1 << 17)
        /// The right to invoke `path_filestat_get`.
        public static let PATH_FILESTAT_GET = Rights(rawValue: 1 << 18)
        /// The right to change a file's size (there is no `path_filestat_set_size`).
        /// If `path_open` is set, includes the right to invoke `path_open` with `oflags::trunc`.
        public static let PATH_FILESTAT_SET_SIZE = Rights(rawValue: 1 << 19)
        /// The right to invoke `path_filestat_set_times`.
        public static let PATH_FILESTAT_SET_TIMES = Rights(rawValue: 1 << 20)
        /// The right to invoke `fd_filestat_get`.
        public static let FD_FILESTAT_GET = Rights(rawValue: 1 << 21)
        /// The right to invoke `fd_filestat_set_size`.
        public static let FD_FILESTAT_SET_SIZE = Rights(rawValue: 1 << 22)
        /// The right to invoke `fd_filestat_set_times`.
        public static let FD_FILESTAT_SET_TIMES = Rights(rawValue: 1 << 23)
        /// The right to invoke `path_symlink`.
        public static let PATH_SYMLINK = Rights(rawValue: 1 << 24)
        /// The right to invoke `path_remove_directory`.
        public static let PATH_REMOVE_DIRECTORY = Rights(rawValue: 1 << 25)
        /// The right to invoke `path_unlink_file`.
        public static let PATH_UNLINK_FILE = Rights(rawValue: 1 << 26)
        /// If `rights::fd_read` is set, includes the right to invoke `poll_oneoff` to subscribe to `eventtype::fd_read`.
        /// If `rights::fd_write` is set, includes the right to invoke `poll_oneoff` to subscribe to `eventtype::fd_write`.
        public static let POLL_FD_READWRITE = Rights(rawValue: 1 << 27)
        /// The right to invoke `sock_shutdown`.
        public static let SOCK_SHUTDOWN = Rights(rawValue: 1 << 28)
        /// The right to invoke `sock_accept`.
        public static let SOCK_ACCEPT = Rights(rawValue: 1 << 29)

        public static let DIRECTORY_BASE_RIGHTS: Rights = [
            .PATH_CREATE_DIRECTORY,
            .PATH_CREATE_FILE,
            .PATH_LINK_SOURCE,
            .PATH_LINK_TARGET,
            .PATH_OPEN,
            .FD_READDIR,
            .PATH_READLINK,
            .PATH_RENAME_SOURCE,
            .PATH_RENAME_TARGET,
            .PATH_SYMLINK,
            .PATH_REMOVE_DIRECTORY,
            .PATH_UNLINK_FILE,
            .PATH_FILESTAT_GET,
            .PATH_FILESTAT_SET_TIMES,
            .FD_FILESTAT_GET,
            .FD_FILESTAT_SET_TIMES,
        ]

        /// The rights of an open file, but reading and writing, which it has as it was opened.
        public static let FILE_BASE_RIGHTS: Rights = [
            .FD_DATASYNC,
            .FD_SEEK,
            .FD_FDSTAT_SET_FLAGS,
            .FD_SYNC,
            .FD_TELL,
            .FD_ADVISE,
            .FD_ALLOCATE,
            .FD_FILESTAT_GET,
            .FD_FILESTAT_SET_SIZE,
            .FD_FILESTAT_SET_TIMES,
            .POLL_FD_READWRITE,
        ]

        public static let DIRECTORY_INHERITING_RIGHTS: Rights = DIRECTORY_BASE_RIGHTS.union([
            .FD_DATASYNC,
            .FD_READ,
            .FD_SEEK,
            .FD_FDSTAT_SET_FLAGS,
            .FD_SYNC,
            .FD_TELL,
            .FD_WRITE,
            .FD_ADVISE,
            .FD_ALLOCATE,
            .FD_FILESTAT_GET,
            .FD_FILESTAT_SET_SIZE,
            .FD_FILESTAT_SET_TIMES,
            .POLL_FD_READWRITE,
        ])
    }

    /// A reference to the offset of a directory entry.
    /// The value 0 signifies the start of the directory.
    public typealias DirCookie = UInt64
    /// The type for the `dirent::d_namlen` field of `dirent` struct.
    public typealias DirNameLen = UInt32

    /// File serial number that is unique within its file system.
    public typealias Inode = UInt64

    /// The type of a file descriptor or file.
    public enum FileType: UInt8, GuestPrimitivePointee {
        /// The type of the file descriptor or file is unknown or is different from any of the other types specified.
        case UNKNOWN = 0
        /// The file descriptor or file refers to a block device inode.
        case BLOCK_DEVICE = 1
        /// The file descriptor or file refers to a character device inode.
        case CHARACTER_DEVICE = 2
        /// The file descriptor or file refers to a directory inode.
        case DIRECTORY = 3
        /// The file descriptor or file refers to a regular file inode.
        case REGULAR_FILE = 4
        /// The file descriptor or file refers to a datagram socket.
        case SOCKET_DGRAM = 5
        /// The file descriptor or file refers to a byte-stream socket.
        case SOCKET_STREAM = 6
        /// The file refers to a symbolic link inode.
        case SYMBOLIC_LINK = 7
    }

    /// A directory entry.
    public struct Dirent {
        /// The offset of the next directory entry stored in this directory.
        public let dNext: DirCookie
        /// The serial number of the file referred to by this directory entry.
        public let dIno: Inode
        /// The length of the name of the directory entry.
        public let dirNameLen: DirNameLen
        /// The type of the file referred to by this directory entry.
        public let dType: FileType

        public init(dNext: DirCookie, dIno: Inode, dirNameLen: DirNameLen, dType: FileType) {
            self.dNext = dNext
            self.dIno = dIno
            self.dirNameLen = dirNameLen
            self.dType = dType
        }

        public static var sizeInGuest: UInt32 {
            // Hard coded because WIT aligns up at last when calculating struct size, but Swift doesn't
            // https://github.com/WebAssembly/WASI/blob/4712d490fd7662f689af6faa5d718e042f014931/legacy/tools/witx/src/layout.rs#L117C24-L117C24
            24
        }

        /// Writes as much of the entry as fits before `end`, which may cut it short.
        public static func writeToGuest<M: GuestMemory>(unalignedAt pointer: UnsafeGuestRawPointer, end: UnsafeGuestRawPointer, in memory: M, value: Dirent) throws {
            guard pointer < end else { return }
            // Lay the entry out in full, then copy only the bytes the guest's buffer has room for:
            // a field that straddles `end` must not be written past it.
            var bytes = [UInt8](repeating: 0, count: Int(sizeInGuest))
            func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
                withUnsafeBytes(of: value.littleEndian) { field in
                    bytes.replaceSubrange(offset..<(offset + field.count), with: field)
                }
            }
            put(value.dNext, at: 0)
            put(value.dIno, at: 8)
            put(value.dirNameLen, at: 16)
            put(value.dType.rawValue, at: 20)
            let count = min(bytes.count, Int(end.offset - pointer.offset))
            try pointer.withHostPointer(in: memory, count: count) { buffer in
                buffer.copyBytes(from: bytes.prefix(count))
            }
        }
    }

    public enum Advice: UInt8 {
        /// The application has no advice to give on its behavior with respect to the specified data.
        case NORMAL = 0
        /// The application expects to access the specified data sequentially from lower offsets to higher offsets.
        case SEQUENTIAL = 1
        /// The application expects to access the specified data in a random order.
        case RANDOM = 2
        /// The application expects to access the specified data in the near future.
        case WILLNEED = 3
        /// The application expects that it will not access the specified data in the near future.
        case DONTNEED = 4
        /// The application expects to access the specified data once and then not reuse it thereafter.
        case NOREUSE = 5
    }

    public struct FdStat: GuestPrimitivePointee {
        public let fsFileType: FileType
        public let fsFlags: Fdflags
        public let fsRightsBase: Rights
        public let fsRightsInheriting: Rights

        public init(fsFileType: FileType, fsFlags: Fdflags, fsRightsBase: Rights, fsRightsInheriting: Rights) {
            self.fsFileType = fsFileType
            self.fsFlags = fsFlags
            self.fsRightsBase = fsRightsBase
            self.fsRightsInheriting = fsRightsInheriting
        }

        public static var sizeInGuest: UInt32 {
            FileType.sizeInGuest + Fdflags.sizeInGuest + Rights.sizeInGuest * 2
        }

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> FdStat {
            var pointer = pointer
            return FdStat(
                fsFileType: try .readFromGuest(&pointer, in: memory),
                fsFlags: try .readFromGuest(&pointer, in: memory),
                fsRightsBase: try .readFromGuest(&pointer, in: memory),
                fsRightsInheriting: try .readFromGuest(&pointer, in: memory)
            )
        }

        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: FdStat) throws {
            var pointer = pointer
            try FileType.writeToGuest(at: &pointer, in: memory, value: value.fsFileType)
            try Fdflags.writeToGuest(at: &pointer, in: memory, value: value.fsFlags)
            try Rights.writeToGuest(at: &pointer, in: memory, value: value.fsRightsBase)
            try Rights.writeToGuest(at: &pointer, in: memory, value: value.fsRightsInheriting)
        }
    }

    /// Identifier for a device containing a file system. Can be used in combination
    /// with `inode` to uniquely identify a file or directory in the filesystem.
    public typealias Device = UInt64

    /// Which file time attributes to adjust.
    public struct FstFlags: OptionSet, GuestPrimitivePointee, Sendable {
        public let rawValue: UInt16

        public init(rawValue: UInt16) { self.rawValue = rawValue }

        public static let ATIM = FstFlags(rawValue: 1 << 0)
        /// Adjust the last data access timestamp to the time of clock `clockid::realtime`.
        public static let ATIM_NOW = FstFlags(rawValue: 1 << 1)
        /// Adjust the last data modification timestamp to the value stored in `filestat::mtim`.
        public static let MTIM = FstFlags(rawValue: 1 << 2)
        /// Adjust the last data modification timestamp to the time of clock `clockid::realtime`.
        public static let MTIM_NOW = FstFlags(rawValue: 1 << 3)
    }

    struct LookupFlags: OptionSet, GuestPrimitivePointee, Sendable {
        public let rawValue: UInt32

        public init(rawValue: UInt32) { self.rawValue = rawValue }

        /// As long as the resolved path corresponds to a symbolic link, it is expanded.
        public static let SYMLINK_FOLLOW = LookupFlags(rawValue: 1 << 0)
    }

    public struct Oflags: OptionSet, GuestPrimitivePointee, Sendable {
        public let rawValue: UInt32

        public init(rawValue: UInt32) { self.rawValue = rawValue }

        /// Create file if it does not exist.
        public static let CREAT = Oflags(rawValue: 1 << 0)
        /// Fail if not a directory.
        public static let DIRECTORY = Oflags(rawValue: 1 << 1)
        /// Fail if file already exists.
        public static let EXCL = Oflags(rawValue: 1 << 2)
        /// Truncate file to size 0.
        public static let TRUNC = Oflags(rawValue: 1 << 3)
    }

    /// Number of hard links to an inode.
    public typealias LinkCount = UInt64

    /// File attributes.
    public struct Filestat: GuestPrimitivePointee {
        /// Device ID of device containing the file.
        public let dev: Device
        /// File serial number.
        public let ino: Inode
        /// File type.
        public let filetype: FileType
        /// Number of hard links to the file.
        public let nlink: LinkCount
        /// For regular files, the file size in bytes. For symbolic links, the length in bytes of the pathname contained in the symbolic link.
        public let size: FileSize
        /// Last data access timestamp.
        public let atim: Timestamp
        /// Last data modification timestamp.
        public let mtim: Timestamp
        /// Last file status change timestamp.
        public let ctim: Timestamp

        public init(
            dev: Device, ino: Inode, filetype: FileType, nlink: LinkCount,
            size: FileSize, atim: Timestamp, mtim: Timestamp, ctim: Timestamp
        ) {
            self.dev = dev
            self.ino = ino
            self.filetype = filetype
            self.nlink = nlink
            self.size = size
            self.atim = atim
            self.mtim = mtim
            self.ctim = ctim
        }

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> WASIAbi.Filestat {
            var pointer = pointer
            return Filestat(
                dev: try .readFromGuest(&pointer, in: memory), ino: try .readFromGuest(&pointer, in: memory),
                filetype: try .readFromGuest(&pointer, in: memory), nlink: try .readFromGuest(&pointer, in: memory),
                size: try .readFromGuest(&pointer, in: memory), atim: try .readFromGuest(&pointer, in: memory),
                mtim: try .readFromGuest(&pointer, in: memory), ctim: try .readFromGuest(&pointer, in: memory)
            )
        }

        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: WASIAbi.Filestat) throws {
            var pointer = pointer
            try Device.writeToGuest(at: &pointer, in: memory, value: value.dev)
            try Inode.writeToGuest(at: &pointer, in: memory, value: value.ino)
            try FileType.writeToGuest(at: &pointer, in: memory, value: value.filetype)
            try LinkCount.writeToGuest(at: &pointer, in: memory, value: value.nlink)
            try FileSize.writeToGuest(at: &pointer, in: memory, value: value.size)
            try Timestamp.writeToGuest(at: &pointer, in: memory, value: value.atim)
            try Timestamp.writeToGuest(at: &pointer, in: memory, value: value.mtim)
            try Timestamp.writeToGuest(at: &pointer, in: memory, value: value.ctim)
        }
    }

    typealias PrestatDir = Size

    enum Prestat: GuestPointee {
        case dir(PrestatDir)
        public static var sizeInGuest: UInt32 { 8 }
        public static var alignInGuest: UInt32 { 4 }

        public static func readFromGuest<M: GuestMemory>(_ pointer: UnsafeGuestRawPointer, in memory: M) throws -> WASIAbi.Prestat {
            var pointer = pointer
            switch try UInt8.readFromGuest(&pointer, in: memory) {
            case 0:
                return .dir(try .readFromGuest(&pointer, in: memory))
            default: fatalError()
            }
        }

        public static func writeToGuest<M: GuestMemory>(at pointer: UnsafeGuestRawPointer, in memory: M, value: WASIAbi.Prestat) throws {
            var pointer = pointer
            switch value {
            case .dir(let dir):
                try UInt8.writeToGuest(at: &pointer, in: memory, value: 0)
                try PrestatDir.writeToGuest(at: &pointer, in: memory, value: dir)
            }
        }
    }
}

public struct WASIError: Error, CustomStringConvertible {
    public let description: String

    public init(description: String) {
        self.description = description
    }
}

public struct WASIExitCode: Error {
    public let code: UInt32
}

/// A WASI host function, specialised for the guest memory type it will be
/// called with.
///
/// The memory is a generic parameter rather than an `any GuestMemory` so that
/// implementations can be specialised: Embedded Swift cannot specialise the
/// generic guest-memory accessors through an existential.
public struct WASIHostFunction<M: GuestMemory & SendableMetatype>: Sendable {
    public let type: FunctionType
    public let implementation: @Sendable (M, [Value]) throws -> [Value]
}

public struct WASIHostModule<M: GuestMemory & SendableMetatype>: Sendable {
    public let functions: [String: WASIHostFunction<M>]
}

final class WASIImplementation: Sendable {
    private let args: [String]
    private let environment: [String: String]
    private let wallClock: WallClock
    private let monotonicClock: MonotonicClock
    // `var` because the single-threaded PlatformMutex fallback mutates in
    // place; `nonisolated(unsafe)` because the lock, not the compiler, is what
    // makes the access safe.
    nonisolated(unsafe) private var randomGenerator: PlatformMutex<any RandomBufferGenerator>
    nonisolated(unsafe) internal var fdTable: PlatformMutex<FdTable>
    internal let fileSystem: FileSystemImplementation

    init(
        args: [String] = [],
        environment: [String: String] = [:],
        fileSystem: FileSystemImplementation,
        wallClock: WallClock,
        monotonicClock: MonotonicClock,
        randomGenerator: RandomBufferGenerator
    ) throws {
        self.args = args
        self.environment = environment
        self.fileSystem = fileSystem

        self.fdTable = PlatformMutex(FdTable())
        self.wallClock = wallClock
        self.monotonicClock = monotonicClock
        self.randomGenerator = PlatformMutex(randomGenerator)
    }

    /// Closes all owned file descriptors (skipping borrowed ones like stdio).
    func close() throws {
        try fdTable.withLock { try $0.closeAll() }
    }

    /// Runs `body` with the entry at `fd`, throwing EBADF if there is none.
    ///
    /// The entry's resource stays open until `body` returns, even if another
    /// guest thread closes or renumbers `fd` meanwhile; see ``FdSlot``.
    private func withEntry<R>(
        _ fd: WASIAbi.Fd, requiring rights: WASIAbi.Rights = [], _ body: (FdEntry) throws -> R
    ) throws -> R {
        guard let (slot, limit) = fdTable.withLock({ table in table.acquire(fd).map { ($0, $0.rightsLimit) } }) else {
            throw WASIAbi.Errno.EBADF
        }
        if let limit, !limit.base.isSuperset(of: rights) {
            if let toClose = fdTable.withLock({ $0.release(slot) }) {
                try? toClose.asEntry().close()
            }
            throw WASIAbi.Errno.ENOTCAPABLE
        }
        defer {
            // The guest already got `fd_close`'s result, and this call reports
            // its own, so a failure closing the resource has nowhere to go.
            if let toClose = fdTable.withLock({ $0.release(slot) }) {
                try? toClose.asEntry().close()
            }
        }
        return try body(slot.entry)
    }

    /// Runs `body` with the file at `fd`, throwing EBADF if there is none.
    private func withFile<R>(
        _ fd: WASIAbi.Fd, requiring rights: WASIAbi.Rights = [], _ body: (any WASIFile) throws -> R
    ) throws -> R {
        try withEntry(fd, requiring: rights) { entry in
            guard case .file(let fileEntry) = entry else {
                throw WASIAbi.Errno.EBADF
            }
            return try body(fileEntry)
        }
    }

    /// Runs `body` with the directory at `fd`, throwing EBADF if the fd doesn't
    /// exist or ENOTDIR if it exists but isn't a directory.
    private func withDirectory<R>(_ fd: WASIAbi.Fd, _ body: (any WASIDir) throws -> R) throws -> R {
        try withEntry(fd) { entry in
            guard case .directory(let dirEntry) = entry else {
                throw WASIAbi.Errno.ENOTDIR
            }
            return try body(dirEntry)
        }
    }

    /// Reads command-line argument data.
    /// - Parameters:
    ///   - argv: Pointer to an array of argument strings to be written
    ///   - argvBuffer: Pointer to a buffer of argument strings to be written
    func args_get<M: GuestMemory>(
        argv: UnsafeGuestPointer<UnsafeGuestPointer<UInt8>>,
        argvBuffer: UnsafeGuestPointer<UInt8>,
        memory: M
    ) throws {
        var offsets = argv
        var buffer = argvBuffer
        for arg in args {
            try offsets.write(buffer, to: memory)
            offsets += 1
            let count = try arg.utf8CString.withUnsafeBytes { bytes in
                let count = UInt32(bytes.count)
                try buffer.raw.withHostPointer(in: memory, count: bytes.count) { hostDestBuffer in
                    hostDestBuffer.copyMemory(from: bytes)
                }
                return count
            }
            buffer += count
        }
    }

    /// Return command-line argument data sizes.
    /// - Returns: Tuple of number of arguments and required buffer size
    func args_sizes_get() -> (WASIAbi.Size, WASIAbi.Size) {
        let bufferSize = args.reduce(0) {
            // `utf8CString` returns null-terminated bytes and WASI also expect it
            $0 + $1.utf8CString.count
        }
        return (WASIAbi.Size(args.count), WASIAbi.Size(bufferSize))
    }

    /// Read environment variable data.
    func environ_get<M: GuestMemory>(environ: UnsafeGuestPointer<UnsafeGuestPointer<UInt8>>, environBuffer: UnsafeGuestPointer<UInt8>, memory: M) throws {
        var offsets = environ
        var buffer = environBuffer
        for (key, value) in environment {
            try offsets.write(buffer, to: memory)
            offsets += 1
            let count = try "\(key)=\(value)".utf8CString.withUnsafeBytes { bytes in
                let count = UInt32(bytes.count)
                try buffer.raw.withHostPointer(in: memory, count: bytes.count) { hostDestBuffer in
                    hostDestBuffer.copyMemory(from: bytes)
                }
                return count
            }
            buffer += count
        }
    }

    /// Return environment variable data sizes.
    /// - Returns: Tuple of number of environment variables and required buffer size
    func environ_sizes_get() -> (WASIAbi.Size, WASIAbi.Size) {
        let bufferSize = environment.reduce(0) {
            // `utf8CString` returns null-terminated bytes and WASI also expect it
            $0 + $1.key.utf8CString.count /* = */ + 1 + $1.value.utf8CString.count
        }
        return (WASIAbi.Size(environment.count), WASIAbi.Size(bufferSize))
    }

    /// Return the resolution of a clock.
    func clock_res_get(id: WASIAbi.ClockId) throws -> WASIAbi.Timestamp {
        switch id {
        case .REALTIME:
            return WASIAbi.Timestamp(wallClockDuration: try wallClock.resolution())
        case .MONOTONIC:
            return try monotonicClock.resolution()
        default:
            return WASIAbi.Timestamp(platformTimeSpec: try Self.cpuTimeClock(id).resolution())
        }
    }

    /// The host clock behind a CPU-time clock. A host without one, such as one that is itself a
    /// WASI guest, where wasi-libc only emulates them, gives `ENOTSUP`.
    private static func cpuTimeClock(_ id: WASIAbi.ClockId) throws -> PlatformClock {
        #if os(WASI) || os(Windows)
            throw WASIAbi.Errno.ENOTSUP
        #else
            switch id {
            case .PROCESS_CPUTIME_ID: return .processCPUTime
            case .THREAD_CPUTIME_ID: return .threadCPUTime
            default: throw WASIAbi.Errno.EINVAL
            }
        #endif
    }

    /// Return the time value of a clock.
    func clock_time_get(
        id: WASIAbi.ClockId, precision: WASIAbi.Timestamp
    ) throws -> WASIAbi.Timestamp {
        switch id {
        case .REALTIME:
            return WASIAbi.Timestamp(wallClockDuration: try wallClock.now())
        case .MONOTONIC:
            return try monotonicClock.now()
        default:
            return WASIAbi.Timestamp(platformTimeSpec: try Self.cpuTimeClock(id).currentTime())
        }
    }

    /// Provide file advisory information on a file descriptor.
    func fd_advise(fd: WASIAbi.Fd, offset: WASIAbi.FileSize, length: WASIAbi.FileSize, advice: WASIAbi.Advice) throws {
        try withFile(fd) { fileEntry in
            try fileEntry.advise(offset: offset, length: length, advice: advice)
        }
    }

    /// Force the allocation of space in a file.
    func fd_allocate(fd: WASIAbi.Fd, offset: WASIAbi.FileSize, length: WASIAbi.FileSize) throws {
        try withFile(fd, requiring: .FD_ALLOCATE) { fileEntry in
            try fileEntry.allocate(offset: offset, length: length)
        }
    }

    /// Close a file descriptor.
    func fd_close(fd: WASIAbi.Fd) throws {
        // A borrowed entry (e.g. process stdio) leaves the guest's table, but
        // the resource behind it stays open. An entry still in use by another
        // thread is closed by that thread once its call returns.
        let toClose = try fdTable.withLock { table throws(WASIAbi.Errno) in try table.remove(fd) }
        try toClose?.asEntry().close()
    }

    /// Synchronize the data of a file to disk.
    func fd_datasync(fd: WASIAbi.Fd) throws {
        try withFile(fd) { fileEntry in
            try fileEntry.datasync()
        }
    }

    /// Get the attributes of a file descriptor.
    /// - Parameter fileDescriptor: File descriptor to get attribute.
    func fd_fdstat_get(fileDescriptor: UInt32) throws -> WASIAbi.FdStat {
        try fdStat(fileDescriptor)
    }

    /// The status of `fd`, with the rights `fd_fdstat_set_rights` left it.
    private func fdStat(_ fd: WASIAbi.Fd) throws -> WASIAbi.FdStat {
        let stat = try withEntry(fd) { entry in
            switch entry {
            case .file(let entry):
                return try entry.fdStat()
            case .directory:
                return WASIAbi.FdStat(
                    fsFileType: .DIRECTORY,
                    fsFlags: [],
                    fsRightsBase: .DIRECTORY_BASE_RIGHTS,
                    fsRightsInheriting: .DIRECTORY_INHERITING_RIGHTS
                )
            }
        }
        guard let limit = fdTable.withLock({ $0.rightsLimit(of: fd) }) else { return stat }
        return WASIAbi.FdStat(
            fsFileType: stat.fsFileType, fsFlags: stat.fsFlags,
            fsRightsBase: stat.fsRightsBase.intersection(limit.base),
            fsRightsInheriting: stat.fsRightsInheriting.intersection(limit.inheriting)
        )
    }

    /// Adjust the flags associated with a file descriptor.
    func fd_fdstat_set_flags(fd: WASIAbi.Fd, flags: WASIAbi.Fdflags) throws {
        try withFile(fd) { fileEntry in
            try fileEntry.setFdStatFlags(flags)
        }
    }

    /// Adjust the rights associated with a file descriptor.
    func fd_fdstat_set_rights(
        fd: WASIAbi.Fd,
        fsRightsBase: WASIAbi.Rights,
        fsRightsInheriting: WASIAbi.Rights
    ) throws {
        // Rights can only be taken away: asking for one the descriptor lacks fails.
        let current = try fdStat(fd)
        guard current.fsRightsBase.isSuperset(of: fsRightsBase),
            current.fsRightsInheriting.isSuperset(of: fsRightsInheriting)
        else {
            throw WASIAbi.Errno.ENOTCAPABLE
        }
        try fdTable.withLock { table throws(WASIAbi.Errno) in
            try table.setRightsLimit(fd, base: fsRightsBase, inheriting: fsRightsInheriting)
        }
    }

    /// Return the attributes of an open file.
    func fd_filestat_get(fd: WASIAbi.Fd) throws -> WASIAbi.Filestat {
        return try withEntry(fd) { entry in
            try entry.asEntry().attributes()
        }
    }

    /// Adjust the size of an open file. If this increases the file's size, the extra bytes are filled with zeros.
    func fd_filestat_set_size(fd: WASIAbi.Fd, size: WASIAbi.FileSize) throws {
        try withFile(fd) { entry in
            try entry.setFilestatSize(size)
        }
    }

    /// Adjust the timestamps of an open file or directory.
    func fd_filestat_set_times(
        fd: WASIAbi.Fd, atim: WASIAbi.Timestamp, mtim: WASIAbi.Timestamp,
        fstFlags: WASIAbi.FstFlags
    ) throws {
        try withEntry(fd) { entry in
            try entry.asEntry().setTimes(atim: atim, mtim: mtim, fstFlags: fstFlags)
        }
    }

    /// Read from a file descriptor, without using and updating the file descriptor's offset.
    func fd_pread<M: GuestMemory>(
        fd: WASIAbi.Fd, iovs: UnsafeGuestBufferPointer<WASIAbi.IOVec>,
        offset: WASIAbi.FileSize,
        memory: M
    ) throws -> WASIAbi.Size {
        return try withFile(fd, requiring: .FD_READ) { fileEntry in
            try fileEntry.pread(into: GuestBuffers(iovs: iovs, memory: memory), offset: offset)
        }
    }

    /// Return a description of the given preopened file descriptor.
    func fd_prestat_get(fd: WASIAbi.Fd) throws -> WASIAbi.Prestat {
        let preopenPath = try fdTable.withLock { table -> String in
            guard case .directory(let entry) = table[fd],
                let preopenPath = entry.preopenPath
            else {
                throw WASIAbi.Errno.EBADF
            }
            return preopenPath
        }
        return .dir(WASIAbi.PrestatDir(preopenPath.utf8.count))
    }

    /// Return a directory name of the given preopened file descriptor
    func fd_prestat_dir_name<M: GuestMemory>(fd: WASIAbi.Fd, path: UnsafeGuestPointer<UInt8>, maxPathLength: WASIAbi.Size, memory: M) throws {
        var preopenPath = try fdTable.withLock { table -> String in
            guard case .directory(let entry) = table[fd],
                let preopenPath = entry.preopenPath
            else {
                throw WASIAbi.Errno.EBADF
            }
            return preopenPath
        }

        try preopenPath.withUTF8 { bytes in
            guard bytes.count <= maxPathLength else {
                throw WASIAbi.Errno.ENAMETOOLONG
            }
            // Map what is written, not `maxPathLength`: that is the capacity
            // the guest declares, which it need not have actually reserved.
            try path.withHostPointer(in: memory, count: bytes.count) { buffer in
                UnsafeMutableRawBufferPointer(buffer).copyBytes(from: bytes)
            }
        }
    }

    /// Write to a file descriptor, without using and updating the file descriptor's offset.
    func fd_pwrite<M: GuestMemory>(
        fd: WASIAbi.Fd, iovs: UnsafeGuestBufferPointer<WASIAbi.IOVec>,
        offset: WASIAbi.FileSize,
        memory: M
    ) throws -> WASIAbi.Size {
        return try withFile(fd, requiring: .FD_WRITE) { fileEntry in
            try fileEntry.pwrite(vectored: GuestBuffers(iovs: iovs, memory: memory), offset: offset)
        }
    }

    /// Read from a file descriptor.
    func fd_read<M: GuestMemory>(
        fd: WASIAbi.Fd,
        iovs: UnsafeGuestBufferPointer<WASIAbi.IOVec>,
        memory: M
    ) throws -> WASIAbi.Size {
        return try withFile(fd, requiring: .FD_READ) { fileEntry in
            try fileEntry.read(into: GuestBuffers(iovs: iovs, memory: memory))
        }
    }

    /// Read directory entries from a directory.
    func fd_readdir<M: GuestMemory>(
        fd: WASIAbi.Fd,
        buffer: UnsafeGuestBufferPointer<UInt8>,
        cookie: WASIAbi.DirCookie,
        memory: M
    ) throws -> WASIAbi.Size {
        func readDirectoryEntries(
            from dirEntry: any WASIDir
        ) throws -> WASIAbi.Size {
            var entries = try dirEntry.readEntries(cookie: cookie)
            defer { entries.close() }
            var bufferUsed: WASIAbi.Size = 0
            let totalBufferSize = buffer.count
            while let result = entries.next() {
                var (entry, name) = try result.get()
                do {
                    // 1. Copy dirent to the buffer
                    // Copy dirent as much as possible even though the buffer doesn't have enough remaining space
                    let copyingBytes = min(WASIAbi.Dirent.sizeInGuest, totalBufferSize - bufferUsed)
                    let rangeStart = buffer.baseAddress.raw.advanced(by: bufferUsed)
                    let rangeEnd = rangeStart.advanced(by: copyingBytes)
                    try WASIAbi.Dirent.writeToGuest(unalignedAt: rangeStart, end: rangeEnd, in: memory, value: entry)
                    bufferUsed += copyingBytes

                    // bail out if the remaining buffer space is not enough
                    if copyingBytes < WASIAbi.Dirent.sizeInGuest {
                        return totalBufferSize
                    }
                }

                do {
                    // 2. Copy name string to the buffer
                    // Same truncation rule applied as above
                    let copyingBytes = min(entry.dirNameLen, totalBufferSize - bufferUsed)
                    let rangeStart = buffer.baseAddress.raw.advanced(by: bufferUsed)
                    try name.withUTF8 { bytes in
                        try rangeStart.withHostPointer(in: memory, count: Int(copyingBytes)) { hostBuffer in
                            hostBuffer.copyMemory(
                                from: UnsafeRawBufferPointer(start: bytes.baseAddress, count: Int(copyingBytes))
                            )
                        }
                    }
                    bufferUsed += copyingBytes

                    // bail out if the remaining buffer space is not enough
                    if copyingBytes < entry.dirNameLen {
                        return totalBufferSize
                    }
                }
            }
            return bufferUsed
        }

        return try withEntry(fd) { entry in
            guard case .directory(let dirEntry) = entry else {
                throw WASIAbi.Errno.EBADF
            }
            return try readDirectoryEntries(from: dirEntry)
        }
    }

    /// Atomically replace a file descriptor by renumbering another file descriptor.
    func fd_renumber(fd: WASIAbi.Fd, to toFd: WASIAbi.Fd) throws {
        // The displaced entry is closed as in `fd_close`.
        let toClose = try fdTable.withLock { table throws(WASIAbi.Errno) in try table.renumber(fd, to: toFd) }
        try toClose?.asEntry().close()
    }

    /// Move the offset of a file descriptor.
    func fd_seek(fd: WASIAbi.Fd, offset: WASIAbi.FileDelta, whence: WASIAbi.Whence) throws -> WASIAbi.FileSize {
        return try withFile(fd, requiring: .FD_SEEK) { fileEntry in
            try fileEntry.seek(offset: offset, whence: whence)
        }
    }

    /// Synchronize the data and metadata of a file to disk.
    func fd_sync(fd: WASIAbi.Fd) throws {
        try withFile(fd) { fileEntry in
            try fileEntry.sync()
        }
    }

    /// Return the current offset of a file descriptor.
    func fd_tell(fd: WASIAbi.Fd) throws -> WASIAbi.FileSize {
        return try withFile(fd, requiring: .FD_TELL) { fileEntry in
            try fileEntry.tell()
        }
    }

    /// POSIX `writev` equivalent.
    /// - Parameters:
    ///   - fileDescriptor: File descriptor to write to.
    ///   - ioVectors: Buffer pointer to an array of byte buffers to write.
    /// - Returns: Number of bytes written.
    func fd_write<M: GuestMemory>(
        fileDescriptor: WASIAbi.Fd,
        ioVectors: UnsafeGuestBufferPointer<WASIAbi.IOVec>,
        memory: M
    ) throws -> UInt32 {
        return try withFile(fileDescriptor, requiring: .FD_WRITE) { entry in
            try entry.write(vectored: GuestBuffers(iovs: ioVectors, memory: memory))
        }
    }

    /// Create a directory.
    func path_create_directory(dirFd: WASIAbi.Fd, path: String) throws {
        try withDirectory(dirFd) { dirEntry in
            try dirEntry.createDirectory(atPath: path)
        }
    }

    /// Return the attributes of a file or directory.
    func path_filestat_get(
        dirFd: WASIAbi.Fd, flags: WASIAbi.LookupFlags, path: String
    ) throws -> WASIAbi.Filestat {
        return try withDirectory(dirFd) { dirEntry in
            try dirEntry.attributes(
                path: path, symlinkFollow: flags.contains(.SYMLINK_FOLLOW)
            )
        }
    }

    /// Adjust the timestamps of a file or directory.
    func path_filestat_set_times(
        dirFd: WASIAbi.Fd, flags: WASIAbi.LookupFlags,
        path: String, atim: WASIAbi.Timestamp, mtim: WASIAbi.Timestamp,
        fstFlags: WASIAbi.FstFlags
    ) throws {
        try withDirectory(dirFd) { dirEntry in
            try dirEntry.setFilestatTimes(
                path: path, atim: atim, mtim: mtim,
                fstFlags: fstFlags,
                symlinkFollow: flags.contains(.SYMLINK_FOLLOW)
            )
        }
    }

    /// Create a hard link.
    func path_link(
        oldFd: WASIAbi.Fd, oldFlags: WASIAbi.LookupFlags, oldPath: String,
        newFd: WASIAbi.Fd, newPath: String
    ) throws {
        // Following a symlink at `oldPath` could link to a file outside the sandbox, so it is
        // refused, as in wasmtime.
        guard !oldFlags.contains(.SYMLINK_FOLLOW) else {
            throw WASIAbi.Errno.EINVAL
        }
        try withDirectory(oldFd) { oldDirEntry in
            try withDirectory(newFd) { newDirEntry in
                try oldDirEntry.link(from: oldPath, toDir: newDirEntry, to: newPath)
            }
        }
    }

    /// Open a file or directory.
    ///
    /// Lookup, open, and push share one `fdTable` lock scope: the new entry holds
    /// non-Sendable existentials, so it must be built inside the closure to satisfy
    /// the lock's `sending` requirement. A full table is rejected before the open,
    /// so a successful open is never orphaned by a failing install.
    func path_open(
        dirFd: WASIAbi.Fd,
        dirFlags: WASIAbi.LookupFlags,
        path: String,
        oflags: WASIAbi.Oflags,
        fsRightsBase: WASIAbi.Rights,
        fsRightsInheriting: WASIAbi.Rights,
        fdflags: WASIAbi.Fdflags
    ) throws -> WASIAbi.Fd {
        // Opened without holding the table's lock, as opening can block, such as on a FIFO with
        // no writer, and every other descriptor operation would wait for it. The directory stays
        // open meanwhile, as for any call on it.
        try withDirectory(dirFd) { dirEntry in
            guard fdTable.withLock({ $0.hasCapacity }) else {
                throw WASIAbi.Errno.ENFILE
            }
            let newEntry = try fileSystem.openAt(
                dirFd: dirEntry,
                path: path,
                oflags: oflags,
                fsRightsBase: fsRightsBase,
                fsRightsInheriting: fsRightsInheriting,
                fdflags: fdflags,
                symlinkFollow: dirFlags.contains(.SYMLINK_FOLLOW)
            )
            do {
                return try fdTable.withLock { table in try table.push(newEntry) }
            } catch {
                // The table filled up while the file was opened.
                try? newEntry.asEntry().close()
                throw error
            }
        }
    }

    /// Read the contents of a symbolic link.
    func path_readlink<M: GuestMemory>(fd: WASIAbi.Fd, path: String, buffer: UnsafeGuestBufferPointer<UInt8>, memory: M) throws -> WASIAbi.Size {
        let linkBytes = try withDirectory(fd) { dirEntry in
            try dirEntry.readlink(atPath: path)
        }
        let bytesWritten = min(Int(buffer.count), linkBytes.count)
        if bytesWritten > 0 {
            // Map the prefix the link fills, not the whole buffer the guest
            // declared: the rest of it need not be addressable.
            try buffer.baseAddress.withHostPointer(in: memory, count: bytesWritten) { hostBuffer in
                linkBytes.withUnsafeBytes { linkBytes in
                    guard let source = linkBytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    hostBuffer.baseAddress?.update(from: source, count: bytesWritten)
                }
            }
        }
        return WASIAbi.Size(bytesWritten)
    }

    /// Remove a directory.
    func path_remove_directory(dirFd: WASIAbi.Fd, path: String) throws {
        try withDirectory(dirFd) { dirEntry in
            try dirEntry.removeDirectory(atPath: path)
        }
    }

    /// Rename a file or directory.
    func path_rename(
        oldFd: WASIAbi.Fd, oldPath: String,
        newFd: WASIAbi.Fd, newPath: String
    ) throws {
        try withDirectory(oldFd) { oldDirEntry in
            try withDirectory(newFd) { newDirEntry in
                try oldDirEntry.rename(from: oldPath, toDir: newDirEntry, to: newPath)
            }
        }
    }

    /// Create a symbolic link.
    func path_symlink(oldPath: String, dirFd: WASIAbi.Fd, newPath: String) throws {
        try withDirectory(dirFd) { dirEntry in
            try dirEntry.symlink(from: oldPath, to: newPath)
        }
    }

    /// Unlink a file.
    func path_unlink_file(dirFd: WASIAbi.Fd, path: String) throws {
        try withDirectory(dirFd) { dirEntry in
            try dirEntry.removeFile(atPath: path)
        }
    }

    /// Concurrently poll for the occurrence of a set of events.
    func poll_oneoff<M: GuestMemory>(
        subscriptions: UnsafeGuestBufferPointer<WASIAbi.Subscription>,
        events: UnsafeGuestBufferPointer<WASIAbi.Event>,
        memory: M
    ) throws -> WASIAbi.Size {
        guard !subscriptions.isEmpty else { throw WASIAbi.Errno.EINVAL }
        let materializedSubscriptions = try (0..<subscriptions.count).map { try subscriptions.read(at: $0, in: memory) }
        // Hold every polled descriptor for the wait, as `withEntry` does. An
        // fd missing here is left for `poll` to reject, after the
        // subscriptions before it have been validated.
        let (table, slots) = fdTable.withLock { table in
            let slots = materializedSubscriptions.compactMap { subscription -> FdSlot? in
                switch subscription.union {
                case .fdRead(let fd), .fdWrite(let fd): return table.acquire(fd)
                case .clock, .unknown: return nil
                }
            }
            return (table, slots)
        }
        defer {
            let toClose = fdTable.withLock { table in slots.compactMap { table.release($0) } }
            for entry in toClose { try? entry.asEntry().close() }
        }
        return try poll(subscriptions: materializedSubscriptions, events: events, table, memory: memory, now: { try self.clock_time_get(id: $0, precision: 0) })
    }

    /// Runs `body` with the file at `fd`, which `ENOTSOCK` says cannot be a directory.
    private func withSocket<R>(
        _ fd: WASIAbi.Fd, requiring rights: WASIAbi.Rights, _ body: (any WASIFile) throws -> R
    ) throws -> R {
        try withEntry(fd, requiring: rights) { entry in
            guard case .file(let file) = entry else { throw WASIAbi.Errno.ENOTSOCK }
            return try body(file)
        }
    }

    /// Accept a new incoming connection on a listening socket.
    func sock_accept(fd: WASIAbi.Fd, flags: WASIAbi.Fdflags) throws -> WASIAbi.Fd {
        guard flags.isSubset(of: .NONBLOCK) else { throw WASIAbi.Errno.EINVAL }
        let accepted = try withSocket(fd, requiring: .SOCK_ACCEPT) { try $0.socketAccept(flags: flags) }
        do {
            return try fdTable.withLock { table in try table.push(.file(accepted)) }
        } catch {
            try? accepted.close()
            throw error
        }
    }

    /// Receive a message from a socket.
    func sock_recv<M: GuestMemory>(
        fd: WASIAbi.Fd, iovs: UnsafeGuestBufferPointer<WASIAbi.IOVec>, flags: WASIAbi.Riflags, memory: M
    ) throws -> (WASIAbi.Size, WASIAbi.Roflags) {
        guard flags.isSubset(of: [.RECV_PEEK, .RECV_WAITALL]) else { throw WASIAbi.Errno.EINVAL }
        return try withSocket(fd, requiring: .FD_READ) { file in
            try file.socketReceive(into: GuestBuffers(iovs: iovs, memory: memory), flags: flags)
        }
    }

    /// Send a message on a socket.
    func sock_send<M: GuestMemory>(
        fd: WASIAbi.Fd, iovs: UnsafeGuestBufferPointer<WASIAbi.IOVec>, flags: UInt16, memory: M
    ) throws -> WASIAbi.Size {
        // No send flags are defined.
        guard flags == 0 else { throw WASIAbi.Errno.EINVAL }
        return try withSocket(fd, requiring: .FD_WRITE) { file in
            try file.socketSend(vectored: GuestBuffers(iovs: iovs, memory: memory))
        }
    }

    /// Shut down socket send and receive channels.
    func sock_shutdown(fd: WASIAbi.Fd, how: WASIAbi.Sdflags) throws {
        try withSocket(fd, requiring: .SOCK_SHUTDOWN) { file in
            guard !how.isEmpty, how.isSubset(of: [.RD, .WR]) else { throw WASIAbi.Errno.EINVAL }
            try file.socketShutdown(how)
        }
    }

    /// Send a signal to the process of the calling thread.
    ///
    /// A guest has no way to handle a signal, so it takes its default action: one that would
    /// end a POSIX process ends the guest, as `proc_exit` does, with 128 plus the signal's
    /// number as its exit code, as a shell reports it. A signal that is ignored by default, or
    /// that would stop the process or continue it, does nothing, as nothing could continue it.
    func proc_raise(signal: UInt32) throws {
        // WASI's `signal` enumeration: NONE is 0, then HUP to SYS, 1 to 30.
        switch signal {
        // NONE; CHLD, CONT, STOP, TSTP, TTIN, TTOU and URG; WINCH.
        case 0, 16...22, 27:
            return
        case 1...30:
            throw WASIExitCode(code: 128 + signal)
        default:
            throw WASIAbi.Errno.EINVAL
        }
    }

    /// Temporarily yield execution of the calling thread.
    func sched_yield() throws {
        try PlatformScheduler.yieldCurrentThread()
    }

    /// Write high-quality random data into a buffer.
    func random_get<M: GuestMemory>(buffer: UnsafeGuestPointer<UInt8>, length: WASIAbi.Size, memory: M) throws {
        guard length > 0 else { return }
        try buffer.withHostPointer(in: memory, count: Int(length)) { hostBuffer in
            try self.randomGenerator.withLock { rng in
                try rng.fill(buffer: hostBuffer)
            }
        }
    }
}
