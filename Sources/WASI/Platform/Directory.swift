import WasmTypes

struct DirEntry {
    let preopenPath: String?
    let fd: FileDescriptor
    /// The stream the last `fd_readdir` left off in, for the next one to continue.
    let readdirCache = ReaddirCache()
}

/// The directory stream an `fd_readdir` call stopped in, kept so that the call continuing from
/// the cookie it returned does not reopen the directory and skip every entry before it, which
/// makes listing a directory quadratic in its size.
final class ReaddirCache: Sendable {
    struct Position: @unchecked Sendable {
        /// The stream, and the descriptor it owns. Only one call uses it at a time: it is taken
        /// out of the cache while a call reads it.
        let stream: FileDescriptor.DirectoryStream
        /// The index of the entry the stream reads next.
        let nextIndex: Int
        /// The last entry read, at `nextIndex - 1`. A call whose buffer it did not fit in returns
        /// a cookie that asks for it again.
        let last: Result<WASIReaddirElement, any Error>?
    }

    private let position = PlatformMutex<Position?>(nil)

    /// The stream to continue at `cookie` from, if the last call left off there.
    func take(cookie: WASIAbi.DirCookie) -> (Position, replaying: Result<WASIReaddirElement, any Error>?)? {
        let cached = position.withLock { position -> Position? in
            defer { position = nil }
            return position
        }
        guard let cached else { return nil }
        if cookie == WASIAbi.DirCookie(cached.nextIndex) {
            return (cached, nil)
        }
        if let last = cached.last, cookie == WASIAbi.DirCookie(cached.nextIndex - 1) {
            return (cached, last)
        }
        cached.stream.close()
        return nil
    }

    /// Keeps `newPosition` for the next call, closing any stream kept already.
    func keep(_ newPosition: Position) {
        let replaced = position.withLock { position -> Position? in
            defer { position = newPosition }
            return position
        }
        replaced?.stream.close()
    }

    /// Closes the kept stream, if any.
    func close() {
        let cached = position.withLock { position -> Position? in
            defer { position = nil }
            return position
        }
        cached?.stream.close()
    }
}

extension DirEntry: WASIDir, FdWASIEntry {
    func readlink(atPath path: String) throws -> [UInt8] {
        // Capability checking is owned by `SandboxPrimitives.readlinkAt`.
        try SandboxPrimitives.readlinkAt(start: fd, path: path)
    }

    func openFile(
        symlinkFollow: Bool,
        path: String,
        oflags: WASIAbi.Oflags,
        accessMode: FileAccessMode,
        fdflags: WASIAbi.Fdflags
    ) throws -> FileDescriptor {
        var options: FileDescriptor.OpenOptions = []
        if !symlinkFollow {
            options.insert(.noFollow)
        }

        if oflags.contains(.DIRECTORY) {
            options.insert(.directory)
        } else {
            // For regular file
            if oflags.contains(.CREAT) {
                options.insert(.create)
            }
            if oflags.contains(.EXCL) {
                options.insert(.exclusiveCreate)
            }
            if oflags.contains(.TRUNC) {
                options.insert(.truncate)
            }
        }

        // A trailing "/" is dropped by guest path parsing, but it means the
        // last component is expected to be a directory, so check it here
        // before parsing the path string.
        if path.hasSuffix("/") {
            options.insert(.directory)
        }

        // APPEND, NONBLOCK and the sync modes, which `fd_fdstat_get` then reports back.
        options.formUnion(fdflags.platformOpenOptions)

        let mode: FileDescriptor.AccessMode
        switch (accessMode.contains(.read), accessMode.contains(.write)) {
        case (true, true): mode = .readWrite
        case (true, false): mode = .readOnly
        case (false, true): mode = .writeOnly
        case (false, false):
            // If not opened for neither write nor read, set read mode by default
            // because underlying `openat` requires mode but WASI's
            // `path_open` can omit FD_READ.
            // https://man7.org/linux/man-pages/man2/open.2.html
            // > The argument flags must include one of the following access
            // > modes: O_RDONLY, O_WRONLY, or O_RDWR.  These request opening the
            // > file read-only, write-only, or read/write, respectively.
            mode = .readOnly
        }

        let newFd = try SandboxPrimitives.openAt(
            start: self.fd,
            path: GuestPath(path), mode: mode, options: options,
            // Use 0o600 open mode as the minimum permission
            permissions: .ownerReadWrite
        )
        return newFd
    }

