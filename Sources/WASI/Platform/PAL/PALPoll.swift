// poll(2) and nanosleep(2) wrappers for the WASI platform layer.
import Darwin

enum PlatformPoll {
    struct Subscription {
        let fd: CInt
        let waitWrite: Bool
    }

    struct ReadyState: OptionSet {
        var rawValue: UInt8
        init(rawValue: UInt8) { self.rawValue = rawValue }

        static let readable = ReadyState(rawValue: 1 << 0)
        static let writable = ReadyState(rawValue: 1 << 1)
        static let hangup = ReadyState(rawValue: 1 << 2)
        static let error = ReadyState(rawValue: 1 << 3)
    }

    /// Waits for readiness of the given descriptors, or for the timeout.
    /// A nil timeout waits until a descriptor is ready.
    /// Returns one `ReadyState` per subscription (empty when not ready), or
    /// nil when the call timed out with no ready descriptor.
    static func poll(
        subscriptions: [Subscription], timeoutNanoseconds: UInt64?, maxMillisecondsPerCall: CInt = .max
    ) throws -> [ReadyState]? {
        precondition(maxMillisecondsPerCall > 0, "maxMillisecondsPerCall must be positive")
        var pollfds = subscriptions.map {
            pollfd(fd: $0.fd, events: Int16($0.waitWrite ? POLLOUT : POLLIN), revents: 0)
        }
        // A guest timeout longer than CInt.max ms is waited out over
        // several calls.
        var remainingMilliseconds = timeoutNanoseconds.map { $0 / 1_000_000 + ($0 % 1_000_000 == 0 ? 0 : 1) }
        while true {
            let timeout: CInt = remainingMilliseconds.map { min(CInt(clamping: $0), maxMillisecondsPerCall) } ?? -1
            let result = pollfds.withUnsafeMutableBufferPointer { buffer in
                poll_syscall(buffer.baseAddress, .init(buffer.count), timeout)
            }
            let err = _palErrno  // Preserve `errno` immediately after `poll`
            if result == 0 {
                guard let remaining = remainingMilliseconds, remaining > UInt64(timeout) else { return nil }
                remainingMilliseconds = remaining - UInt64(timeout)
                continue
            }
            guard result > 0 else {
                throw _wasiError(fromErrno: err)
            }
            return zip(subscriptions, pollfds).map { subscription, fd in
                var state: ReadyState = []
                if fd.revents & Int16(POLLIN) != 0 { state.insert(.readable) }
                if fd.revents & Int16(POLLOUT) != 0 { state.insert(.writable) }
                if fd.revents & Int16(POLLHUP) != 0 { state.insert(.hangup) }
                if fd.revents & Int16(POLLERR) != 0 { state.insert(.error) }
                if fd.revents & Int16(POLLNVAL) != 0 {
                    // Darwin's poll(2) reports POLLNVAL for an open character device other than a
                    // terminal, such as /dev/null, which is always ready.
                    if isCharacterDevice(fd.fd) {
                        state.insert(subscription.waitWrite ? .writable : .readable)
                    } else {
                        state.insert(.error)
                    }
                }
                return state
            }
        }
    }

    /// Sleeps until `nanoseconds` have passed, resuming after each signal
    /// interruption.
    static func sleep(nanoseconds: UInt64) throws {
        var remaining = nanoseconds
        while remaining > 0 {
            // Darwin misreports the time left after `EINTR` once `tv_sec`
            // reaches 2^32.
            let slice = min(remaining, UInt64(Int32.max) * 1_000_000_000)
            var request = timespec(tv_sec: time_t(slice / 1_000_000_000), tv_nsec: Int(slice % 1_000_000_000))
            var unslept = timespec()
            try valueOrErrno {
                let result = nanosleep(&request, &unslept)
                if result != 0 { request = unslept }
                return result
            }
            remaining -= slice
        }
    }
}

// Unshadowed libc entry point: inside `PlatformPoll.poll`, unqualified
// `poll` would resolve to the method itself.
private func poll_syscall(_ fds: UnsafeMutablePointer<pollfd>?, _ nfds: nfds_t, _ timeout: CInt) -> CInt {
    poll(fds, nfds, timeout)
}

private func isCharacterDevice(_ descriptor: CInt) -> Bool {
    var info = stat()
    return fstat(descriptor, &info) == 0 && (info.st_mode & S_IFMT) == S_IFCHR
}
