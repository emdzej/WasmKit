// Default system clock implementations for `WallClock`/`MonotonicClock`.
// These are the only clock types that touch the platform; the protocols in
// `Clock.swift` are platform-independent and can be implemented by users on
// platforms without system clocks.

/// A monotonic clock that uses the system's monotonic clock.
public struct SystemMonotonicClock: MonotonicClock {
    public init() {}

    public func now() throws -> MonotonicClock.Instant {
        let timeSpec = try _preferredMonotonicClock.currentTime()
        return WASIAbi.Timestamp(platformTimeSpec: timeSpec)
    }

    public func resolution() throws -> MonotonicClock.Duration {
        let timeSpec = try _preferredMonotonicClock.resolution()
        return WASIAbi.Timestamp(platformTimeSpec: timeSpec)
    }
}

/// A wall clock that uses the system's wall clock.
public struct SystemWallClock: WallClock {
    public init() {}

    public func now() throws -> WallClock.Duration {
        let timeSpec = try PlatformClock.realtime.currentTime()
        return _clampedDuration(seconds: timeSpec.seconds, nanoseconds: timeSpec.nanoseconds)
    }

    public func resolution() throws -> WallClock.Duration {
        let timeSpec = try PlatformClock.realtime.resolution()
        return _clampedDuration(seconds: timeSpec.seconds, nanoseconds: timeSpec.nanoseconds)
    }
}

/// The monotonic clock variant historically used per platform.
private var _preferredMonotonicClock: PlatformClock {
    return .rawUptime
}

/// Handles potential negative time values (pre-1970 dates) by clamping to 0.
private func _clampedDuration(seconds: Int64, nanoseconds: Int64) -> WallClock.Duration {
    (
        seconds: seconds >= 0 ? UInt64(seconds) : 0,
        nanoseconds: nanoseconds >= 0 ? UInt32(nanoseconds) : 0
    )
}