    func setFilestatTimes(
        path: String,
        atim: WASIAbi.Timestamp, mtim: WASIAbi.Timestamp,
        fstFlags: WASIAbi.FstFlags, symlinkFollow: Bool
    ) throws {
        let (access, modification) = try WASIAbi.Timestamp.platformTimeSpec(
            atim: atim, mtim: mtim, fstFlags: fstFlags
        )
        if !symlinkFollow {
            // A symlink cannot be opened to retime it, so the call goes through its directory.
            // The last component is not followed, so it cannot lead out of the sandbox.
            let result = try SandboxPrimitives.openParent(start: fd, path: path)
            try result.withFields { dir, basename in
                try dir.setTimes(at: basename, access: access, modification: modification, options: .noFollow)
            }
            return
        }
        // `futimens` needs ownership, not write access: opening for writing would fail on
        // directories (EISDIR) and on read-only files the guest may still retime. With no
        // access mode, `openFile` opens read-only.
        let fd = try openFile(
            symlinkFollow: symlinkFollow, path: path,
            oflags: [], accessMode: [], fdflags: []
        )
        try withThrowing {
            try fd.setTimes(access: access, modification: modification)
        } defer: {
            try fd.close()
        }
    }

    func removeFile(atPath path: String) throws {
        let result = try SandboxPrimitives.openParent(start: fd, path: path)
        try result.withFields { dir, basename in
            try dir.remove(at: basename, options: [])
        }
    }

    func removeDirectory(atPath path: String) throws {
        let path = SandboxPrimitives.stripDirSuffix(path)
        let result = try SandboxPrimitives.openParent(start: fd, path: path)
        try result.withFields { dir, basename in
            try dir.remove(at: basename, options: .removeDirectory)
        }
    }

    func symlink(from sourcePath: String, to destPath: String) throws {
        // Path resolution refuses absolute targets, so such a link could never be used inside
        // the sandbox; refusing it here also keeps it from pointing anything else at the host.
        guard !GuestPath(sourcePath).isAbsolute else { throw WASIAbi.Errno.EPERM }
        let result = try SandboxPrimitives.openParent(
            start: fd, path: destPath
        )
        try result.withFields { destDir, destBasename in
            try destDir.createSymlink(original: sourcePath, link: destBasename)
        }
    }

    func link(from sourcePath: String, toDir newDir: any WASIDir, to destPath: String) throws {
        guard let newDir = newDir as? Self else {
            throw WASIAbi.Errno.EBADF
        }
        let sourceResult = try SandboxPrimitives.openParent(start: fd, path: sourcePath)
        let destResult = try SandboxPrimitives.openParent(start: newDir.fd, path: destPath)
        try sourceResult.withFields { sourceDir, sourceBasename in
            try destResult.withFields { destDir, destBasename in
                try sourceDir.createHardLink(at: sourceBasename, to: destDir, at: destBasename)
            }
        }
    }

    func rename(from sourcePath: String, toDir newDir: any WASIDir, to destPath: String) throws {
        guard let newDir = newDir as? Self else {
            throw WASIAbi.Errno.EBADF
        }

        // As a special case, rename ignores a trailing slash rather than treating
        // it as equivalent to a trailing slash-dot, so strip any trailing slashes
        // for the purposes of openParent.
        let oldHasTrailingSlash = SandboxPrimitives.pathHasTrailingSlash(sourcePath)
        let newHasTrailingSlash = SandboxPrimitives.pathHasTrailingSlash(destPath)

        let oldPath = SandboxPrimitives.stripDirSuffix(sourcePath)
        let newPath = SandboxPrimitives.stripDirSuffix(destPath)

        let sourceResult = try SandboxPrimitives.openParent(
            start: fd, path: oldPath
        )
        let destResult = try SandboxPrimitives.openParent(
            start: newDir.fd, path: newPath
        )
        try sourceResult.withFields { sourceDir, sourceBasename in
            try destResult.withFields { destDir, destBasename in
                // Re-append a slash if the original path had one
                let finalSourceBasename = oldHasTrailingSlash ? sourceBasename + "/" : sourceBasename
                let finalDestBasename = newHasTrailingSlash ? destBasename + "/" : destBasename

                try sourceDir.rename(
                    at: finalSourceBasename,
                    to: destDir,
                    at: finalDestBasename
                )
            }
        }
    }

