// Component Model async, following the canonical ABI's reference implementation,
// `design/mvp/canonical-abi/definitions.py`: tasks, threads, subtasks, waitables and waitable
// sets, streams and futures, and the `canon lift` and `canon lower` of async functions.
//
// A thread that may block runs on an OS thread of its own, as the reference's fibers do: only one
// runs at a time, each handing control to the next and waiting for it back, so the store is never
// used by two at once. A thread of a synchronous function cannot block before it returns, so it
// runs on its caller's OS thread.
//
// The trap messages follow wasmtime's, which the component model test suite checks for.

#if ComponentModel
    import ComponentModel
    import WasmParser

    #if MultiThread
        #if canImport(Darwin)
            import Darwin
        #elseif canImport(Glibc)
            import Glibc
        #elseif canImport(Musl)
            import Musl
        #elseif canImport(Android)
            import Android
        #endif
    #endif

    // MARK: - Fibers

    #if MultiThread && (canImport(Darwin) || canImport(Glibc) || canImport(Musl) || canImport(Android))
        /// A binary semaphore: `wait` returns once `signal` was called since the last `wait`.
        final class Baton: @unchecked Sendable {
            private let mutex: UnsafeMutablePointer<pthread_mutex_t>
            private let condition: UnsafeMutablePointer<pthread_cond_t>
            private var signaled = false

            init() {
                mutex = .allocate(capacity: 1)
                mutex.initialize(to: pthread_mutex_t())
                pthread_mutex_init(mutex, nil)
                condition = .allocate(capacity: 1)
                condition.initialize(to: pthread_cond_t())
                pthread_cond_init(condition, nil)
            }

            deinit {
                pthread_cond_destroy(condition)
                condition.deinitialize(count: 1)
                condition.deallocate()
                pthread_mutex_destroy(mutex)
                mutex.deinitialize(count: 1)
                mutex.deallocate()
            }

            func signal() {
                pthread_mutex_lock(mutex)
                signaled = true
                pthread_cond_signal(condition)
                pthread_mutex_unlock(mutex)
            }

            func wait() {
                pthread_mutex_lock(mutex)
                while !signaled {
                    pthread_cond_wait(condition, mutex)
                }
                signaled = false
                pthread_mutex_unlock(mutex)
            }
        }

        /// Code running on an OS thread of its own, which runs only while another waits for it:
        /// the reference's `threading.Thread` with its `fiber_lock` and `parent_lock`.
        final class Fiber: @unchecked Sendable {
            /// Signaled to let the fiber run.
            private let wake = Baton()
            /// Signaled when the fiber stops running, by suspending or finishing: the baton of
            /// whoever resumed it.
            private var parent: Baton?
            private var body: (() -> Void)?
            private(set) var isFinished = false

            /// The native stack: guest code recurses on it through host calls.
            static let stackSize = 8 << 20

            /// Creates a fiber that runs `body` when first resumed.
            init(_ body: @escaping () -> Void) throws {
                self.body = body
                var attributes = pthread_attr_t()
                pthread_attr_init(&attributes)
                defer { pthread_attr_destroy(&attributes) }
                pthread_attr_setstacksize(&attributes, Self.stackSize)
                pthread_attr_setdetachstate(&attributes, CInt(PTHREAD_CREATE_DETACHED))
                let context = Unmanaged.passRetained(self).toOpaque()
                #if canImport(Darwin)
                    var thread: pthread_t?
                    let result = pthread_create(&thread, &attributes, { context in
                        Unmanaged<Fiber>.fromOpaque(context).takeRetainedValue().run()
                        return nil
                    }, context)
                #elseif canImport(Musl)
                    // musl's `pthread_t` is an opaque pointer.
                    var thread: pthread_t?
                    let result = pthread_create(&thread, &attributes, { context in
                        Unmanaged<Fiber>.fromOpaque(context!).takeRetainedValue().run()
                        return nil
                    }, context)
                #else
                    var thread = pthread_t()
                    let result = pthread_create(&thread, &attributes, { context in
                        Unmanaged<Fiber>.fromOpaque(context!).takeRetainedValue().run()
                        return nil
                    }, context)
                #endif
                guard result == 0 else {
                    Unmanaged<Fiber>.fromOpaque(context).release()
                    throw CanonicalABIError(description: "cannot start a thread for an async task (error \(result))")
                }
            }

            private func run() {
                wake.wait()
                let body = self.body
                self.body = nil
                body?()
                isFinished = true
                let parent = self.parent
                self.parent = nil
                parent?.signal()
            }

            /// Runs the fiber until it suspends or finishes; from another OS thread.
            func resume() {
                let baton = Baton()
                parent = baton
                wake.signal()
                baton.wait()
            }

            /// Hands control back to whoever resumed the fiber, until it is resumed again; from
            /// the fiber's own OS thread.
            func suspend() {
                let parent = self.parent
                self.parent = nil
                parent?.signal()
                wake.wait()
            }

            /// Hands control to `other`, which hands it back to whoever resumed this fiber when it
            /// suspends; from the fiber's own OS thread.
            func switchTo(_ other: Fiber) {
                other.parent = parent
                parent = nil
                other.wake.signal()
                wake.wait()
            }
        }
        let fibersAvailable = true
    #else
        /// Without threads no task can block: a call that would traps instead.
        final class Fiber {
            init(_ body: @escaping () -> Void) throws {
                throw CanonicalABIError(description: "Component Model async needs the MultiThread trait and POSIX threads")
            }
            var isFinished: Bool { true }
            func resume() {}
            func suspend() {}
            func switchTo(_ other: Fiber) {}
        }
        let fibersAvailable = false
    #endif

    // MARK: - The store's scheduler

    /// The threads of a store's components, and which one is running: the reference's `Store`.
    final class ComponentAsyncRuntime {
        /// Threads waiting for something, to resume once it happens.
        var pending: [ComponentThread] = []
        /// The thread running guest code now, or `nil` when the host is.
        var current: ComponentThread?

        /// Resumes a pending thread that is ready to run, if there is one; the reference's
        /// `tick`. Threads are tried in the order they started waiting.
        func tick() throws -> Bool {
            // A thread without a fiber waits on the stack of whoever runs this loop, which wakes
            // it itself.
            guard let thread = pending.first(where: { $0.isReady && $0.canBlock }) else { return false }
            try thread.resume()
            return true
        }

        /// Runs ready threads until `isDone` holds, as a host waiting for a call does.
        func run(until isDone: () -> Bool) throws {
            while !isDone() {
                guard try tick() else {
                    throw CanonicalABIError(description: "wasm trap: deadlock detected: event loop cannot make further progress")
                }
            }
        }
    }

    extension Store {
        var componentAsync: ComponentAsyncRuntime {
            if let runtime = _componentAsync { return runtime }
            let runtime = ComponentAsyncRuntime()
            _componentAsync = runtime
            return runtime
        }
    }

    /// Traps unless the current task may block: the check every built-in that can wait makes.
    func cannotBlock() -> CanonicalABIError {
        CanonicalABIError(description: "cannot block a synchronous task before returning")
    }

    // MARK: - Threads

    enum SuspendResult: UInt32 {
        case notCancelled = 0
        case cancelled = 1
    }

    /// Lets a fiber reach its thread, which owns the fiber, until the fiber starts.
    private final class ThreadBox {
        var thread: ComponentThread?
    }

    /// A thread of a task: the reference's `Thread`.
    final class ComponentThread {
        let task: ComponentTask
        let runtime: ComponentAsyncRuntime
        /// The thread's index in its instance's table, while it is in it.
        var index: UInt32?
        /// The `context.get` and `context.set` slots.
        var context: [UInt32] = [0, 0]
        /// What the thread waits for, while it is pending.
        var readyFunction: (() -> Bool)?
        var isCancellable = false
        var suspendResult: SuspendResult?
        var inEventLoop = false
        private(set) var isRunning = false
        /// The OS thread the thread runs on, if it can block.
        private let fiber: Fiber?
        /// What the thread runs, until it starts.
        private var body: ((ComponentThread) throws -> Void)?
        /// The trap the thread ended with, for whoever resumed it last to rethrow.
        private var failure: (any Error)?

        /// Creates a suspended thread of `task`, which runs `body` once resumed, on a fiber of its
        /// own if `canBlock`.
        init(task: ComponentTask, runtime: ComponentAsyncRuntime, canBlock: Bool, body: @escaping (ComponentThread) throws -> Void) throws {
            self.task = task
            self.runtime = runtime
            self.body = body
            if canBlock {
                // The fiber runs the body only once resumed, which needs `self` initialized.
                let box = ThreadBox()
                self.fiber = try Fiber { box.thread?.runBody() }
                box.thread = self
            } else {
                self.fiber = nil
            }
            task.threads.append(self)
        }

        var canBlock: Bool { fiber != nil }
        var isSuspended: Bool { !isRunning && readyFunction == nil }
        var isPending: Bool { !isRunning && readyFunction != nil }
        var isReady: Bool { isPending && (readyFunction?() ?? false) }

        fileprivate func runBody() {
            let body = self.body
            self.body = nil
            do {
                try body?(self)
                try finish()
            } catch {
                failure = error
            }
        }

        /// The reference's `fiber_func` epilogue: the thread leaves its task and its table.
        private func finish() throws {
            task.threads.removeAll { $0 === self }
            if let index {
                _ = try? task.instance.threads.remove(index)
                self.index = nil
            }
            if task.threads.isEmpty, task.state != .resolved {
                throw CanonicalABIError(description: "wasm trap: async-lifted export failed to produce a result")
            }
        }

        /// Runs the thread until it suspends or finishes, then rethrows the trap it ended with.
        func resume(_ result: SuspendResult = .notCancelled) throws {
            precondition(!isRunning, "resuming a running thread")
            if readyFunction != nil {
                readyFunction = nil
                runtime.pending.removeAll { $0 === self }
            }
            suspendResult = result
            isRunning = true
            let previous = runtime.current
            runtime.current = self
            defer { runtime.current = previous }
            if let fiber {
                fiber.resume()
                if fiber.isFinished { isRunning = false }
            } else {
                // A thread that cannot block runs to its end now.
                defer { isRunning = false }
                runBody()
            }
            if let failure {
                self.failure = nil
                throw failure
            }
        }

        /// Stops running until resumed, returning whether that was to cancel it.
        func suspend(cancellable: Bool) throws -> SuspendResult {
            guard let fiber, task.mayBlock else { throw cannotBlock() }
            isCancellable = cancellable
            isRunning = false
            fiber.suspend()
            isRunning = true
            isCancellable = false
            let result = suspendResult ?? .notCancelled
            suspendResult = nil
            return result
        }

        /// Waits until `ready` holds. The reference may return at once when `ready` holds already; this does unless
        /// `always` asks it to suspend anyway, as a yield does, so that others run first, as in
        /// wasmtime.
        func suspend(until ready: @escaping () -> Bool, cancellable: Bool = false, always: Bool = false) throws -> SuspendResult {
            guard canBlock, task.mayBlock else { throw cannotBlock() }
            if !always, ready() { return .notCancelled }
            readyFunction = ready
            runtime.pending.append(self)
            return try suspend(cancellable: cancellable)
        }

        /// Makes a suspended thread pending, to be resumed by the event loop.
        func resumeLater() {
            readyFunction = { true }
            runtime.pending.append(self)
        }

        /// Set when a thread hands control to this one while it has no fiber and waits on its
        /// stack for that.
        private var isSwitchedTo = false

        /// Hands control to the suspended thread `other`.
        func switchTo(_ other: ComponentThread, cancellable: Bool) throws -> SuspendResult {
            guard let fiber else { return try switchFromStack(to: other, cancellable: cancellable) }
            isCancellable = cancellable
            other.suspendResult = .notCancelled
            isRunning = false
            if let otherFiber = other.fiber {
                other.isRunning = true
                runtime.current = other
                fiber.switchTo(otherFiber)
                if otherFiber.isFinished { other.isRunning = false }
                runtime.current = self
                if let failure = other.failure {
                    other.failure = nil
                    isRunning = true
                    isCancellable = false
                    throw failure
                }
            } else {
                // `other` waits further down the stack this fiber's resumer runs on: handing
                // control back to that resumer reaches it.
                other.isSwitchedTo = true
                fiber.suspend()
            }
            isRunning = true
            isCancellable = false
            let result = suspendResult ?? .notCancelled
            suspendResult = nil
            return result
        }

        /// `switchTo` for a thread without a fiber, as a synchronous task's is: it runs `other`
        /// on its own stack, then the event loop, until a thread hands control back to it or
        /// makes it pending.
        private func switchFromStack(to other: ComponentThread, cancellable: Bool) throws -> SuspendResult {
            isCancellable = cancellable
            isRunning = false
            isSwitchedTo = false
            defer {
                isRunning = true
                isCancellable = false
                runtime.current = self
            }
            try other.resume()
            while !isSwitchedTo, readyFunction == nil {
                guard try runtime.tick() else {
                    throw CanonicalABIError(description: "wasm trap: deadlock detected: event loop cannot make further progress")
                }
            }
            isSwitchedTo = false
            if readyFunction != nil {
                readyFunction = nil
                runtime.pending.removeAll { $0 === self }
            }
            let result = suspendResult ?? .notCancelled
            suspendResult = nil
            return result
        }

        /// Lets the event loop resume this thread, and hands control to `other`.
        func yieldTo(_ other: ComponentThread, cancellable: Bool) throws -> SuspendResult {
            readyFunction = { true }
            runtime.pending.append(self)
            return try switchTo(other, cancellable: cancellable)
        }
    }

    // MARK: - Tasks

    /// What an event delivers: its code and two payloads.
    struct ComponentEvent {
        enum Code: UInt32 {
            case none = 0
            case subtask = 1
            case streamRead = 2
            case streamWrite = 3
            case futureRead = 4
            case futureWrite = 5
            case taskCancelled = 6
        }
        var code: Code
        var p1: UInt32
        var p2: UInt32

        static let none = ComponentEvent(code: .none, p1: 0, p2: 0)
        static let cancelled = ComponentEvent(code: .taskCancelled, p1: 0, p2: 0)
    }

    /// A call into a component function, which its caller may ask to cancel: the reference's
    /// `Call`.
    protocol ComponentCall: AnyObject {
        func requestCancellation() throws
    }

    /// A call of a host function, which is over once it returns.
    final class FinishedCall: ComponentCall {
        func requestCancellation() throws {}
    }

    /// A call of a lifted function: the reference's `Task`.
    final class ComponentTask: ComponentCall {
        enum State {
            case initial
            case pendingCancel
            case cancelDelivered
            case resolved
        }

        var state = State.initial
        let options: CanonOptions
        let instance: ComponentInstanceState
        let type: ComponentFuncType
        /// The task that made the call, or `nil` for the host.
        let supertask: ComponentTask?
        /// Delivers the results, or `nil` when the task was cancelled.
        let onResolve: ([ComponentValue]?) throws -> Void
        /// The borrows lowered into the call, which must be dropped before it returns.
        let scope = CallScope()
        var threads: [ComponentThread] = []

        init(
            options: CanonOptions, instance: ComponentInstanceState, type: ComponentFuncType,
            supertask: ComponentTask?, onResolve: @escaping ([ComponentValue]?) throws -> Void
        ) {
            self.options = options
            self.instance = instance
            self.type = type
            self.supertask = supertask
            self.onResolve = onResolve
        }

        /// Traps if a call from `caller` into `instance` might re-enter an instance on the stack.
        static func trapIfRecursive(_ caller: ComponentTask?, into instance: ComponentInstanceState, fromHost: Bool) throws {
            if instance.callMightBeRecursive(from: caller, fromHost: fromHost) {
                throw CanonicalABIError(description: "wasm trap: cannot enter component instance")
            }
        }

        var needsExclusive: Bool { !options.isAsync || options.callback != nil }
        var mayBlock: Bool { type.isAsync || state == .resolved }

        /// Waits for the instance to let the task in, under backpressure; returns `false` if
        /// the task was cancelled while it waited.
        func enter(_ thread: ComponentThread) throws -> Bool {
            guard type.isAsync else { return true }
            let instance = self.instance
            let needsExclusive = self.needsExclusive
            func hasBackpressure() -> Bool {
                instance.backpressure > 0 || (needsExclusive && instance.isExclusive)
            }
            if hasBackpressure() || instance.waitingToEnter > 0 {
                instance.waitingToEnter += 1
                let result = try thread.suspend(until: { !hasBackpressure() }, cancellable: true)
                instance.waitingToEnter -= 1
                if result == .cancelled {
                    try cancel()
                    return false
                }
            }
            if needsExclusive {
                instance.isExclusive = true
            }
            return true
        }

        func exit() {
            guard type.isAsync else { return }
            if needsExclusive {
                instance.isExclusive = false
            }
        }

        func requestCancellation() throws {
            guard state == .initial else { return }
            for thread in threads where thread.isCancellable && !(thread.inEventLoop && instance.isExclusive) {
                state = .cancelDelivered
                try thread.resume(.cancelled)
                return
            }
            state = .pendingCancel
        }

        func deliverPendingCancel(cancellable: Bool) -> Bool {
            if cancellable, state == .pendingCancel {
                state = .cancelDelivered
                return true
            }
            return false
        }

        func suspend(_ thread: ComponentThread, cancellable: Bool) throws -> SuspendResult {
            if deliverPendingCancel(cancellable: cancellable) { return .cancelled }
            return try thread.suspend(cancellable: cancellable)
        }

        func suspend(
            until ready: @escaping () -> Bool, _ thread: ComponentThread, cancellable: Bool, always: Bool = false
        ) throws -> SuspendResult {
            if deliverPendingCancel(cancellable: cancellable) { return .cancelled }
            return try thread.suspend(until: ready, cancellable: cancellable, always: always)
        }

        func switchTo(_ thread: ComponentThread, cancellable: Bool, other: ComponentThread) throws -> SuspendResult {
            if deliverPendingCancel(cancellable: cancellable) { return .cancelled }
            return try thread.switchTo(other, cancellable: cancellable)
        }

        func yieldTo(_ thread: ComponentThread, cancellable: Bool, other: ComponentThread) throws -> SuspendResult {
            if deliverPendingCancel(cancellable: cancellable) { return .cancelled }
            return try thread.yieldTo(other, cancellable: cancellable)
        }

        /// Waits until `ready` holds and an event is pending in `set`, and delivers the event.
        func wait(
            until ready: @escaping () -> Bool, _ thread: ComponentThread, set: WaitableSet, cancellable: Bool
        ) throws -> ComponentEvent {
            set.waiterCount += 1
            defer { set.waiterCount -= 1 }
            switch try suspend(until: { ready() && set.hasPendingEvent }, thread, cancellable: cancellable) {
            case .cancelled: return .cancelled
            case .notCancelled: return try set.takePendingEvent()
            }
        }

        func yield(until ready: @escaping () -> Bool, _ thread: ComponentThread, cancellable: Bool) throws -> ComponentEvent {
            switch try suspend(until: ready, thread, cancellable: cancellable, always: true) {
            case .cancelled: return .cancelled
            case .notCancelled: return .none
            }
        }

        /// Delivers the task's results: the reference's `return_`.
        func returnResults(_ result: [ComponentValue]) throws {
            guard state != .resolved else {
                throw CanonicalABIError(description: "wasm trap: task.return called more than once")
            }
            guard scope.borrowCount == 0 else {
                throw CanonicalABIError(description: "borrow handles still remain at the end of the call")
            }
            try onResolve(result)
            state = .resolved
        }

        func cancel() throws {
            guard state == .cancelDelivered else {
                throw CanonicalABIError(description: "wasm trap: task.cancel called without a cancellation to acknowledge")
            }
            guard scope.borrowCount == 0 else {
                throw CanonicalABIError(description: "borrow handles still remain at the end of the call")
            }
            try onResolve(nil)
            state = .resolved
        }
    }

    // MARK: - Waitables

    /// Something a waitable set waits on: the reference's `Waitable`.
    class Waitable {
        private var pendingEvent: (() throws -> ComponentEvent)?
        private(set) var set: WaitableSet?

        func setPendingEvent(_ event: @escaping () throws -> ComponentEvent) {
            pendingEvent = event
        }

        var hasPendingEvent: Bool { pendingEvent != nil }

        func takePendingEvent() throws -> ComponentEvent {
            let event = pendingEvent!
            pendingEvent = nil
            return try event()
        }

        func join(_ set: WaitableSet?) {
            if let current = self.set {
                current.elements.removeAll { $0 === self }
            }
            self.set = set
            set?.elements.append(self)
        }

        func dropWaitable() {
            join(nil)
        }
    }

    /// The reference's `WaitableSet`.
    final class WaitableSet {
        var elements: [Waitable] = []
        var waiterCount = 0

        var hasPendingEvent: Bool { elements.contains { $0.hasPendingEvent } }

        /// The event of the first element with one, in the order they joined.
        func takePendingEvent() throws -> ComponentEvent {
            guard let element = elements.first(where: { $0.hasPendingEvent }) else {
                return .none
            }
            return try element.takePendingEvent()
        }

        func drop() throws {
            guard waiterCount == 0 else {
                throw CanonicalABIError(description: "cannot drop waitable set with waiters")
            }
            guard elements.isEmpty else {
                throw CanonicalABIError(description: "cannot drop waitable set with members")
            }
        }
    }

    /// A call a guest made with an async `canon lower`: the reference's `Subtask`.
    final class Subtask: Waitable {
        enum State: UInt32 {
            case starting = 0
            case started = 1
            case returned = 2
            case cancelledBeforeStarted = 3
            case cancelledBeforeReturned = 4
        }

        var state = State.starting
        var callee: (any ComponentCall)?
        /// The handles lent to the call, or `nil` once its resolution was delivered.
        var lenders: [ResourceHandle]? = []
        var cancellationRequested = false
        /// Called as the call starts and resolves, once the subtask is in its caller's table.
        var onProgress: () -> Void = {}

        var isResolved: Bool {
            switch state {
            case .starting, .started: return false
            case .returned, .cancelledBeforeStarted, .cancelledBeforeReturned: return true
            }
        }

        func deliverResolve() {
            for lender in lenders ?? [] {
                lender.lendCount -= 1
            }
            lenders = nil
        }

        var resolveDelivered: Bool { lenders == nil }

        func drop() throws {
            guard resolveDelivered else {
                throw CanonicalABIError(description: "cannot drop a subtask which has not yet resolved")
            }
            dropWaitable()
        }
    }

    // MARK: - Buffers

    /// Elements in guest memory that a stream or future copies: the reference's
    /// `BufferGuestImpl`.
    final class GuestBuffer {
        static let maxLength = (1 << 28) - 1

        let elementType: ComponentDefValType?
        let types: CanonicalABITypes
        let options: CanonOptions
        let store: Store
        let instance: ComponentInstanceState
        private(set) var pointer: Int
        private(set) var progress = 0
        let length: Int

        init(
            elementType: ComponentDefValType?, types: CanonicalABITypes, options: CanonOptions, store: Store,
            instance: ComponentInstanceState, pointer: Int, length: Int
        ) throws {
            guard length <= Self.maxLength else {
                throw CanonicalABIError(description: "buffer of \(length) elements is too long")
            }
            self.elementType = elementType
            self.types = types
            self.options = options
            self.store = store
            self.instance = instance
            self.pointer = pointer
            self.length = length
            if let elementType, length > 0 {
                let context = CanonicalABIContext(types: types, options: options, store: store, instance: instance)
                let size = try types.size(elementType)
                let (byteCount, overflow) = length.multipliedReportingOverflow(by: size)
                guard !overflow else { throw CanonicalABIError(description: "buffer of \(length) elements overflows") }
                try context.checkRange(pointer, count: byteCount, alignment: try types.alignment(elementType))
            }
        }

        var remaining: Int { length - progress }
        var isZeroLength: Bool { length == 0 }

        func read(_ count: Int) throws -> [ComponentValue] {
            precondition(count <= remaining)
            let values: [ComponentValue]
            if let elementType {
                var context = CanonicalABIContext(types: types, options: options, store: store, instance: instance)
                values = try context.loadList(begin: pointer, length: count, element: elementType)
                pointer += count * (try types.size(elementType))
            } else {
                values = Array(repeating: .tuple([]), count: count)
            }
            progress += count
            return values
        }

        func write(_ values: [ComponentValue]) throws {
            precondition(values.count <= remaining)
            if let elementType {
                var context = CanonicalABIContext(types: types, options: options, store: store, instance: instance)
                let size = try types.size(elementType)
                for (i, value) in values.enumerated() {
                    try context.store(value, as: elementType, at: pointer + i * size)
                }
                pointer += values.count * size
            }
            progress += values.count
        }

        /// Whether the elements are numbers, or nothing, which a component may copy within
        /// itself.
        var hasNumberOrNoElements: Bool {
            guard let elementType else { return true }
            guard case .inlined(.primitive(let primitive)) = (try? types.despecialize(elementType)) ?? elementType else {
                return false
            }
            switch primitive {
            case .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .float32, .float64: return true
            default: return false
            }
        }
    }

    // MARK: - Streams and futures

    enum CopyResult: UInt32 {
        case completed = 0
        case dropped = 1
        case cancelled = 2
    }

    /// The state the two ends of a stream share: the reference's `SharedStreamImpl`.
    final class SharedStream {
        private(set) var isDropped = false
        private var pendingInstance: ComponentInstanceState?
        private var pendingBuffer: GuestBuffer?
        private var pendingOnCopy: ((@escaping () -> Void) -> Void)?
        private var pendingOnCopyDone: ((CopyResult) -> Void)?

        private func setPending(
            _ instance: ComponentInstanceState?, _ buffer: GuestBuffer?,
            _ onCopy: ((@escaping () -> Void) -> Void)?, _ onCopyDone: ((CopyResult) -> Void)?
        ) {
            pendingInstance = instance
            pendingBuffer = buffer
            pendingOnCopy = onCopy
            pendingOnCopyDone = onCopyDone
        }

        private func resetPending() { setPending(nil, nil, nil, nil) }

        private func resetAndNotifyPending(_ result: CopyResult) {
            let onCopyDone = pendingOnCopyDone
            resetPending()
            onCopyDone?(result)
        }

        func cancel() {
            resetAndNotifyPending(.cancelled)
        }

        func drop() {
            guard !isDropped else { return }
            isDropped = true
            if pendingBuffer != nil {
                resetAndNotifyPending(.dropped)
            }
        }

        private func checkNotIntraComponent(_ instance: ComponentInstanceState, _ buffer: GuestBuffer) throws {
            guard instance !== pendingInstance || buffer.hasNumberOrNoElements else {
                throw CanonicalABIError(description: "cannot read from and write to intra-component stream")
            }
        }

        func read(
            _ instance: ComponentInstanceState, _ destination: GuestBuffer,
            onCopy: @escaping (@escaping () -> Void) -> Void, onCopyDone: @escaping (CopyResult) -> Void
        ) throws {
            if isDropped {
                onCopyDone(.dropped)
            } else if let source = pendingBuffer {
                try checkNotIntraComponent(instance, destination)
                if source.remaining > 0 {
                    if destination.remaining > 0 {
                        let count = min(destination.remaining, source.remaining)
                        try destination.write(try source.read(count))
                        pendingOnCopy?({ [weak self] in self?.resetPending() })
                    }
                    onCopyDone(.completed)
                } else {
                    resetAndNotifyPending(.completed)
                    setPending(instance, destination, onCopy, onCopyDone)
                }
            } else {
                setPending(instance, destination, onCopy, onCopyDone)
            }
        }

        func write(
            _ instance: ComponentInstanceState, _ source: GuestBuffer,
            onCopy: @escaping (@escaping () -> Void) -> Void, onCopyDone: @escaping (CopyResult) -> Void
        ) throws {
            if isDropped {
                onCopyDone(.dropped)
            } else if let destination = pendingBuffer {
                try checkNotIntraComponent(instance, source)
                if destination.remaining > 0 {
                    if source.remaining > 0 {
                        let count = min(source.remaining, destination.remaining)
                        try destination.write(try source.read(count))
                        pendingOnCopy?({ [weak self] in self?.resetPending() })
                    }
                    onCopyDone(.completed)
                } else if source.isZeroLength, destination.isZeroLength {
                    onCopyDone(.completed)
                } else {
                    resetAndNotifyPending(.completed)
                    setPending(instance, source, onCopy, onCopyDone)
                }
            } else {
                setPending(instance, source, onCopy, onCopyDone)
            }
        }
    }

    /// The state the two ends of a future share: the reference's `SharedFutureImpl`.
    final class SharedFuture {
        private(set) var isDropped = false
        private var pendingInstance: ComponentInstanceState?
        private var pendingBuffer: GuestBuffer?
        private var pendingOnCopyDone: ((CopyResult) -> Void)?
        /// Whether the pending buffer is a reader's.
        private var pendingIsReader = false

        private func setPending(_ instance: ComponentInstanceState?, _ buffer: GuestBuffer?, _ onCopyDone: ((CopyResult) -> Void)?) {
            pendingInstance = instance
            pendingBuffer = buffer
            pendingOnCopyDone = onCopyDone
        }

        private func resetAndNotifyPending(_ result: CopyResult) {
            let onCopyDone = pendingOnCopyDone
            setPending(nil, nil, nil)
            onCopyDone?(result)
        }

        func cancel() {
            resetAndNotifyPending(.cancelled)
        }

        func drop() {
            guard !isDropped else { return }
            isDropped = true
            // Only a writer can be waiting when the reader drops: the writer's end is the last to
            // go, and only after it wrote.
            if pendingBuffer != nil, pendingIsReader == false {
                resetAndNotifyPending(.dropped)
            }
        }

        private func checkNotIntraComponent(_ instance: ComponentInstanceState, _ buffer: GuestBuffer) throws {
            guard instance !== pendingInstance || buffer.hasNumberOrNoElements else {
                throw CanonicalABIError(description: "cannot read from and write to intra-component future")
            }
        }

        func read(_ instance: ComponentInstanceState, _ destination: GuestBuffer, onCopyDone: @escaping (CopyResult) -> Void) throws {
            if let source = pendingBuffer {
                try checkNotIntraComponent(instance, destination)
                try destination.write(try source.read(1))
                resetAndNotifyPending(.completed)
                onCopyDone(.completed)
            } else {
                pendingIsReader = true
                setPending(instance, destination, onCopyDone)
            }
        }

        func write(_ instance: ComponentInstanceState, _ source: GuestBuffer, onCopyDone: @escaping (CopyResult) -> Void) throws {
            if isDropped {
                onCopyDone(.dropped)
            } else if let destination = pendingBuffer {
                try checkNotIntraComponent(instance, source)
                try destination.write(try source.read(1))
                resetAndNotifyPending(.completed)
                onCopyDone(.completed)
            } else {
                pendingIsReader = false
                setPending(instance, source, onCopyDone)
            }
        }
    }

    enum CopyState {
        case idle
        case syncCopying
        case asyncCopying
        case cancellingCopy
        case done
    }

    /// One end of a stream or future, in a component instance's table: the reference's
    /// `CopyEnd` and its subclasses.
    final class CopyEnd: Waitable {
        enum Kind {
            case readableStream
            case writableStream
            case readableFuture
            case writableFuture

            var isStream: Bool { self == .readableStream || self == .writableStream }
            var isReadable: Bool { self == .readableStream || self == .readableFuture }
        }

        let kind: Kind
        /// A `SharedStream` or `SharedFuture`.
        let shared: AnyObject
        var state = CopyState.idle

        init(_ kind: Kind, shared: AnyObject) {
            self.kind = kind
            self.shared = shared
        }

        var isCopying: Bool {
            switch state {
            case .idle, .done: return false
            case .syncCopying, .asyncCopying, .cancellingCopy: return true
            }
        }

        var stream: SharedStream { shared as! SharedStream }
        var future: SharedFuture { shared as! SharedFuture }

        func cancelShared() {
            if kind.isStream { stream.cancel() } else { future.cancel() }
        }

        /// Why the end cannot copy any more, after it was told the other end dropped, or, for a
        /// future, that its value moved.
        var doneMessage: String {
            switch kind {
            case .readableStream: return "cannot read from stream after being notified that the writable end dropped"
            case .writableStream: return "cannot write to stream after being notified that the readable end dropped"
            case .readableFuture: return "cannot read from future after previous read succeeded"
            case .writableFuture: return "cannot write to future after previous write succeeded or readable end dropped"
            }
        }

        /// Removes the end from its table, as dropping it does.
        func drop() throws {
            guard !isCopying else {
                throw CanonicalABIError(description: kind.isReadable ? "cannot remove busy stream" : "cannot drop busy stream")
            }
            if kind == .writableFuture, state != .done {
                throw CanonicalABIError(description: "cannot drop future write end without first writing a value")
            }
            if kind.isStream { stream.drop() } else { future.drop() }
            dropWaitable()
        }
    }

    // MARK: - Calls

    /// What a call reads its arguments from and writes its results to, as `canon lower` gives
    /// them: a host passes values, a guest core values it lifts when the call starts.
    struct ComponentCallbacks {
        /// The arguments, when the callee starts.
        let onStart: () throws -> [ComponentValue]
        /// The results, or `nil` if the call was cancelled.
        let onResolve: ([ComponentValue]?) throws -> Void
    }

    extension ComponentFunction {
        /// Calls the function for `caller`, the reference's `FuncInst`: a host function runs
        /// now, a lifted one as a task, which may still be running when this returns.
        /// Calls the function from the task `caller`, or from the host, `fromHost`, inside
        /// `caller` if a host function a guest called makes the call.
        func call(caller: ComponentTask?, fromHost: Bool = false, _ callbacks: ComponentCallbacks) throws -> any ComponentCall {
            switch handle.implementation {
            case .host(let implementation):
                let results = try implementation(try callbacks.onStart())
                try callbacks.onResolve(results)
                return FinishedCall()
            case .lifted(let coreFunction, let options, let instance):
                return try callLifted(
                    caller: caller, fromHost: fromHost, callbacks, coreFunction: Function(handle: coreFunction, store: store),
                    options: options, instance: instance)
            }
        }

        /// The reference's `canon_lift`.
        private func callLifted(
            caller: ComponentTask?, fromHost: Bool, _ callbacks: ComponentCallbacks, coreFunction: Function,
            options: CanonOptions, instance: ComponentInstanceState
        ) throws -> ComponentTask {
            try ComponentTask.trapIfRecursive(caller, into: instance, fromHost: fromHost)
            let type = handle.type
            let types = CanonicalABITypes(space: handle.types)
            let store = self.store
            let task = ComponentTask(
                options: options, instance: instance, type: type, supertask: caller, onResolve: callbacks.onResolve)
            let thread = try ComponentThread(
                task: task, runtime: store.componentAsync, canBlock: type.isAsync || options.isAsync
            ) { thread in
                guard try task.enter(thread) else { return }
                thread.index = try instance.threads.add(.thread(thread))

                var context = CanonicalABIContext(
                    types: types, options: options, store: store, instance: instance, scope: task.scope)
                let arguments = try callbacks.onStart()
                let coreArguments = try instance.withoutLeaving { try context.lowerArguments(arguments, of: type) }

                if !options.isAsync {
                    let coreResults = try coreFunction(coreArguments)
                    let results = try context.liftResults(coreResults, of: type)
                    try task.returnResults(results)
                    if let postReturn = options.postReturn {
                        _ = try instance.withoutLeaving { try Function(handle: postReturn, store: store)(coreResults) }
                    }
                    task.exit()
                    return
                }

                guard let callback = options.callback.map({ Function(handle: $0, store: store) }) else {
                    _ = try coreFunction(coreArguments)
                    task.exit()
                    return
                }

                var (code, setIndex) = try Self.unpackCallbackResult(try coreFunction(coreArguments))
                while code != 0 {
                    thread.inEventLoop = true
                    instance.isExclusive = false
                    let event: ComponentEvent
                    switch code {
                    case 1:  // YIELD
                        if task.mayBlock {
                            event = try task.yield(until: { !instance.isExclusive }, thread, cancellable: true)
                        } else {
                            event = .none
                        }
                    default:  // WAIT
                        guard task.mayBlock else { throw cannotBlock() }
                        let set = try instance.waitableSet(setIndex)
                        event = try task.wait(until: { !instance.isExclusive }, thread, set: set, cancellable: true)
                    }
                    thread.inEventLoop = false
                    instance.isExclusive = true
                    (code, setIndex) = try Self.unpackCallbackResult(
                        try callback([.i32(event.code.rawValue), .i32(event.p1), .i32(event.p2)]))
                }
                task.exit()
            }
            try thread.resume()
            return task
        }

        /// A callback's result: its code, and the waitable set to wait on.
        static func unpackCallbackResult(_ results: [Value]) throws -> (code: UInt32, set: UInt32) {
            guard results.count == 1, case .i32(let packed) = results[0] else {
                throw CanonicalABIError(description: "a callback returns one i32")
            }
            let code = packed & 0xf
            guard code <= 2 else {
                throw CanonicalABIError(description: "unsupported callback code: \(code)")
            }
            return (code, packed >> 4)
        }

        /// Calls the function as a host does, or a host function called by a guest: it runs, and
        /// the event loop with it, until it returns.
        func invokeAsHost(_ arguments: [ComponentValue]) throws -> [ComponentValue] {
            let runtime = store.componentAsync
            let current = runtime.current
            var results: [ComponentValue]?
            var resolved = false
            let call = try self.call(
                caller: current?.task, fromHost: true,
                ComponentCallbacks(
                    onStart: { arguments },
                    onResolve: { values in
                        results = values
                        resolved = true
                    }))
            _ = call
            if !resolved {
                if let current {
                    // A host function a guest called waits as a `canon lower` of it would.
                    _ = try current.suspend(until: { resolved })
                } else {
                    try runtime.run(until: { resolved })
                }
            }
            guard let results else {
                throw CanonicalABIError(description: "the call was cancelled")
            }
            return results
        }
    }

    // MARK: - Instance state

    extension ComponentInstanceState {
        func waitableSet(_ index: UInt32) throws -> WaitableSet {
            guard case .waitableSet(let set) = try table.get(index) else {
                throw CanonicalABIError(description: "handle index \(index) is not a waitable set")
            }
            return set
        }

        func waitable(_ index: UInt32) throws -> Waitable {
            switch try table.get(index) {
            case .subtask(let subtask): return subtask
            case .copyEnd(let end): return end
            default: throw CanonicalABIError(description: "handle index \(index) is not a waitable")
            }
        }

        func subtask(_ index: UInt32) throws -> Subtask {
            guard case .subtask(let subtask) = try table.get(index) else {
                throw CanonicalABIError(description: "handle index \(index) is not a subtask")
            }
            return subtask
        }

        func copyEnd(_ index: UInt32, _ kind: CopyEnd.Kind) throws -> CopyEnd {
            guard case .copyEnd(let end) = try table.get(index), end.kind == kind else {
                throw CanonicalABIError(description: "handle index \(index) is not a \(kind)")
            }
            return end
        }

        func errorContext(_ index: UInt32) throws -> ComponentErrorContext {
            guard case .errorContext(let errorContext) = try table.get(index) else {
                throw CanonicalABIError(description: "handle index \(index) is not an error context")
            }
            return errorContext
        }

        func thread(_ index: UInt32) throws -> ComponentThread {
            guard case .thread(let thread) = try threads.get(index) else {
                throw CanonicalABIError(description: "handle index \(index) is not a thread")
            }
            return thread
        }
    }

#endif
