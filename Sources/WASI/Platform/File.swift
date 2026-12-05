import WasmTypes

protocol FdWASIEntry: WASIEntry {
    var fd: FileDescriptor { get }
}

extension FdWASIEntry {
    var hostFileDescriptor: CInt? { fd.rawValue }
}

protocol FdWASIFile: WASIFile, FdWASIEntry {
    var accessMode: FileAccessMode { get }
}

extension FdWASIFile {
    func fdStat() throws -> WASIAbi.FdStat {
        var fsRightsBase: WASIAbi.Rights = .FILE_BASE_RIGHTS
        if accessMode.contains(.read) {
            fsRightsBase.insert(.FD_READ)
        }
        if accessMode.contains(.write) {
            fsRightsBase.insert(.FD_WRITE)
        }
        let fileType = try self.fileType()
        if fileType == .SOCKET_STREAM || fileType == .SOCKET_DGRAM {
            fsRightsBase.formUnion([.SOCK_ACCEPT, .SOCK_SHUTDOWN])
        }
        return try WASIAbi.FdStat(
            fsFileType: fileType,
            fsFlags: self.status(),
            fsRightsBase: fsRightsBase, fsRightsInheriting: []
        )
    }

    func sync() throws {
        try fd.sync()
    }

    func datasync() throws {
        try fd.datasync()
    }

    @inlinable
    func write(vectored buffers: GuestBuffers) throws -> WASIAbi.Size {
        guard accessMode.contains(.write) else {
            throw WASIAbi.Errno.EBADF
        }
        return try buffers.transferBatches { try fd.write($0) }
    }

    @inlinable
    func pwrite(vectored buffers: GuestBuffers, offset: WASIAbi.FileSize) throws -> WASIAbi.Size {
        var currentOffset = try WASIAbi.hostOffset(offset)
        return try buffers.transferBatches {
            let nwritten = try fd.writeAll(toAbsoluteOffset: currentOffset, $0)
            currentOffset += Int64(nwritten)
            return nwritten
        }
    }

    @inlinable
    func read(into buffers: GuestBuffers) throws -> WASIAbi.Size {
        // `path_open` may omit FD_READ, but `openat` needs an access mode, so
        // the host descriptor underneath is readable even then.
        guard accessMode.contains(.read) else {
            throw WASIAbi.Errno.EBADF
        }
        return try buffers.transferBatches { try fd.read(into: $0) }
    }

    @inlinable
    func pread(into buffers: GuestBuffers, offset: WASIAbi.FileSize) throws -> WASIAbi.Size {
        guard accessMode.contains(.read) else {
            throw WASIAbi.Errno.EBADF
        }
        var currentOffset = try WASIAbi.hostOffset(offset)
        return try buffers.transferBatches {
            let count = try fd.read(fromAbsoluteOffset: currentOffset, into: $0)
            currentOffset += Int64(count)
            return count
        }
    }
}

struct RegularFileEntry: FdWASIFile {
    let fd: FileDescriptor
    let accessMode: FileAccessMode
}

/// A connection a guest accepted on a socket it was given.
struct SocketFileEntry: FdWASIFile {
    let fd: FileDescriptor
    let accessMode: FileAccessMode = [.read, .write]
}

/// A socket the embedder gave the guest, which it keeps open after the guest is done.
struct PreopenedSocketEntry: FdWASIFile {
    let fd: FileDescriptor
    let accessMode: FileAccessMode = [.read, .write]
    let isBorrowed: Bool = true
}

/// Sockets: a host descriptor that is not one fails with `ENOTSOCK`, from the host.
extension FdWASIFile {
    func socketAccept(flags: WASIAbi.Fdflags) throws -> any WASIFile {
        SocketFileEntry(fd: try fd.acceptConnection(nonBlocking: flags.contains(.NONBLOCK)))
    }

    func socketReceive(into buffers: GuestBuffers, flags: WASIAbi.Riflags) throws -> (WASIAbi.Size, WASIAbi.Roflags) {
        guard accessMode.contains(.read) else { throw WASIAbi.Errno.EBADF }
        var truncated = false
        // One `recvmsg` for all the buffers: with RECV_PEEK, a second call would see the same
        // bytes again.
        let count = try buffers.transferBatches(batchSize: max(buffers.count, 1)) { batch in
            let (count, wasTruncated) = try fd.receive(
                into: batch, peek: flags.contains(.RECV_PEEK), waitAll: flags.contains(.RECV_WAITALL)
            )
            truncated = wasTruncated
            return count
        }
        return (count, truncated ? .RECV_DATA_TRUNCATED : [])
    }

    func socketSend(vectored buffers: GuestBuffers) throws -> WASIAbi.Size {
        guard accessMode.contains(.write) else { throw WASIAbi.Errno.EBADF }
        return try buffers.transferBatches { try fd.send($0) }
    }

    func socketShutdown(_ how: WASIAbi.Sdflags) throws {
        try fd.shutdownSocket(read: how.contains(.RD), write: how.contains(.WR))
    }
}

extension RegularFileEntry {
    /// Makes the file at least `offset + length` bytes long.
    func allocate(offset: WASIAbi.FileSize, length: WASIAbi.FileSize) throws {
        try fd.allocate(offset: try WASIAbi.hostOffset(offset), length: try WASIAbi.hostOffset(length))
    }
}

extension FdWASIFile {
    func setFdStatFlags(_ flags: WASIAbi.Fdflags) throws {
        try fd.setStatus(flags.platformOpenOptions)
    }
}

struct StdioFileEntry: FdWASIFile {
    let fd: FileDescriptor
    let accessMode: FileAccessMode

    let isBorrowed: Bool = true

    func attributes() throws -> WASIAbi.Filestat {
        return WASIAbi.Filestat(
            dev: 0, ino: 0, filetype: .CHARACTER_DEVICE,
            nlink: 0, size: 0, atim: 0, mtim: 0, ctim: 0
        )
    }

    /// The descriptor is the embedder's own stdio, whose status flags it shares with the parent
    /// process: setting `O_NONBLOCK` here would outlive the guest and break the shell. Refused
    /// instead of applied.
    func setFdStatFlags(_ flags: WASIAbi.Fdflags) throws {
        throw WASIAbi.Errno.ENOTSUP
    }
}