    struct HostDirectoryIterator: WASIReaddirIterator {
        let fd: FileDescriptor
        let stream: FileDescriptor.DirectoryStream
        let cache: ReaddirCache
        var entryIndex: Int
        /// An entry the previous call read but did not return all of, to return first.
        var replaying: Result<ReaddirElement, any Error>?
        var last: Result<ReaddirElement, any Error>?

        init(
            fd: FileDescriptor,
            cookie: WASIAbi.DirCookie,
            cache: ReaddirCache
        ) throws {
            self.fd = fd
            self.cache = cache
            if let (position, replaying) = cache.take(cookie: cookie) {
                self.stream = position.stream
                self.entryIndex = position.nextIndex
                self.replaying = replaying
                self.last = position.last
                if replaying != nil { entryIndex -= 1 }
                return
            }

            // Duplicate fd because readdir takes the ownership of
            // the given fd and closedir also close the underlying fd
            let newFd = try fd.open(at: ".", .readOnly)
            let stream = try newFd.contentsOfDirectory()

            self.entryIndex = 0
            self.stream = stream

            // The cookie is a `u64` the guest chooses; one past the last entry
            // simply skips everything.
            let skippedCount = Int(clamping: cookie)
            while entryIndex < skippedCount {
                guard let entry = next() else { break }
                _ = try entry.get()
            }
        }

        mutating func next() -> Result<ReaddirElement, any Error>? {
            if let replaying {
                self.replaying = nil
                entryIndex += 1
                return replaying
            }
            guard let entry = stream.next() else {
                return nil
            }
            defer { entryIndex += 1 }
            let element = Result(catching: { () -> ReaddirElement in
                let entry = try entry.get()
                let name = entry.name
                let stat = try fd.attributes(at: name, options: [.noFollow])
                let dirent = WASIAbi.Dirent(
                    // We can't use telldir and seekdir because the location data
                    // is valid for only the same dirp but and there is no way to
                    // share dirp among fd_readdir calls.
                    dNext: WASIAbi.DirCookie(entryIndex + 1),
                    dIno: stat.inode,
                    dirNameLen: WASIAbi.DirNameLen(name.utf8.count),
                    dType: WASIAbi.FileType(platformFileType: entry.fileType)
                )
                return (dirent, name)
            })
            last = element
            return element
        }

        mutating func close() {
            // An entry to replay was not returned again, so the guest moved elsewhere: start over.
            guard replaying == nil else {
                stream.close()
                return
            }
            cache.keep(.init(stream: stream, nextIndex: entryIndex, last: last))
        }
    }
    func readEntries(
        cookie: WASIAbi.DirCookie
    ) throws -> WASIReaddirEntries {
        return WASIReaddirEntries(try HostDirectoryIterator(fd: fd, cookie: cookie, cache: readdirCache))
    }

    func close() throws {
        readdirCache.close()
        try fd.close()
    }

    func createDirectory(atPath path: String) throws {
        let result = try SandboxPrimitives.openParent(start: fd, path: path)
        try result.withFields { dir, basename in
            try dir.createDirectory(at: basename, permissions: .ownerReadWriteExecute)
        }
    }

    func attributes(path: String, symlinkFollow: Bool) throws -> WASIAbi.Filestat {
        // `fstatat` without `AT_SYMLINK_NOFOLLOW` resolves a final symlink on the host, where
        // its target can be any host path. Follow links here instead, with the same rules as
        // `path_open`: relative targets only, resolved inside the sandbox.
        var path = path
        var resolvedSymlinks = 0
        while true {
            let result = try SandboxPrimitives.openParent(start: fd, path: path)
            let attributes = try result.withFields { dir, basename in
                try dir.attributes(at: basename, options: [.noFollow])
            }
            guard symlinkFollow, attributes.fileType.isSymlink else {
                return WASIAbi.Filestat(stat: attributes)
            }
            guard resolvedSymlinks < PathResolution.MAX_SYMLINKS else {
                throw WASIAbi.Errno.ELOOP
            }
            resolvedSymlinks += 1

            let target = GuestPath(
                String(decoding: try SandboxPrimitives.readlinkAt(start: fd, path: path), as: UTF8.self))
            guard !target.isAbsolute else { throw WASIAbi.Errno.EPERM }
            // `openParent` only names a symlink as the final component, so the link sits in the
            // parent directory of `path` and its target is relative to that directory.
            guard let (parent, _) = splitParent(path: path) else { throw WASIAbi.Errno.ENOENT }
            path = parent.isEmpty ? target.string : parent.string + "/" + target.string
        }
    }
}
