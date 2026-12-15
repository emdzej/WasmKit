// System clocks for the WASI platform layer, wrapping `clock_gettime`.
// Windows clocks use QueryPerformanceCounter/GetSystemTimePreciseAsFileTime
// directly in `PALSystemClocks.swift` and don't go through this wrapper.
import Darwin

/// A system clock in canonical form; each case maps to the platform's
/// nearest `clockid_t` (or fails with `notSupported` where none exists).
enum PlatformClock {
    /// A monotonic clock that keeps counting across system sleep where the
    /// platform offers one.
    case monotonic
    /// The wall clock.
    case realtime
    /// Darwin's raw uptime clock (`CLOCK_UPTIME_RAW`); Linux's raw
    /// monotonic clock.
    case rawUptime
    /// BSD's uptime clock.
    case uptime
    /// The CPU time the process has used.
    case processCPUTime
    /// The CPU time the calling thread has used.
    case threadCPUTime

    func currentTime() throws -> FileTime {
        var timeSpec = timespec()
        try valueOrErrno(retryOnInterrupt: false) { clock_gettime(_clockID(), &timeSpec) }
        return FileTime(seconds: Int(timeSpec.tv_sec), nanoseconds: Int(timeSpec.tv_nsec))
    }

    func resolution() throws -> FileTime {
        var timeSpec = timespec()
        try valueOrErrno(retryOnInterrupt: false) { clock_getres(_clockID(), &timeSpec) }
        return FileTime(seconds: Int(timeSpec.tv_sec), nanoseconds: Int(timeSpec.tv_nsec))
    }

    private func _clockID() -> clockid_t {
        switch self {
        case .monotonic: return CLOCK_MONOTONIC
        case .realtime: return CLOCK_REALTIME
        case .rawUptime: return CLOCK_UPTIME_RAW
        case .uptime: return CLOCK_UPTIME_RAW
        case .processCPUTime: return CLOCK_PROCESS_CPUTIME_ID
        case .threadCPUTime: return CLOCK_THREAD_CPUTIME_ID
        }
    }
}
