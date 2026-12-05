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
    try withoutActuallyEscaping(body) { body in
        let box = LargeStackBox(body)
        let done = DispatchSemaphore(value: 0)
        // The thread captures only the box: Foundation's thread may keep its block after it
        // finishes, and `body` must not outlive this call.
        let thread = Thread {
            box.result = Result { try box.body!() }
            done.signal()
        }
        thread.stackSize = 8 << 20
        thread.start()
        done.wait()
        box.body = nil
        return try box.result!.get()
    }
}

/// What `onLargeStack`'s thread runs, and what it hands back once it signals.
private final class LargeStackBox<R>: @unchecked Sendable {
    var body: (() throws -> R)?
    var result: Result<R, any Error>?

    init(_ body: @escaping () throws -> R) {
        self.body = body
    }
}
