// Maps raw platform errno values onto WASI errno codes. This lives in the
// PAL because the libc errno constants it consumes are platform-domain, even
// though the mapping's output is WASI-domain.
import Darwin

// Free function so unqualified errno constants resolve to the libc values
// rather than being shadowed by `WASIAbi.Errno`'s own case names.
/// Translates a C errno value into the error the PAL reports: the WASI
/// errno, or a descriptive `WASIError` for values with no WASI equivalent.
/// Each platform implementation calls this at its own failing syscall site.
func _wasiError(fromErrno value: CInt) -> any Error {
    if let mapped = _mapErrno(value) {
        return mapped
    }
    return UnmappedPlatformError(description: "Unknown underlying OS error: \(_palStrerror(value))")
}

/// A host error with no WASI errno. A guest sees it as `EIO`, rather than trapping on a
/// failure that is the host's, not the guest's; host callers keep the description.
struct UnmappedPlatformError: Error, CustomStringConvertible {
    let description: String
}

private func _mapErrno(_ errno: CInt) -> WASIAbi.Errno? {
    switch errno {
    case 0: return nil
    case EPERM: return .EPERM
    case ENOENT: return .ENOENT
    case ESRCH: return .ESRCH
    case EINTR: return .EINTR
    case EIO: return .EIO
    case ENXIO: return .ENXIO
    case E2BIG: return .E2BIG
    case ENOEXEC: return .ENOEXEC
    case EBADF: return .EBADF
    case ECHILD: return .ECHILD
    case EDEADLK: return .EDEADLK
    case ENOMEM: return .ENOMEM
    case EACCES: return .EACCES
    case EFAULT: return .EFAULT
    case EBUSY: return .EBUSY
    case EEXIST: return .EEXIST
    case EXDEV: return .EXDEV
    case ENODEV: return .ENODEV
    case ENOTDIR: return .ENOTDIR
    case EISDIR: return .EISDIR
    case EINVAL: return .EINVAL
    case ENFILE: return .ENFILE
    case EMFILE: return .EMFILE
    case ENOTTY: return .ENOTTY
    case ETXTBSY: return .ETXTBSY
    case EFBIG: return .EFBIG
    case ENOSPC: return .ENOSPC
    case ESPIPE: return .ESPIPE
    case EROFS: return .EROFS
    case EMLINK: return .EMLINK
    case EPIPE: return .EPIPE
    case EDOM: return .EDOM
    case ERANGE: return .ERANGE
    case EAGAIN: return .EAGAIN
    case EINPROGRESS: return .EINPROGRESS
    case EALREADY: return .EALREADY
    case ENOTSOCK: return .ENOTSOCK
    case EDESTADDRREQ: return .EDESTADDRREQ
    case EMSGSIZE: return .EMSGSIZE
    case EPROTOTYPE: return .EPROTOTYPE
    case ENOPROTOOPT: return .ENOPROTOOPT
    case EPROTONOSUPPORT: return .EPROTONOSUPPORT
    case ENOTSUP: return .ENOTSUP
    case EAFNOSUPPORT: return .EAFNOSUPPORT
    case EADDRINUSE: return .EADDRINUSE
    case EADDRNOTAVAIL: return .EADDRNOTAVAIL
    case ENETDOWN: return .ENETDOWN
    case ENETUNREACH: return .ENETUNREACH
    case ENETRESET: return .ENETRESET
    case ECONNABORTED: return .ECONNABORTED
    case ECONNRESET: return .ECONNRESET
    case ENOBUFS: return .ENOBUFS
    case EISCONN: return .EISCONN
    case ENOTCONN: return .ENOTCONN
    case ETIMEDOUT: return .ETIMEDOUT
    case ECONNREFUSED: return .ECONNREFUSED
    case ELOOP: return .ELOOP
    case ENAMETOOLONG: return .ENAMETOOLONG
    case EHOSTUNREACH: return .EHOSTUNREACH
    case ENOTEMPTY: return .ENOTEMPTY
    case EDQUOT: return .EDQUOT
    case ESTALE: return .ESTALE
    case ENOLCK: return .ENOLCK
    case ENOSYS: return .ENOSYS
    case EOVERFLOW: return .EOVERFLOW
    case ECANCELED: return .ECANCELED
    case EIDRM: return .EIDRM
    case ENOMSG: return .ENOMSG
    case EILSEQ: return .EILSEQ
    case EBADMSG: return .EBADMSG
    case EMULTIHOP: return .EMULTIHOP
    case ENOLINK: return .ENOLINK
    case EPROTO: return .EPROTO
    case ENOTRECOVERABLE: return .ENOTRECOVERABLE
    case EOWNERDEAD: return .EOWNERDEAD
    default: return nil
    }
}
