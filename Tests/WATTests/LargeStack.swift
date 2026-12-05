import Dispatch
import Foundation

/// Runs `body` on a thread with an 8 MiB stack, as large as a main thread's, and returns what
/// it returns or rethrows what it throws.
///
/// A test runs on a thread of the concurrency pool, whose stack is 512 KiB. A whole spec-test
/// file parses, encodes and runs modules whose nesting recurses, and under the address
/// sanitizer's larger frames that overflowed the pool's stack. An issue `body` records
/// is still the test's.
func onLargeStack<R>(_ body: () throws -> R) throws -> R {
    let box = LargeStackResult<R>()
    withoutActuallyEscaping(body) { body in
        let wrapped = LargeStackBody(run: body)
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.result = Result { try wrapped.run() }
            done.signal()
        }
        thread.stackSize = 8 << 20
        thread.start()
        // `body` does not escape: the thread is done with it once it signals.
        done.wait()
    }
    return try box.result!.get()
}

/// The result `onLargeStack`'s thread hands back, read once the thread signals.
private final class LargeStackResult<R>: @unchecked Sendable {
    var result: Result<R, any Error>?
}

/// The body `onLargeStack`'s thread runs, which the caller waits for.
private struct LargeStackBody<R>: @unchecked Sendable {
    let run: () throws -> R
}
