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
        return try WASIAbi.FdStat(
            fsFileType: self.fileType(),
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
