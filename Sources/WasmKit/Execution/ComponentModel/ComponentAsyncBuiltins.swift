// The Component Model async built-ins, `canon lower` of async functions, and lifting and lowering
// streams and futures, following `definitions.py`'s `canon_*` functions.

#if ComponentModel
    import ComponentModel
    import WasmParser

    /// `BLOCKED`: a copy or cancellation that has not finished yet.
    let blocked: UInt32 = 0xffff_ffff

    // MARK: - Streams and futures as values

    extension CanonicalABIContext {
        /// `lift_async_value`: moves the readable end at `index` out of the table.
        func liftAsyncValue(_ type: ComponentDefValType, _ index: UInt32) throws -> ComponentValue {
            let isStream: Bool
            if case .stream = type { isStream = true } else { isStream = false }
            let state = try handleTable
            let end = try state.copyEnd(index, isStream ? .readableStream : .readableFuture)
            guard end.state == .idle else {
                if end.state == .done {
                    throw CanonicalABIError(
                        description: isStream
                            ? "cannot lift stream after being notified that the writable end dropped"
                            : "cannot lift future after previous read succeeded")
                }
                throw CanonicalABIError(description: isStream ? "cannot remove busy stream" : "cannot remove busy future")
            }
            _ = try state.table.remove(index)
            end.dropWaitable()
            let readable = ComponentReadableEnd(shared: end.shared)
            return isStream ? .stream(readable) : .future(readable)
        }

        /// `lower_stream` and `lower_future`: a new readable end in the table.
        func lowerAsyncValue(_ value: ComponentValue, as type: ComponentDefValType) throws -> UInt32 {
            switch (type, value) {
            case (.stream, .stream(let readable)) where readable.shared is SharedStream:
                return try handleTable.table.add(.copyEnd(CopyEnd(.readableStream, shared: readable.shared)))
            case (.future, .future(let readable)) where readable.shared is SharedFuture:
                return try handleTable.table.add(.copyEnd(CopyEnd(.readableFuture, shared: readable.shared)))
            default:
                throw Self.mismatch(value, type)
            }
        }
    }

    // MARK: - Error contexts as values

    extension CanonicalABIContext {
        /// `lift_error_context`: the error context at `index`, which stays in the table.
        func liftErrorContext(_ index: UInt32) throws -> ComponentValue {
            .errorContext(try handleTable.errorContext(index))
        }

        /// `lower_error_context`: a new handle to `errorContext` in the table.
        func lowerErrorContext(_ errorContext: ComponentErrorContext) throws -> UInt32 {
            try handleTable.table.add(.errorContext(errorContext))
        }
    }

    // MARK: - `canon lower`

    /// The core values a lowered function was called with, read in order as its arguments lift
    /// and its results lower: the reference's `CoreValueIter`.
    final class CoreValueIterator {
        var values: CanonicalABIContext.FlatValues

        init(_ values: [Value]) {
            self.values = CanonicalABIContext.FlatValues(values: values)
        }

        func nextPointer() throws -> UInt32 {
            guard case .i32(let pointer) = try values.next(.i32) else { preconditionFailure("coerced to i32") }
            return pointer
        }
    }

    extension ComponentLoader {
        /// The reference's `canon_lower`: the core function a guest calls `callee` through,
        /// lifting its arguments from the caller's memory as the callee starts, and lowering the
        /// results into it as it returns.
        static func lowerCall(
            _ callee: ComponentFunction, coreArguments: [Value], options: CanonOptions,
            types: CanonicalABITypes, store: Store, instance: ComponentInstanceState, callsComponent: Bool
        ) throws -> [Value] {
            try instance.checkMayLeave()
            let runtime = store.componentAsync
            let thread = runtime.current
            let task = thread?.task
            let type = callee.type
            if !(task?.mayBlock ?? false), type.isAsync, !options.isAsync {
                throw cannotBlock()
            }

            let subtask = Subtask()
            let arguments = CoreValueIterator(coreArguments)
            let maxFlatParameters = options.isAsync ? MAX_FLAT_ASYNC_PARAMS : MAX_FLAT_PARAMS
            let maxFlatResults = options.isAsync ? 0 : MAX_FLAT_RESULTS
            var flatResults: [Value] = []

            let callbacks = ComponentCallbacks(
                onStart: {
                    subtask.onProgress()
                    subtask.state = .started
                    var context = CanonicalABIContext(types: types, options: options, store: store, instance: instance)
                    context.callsComponent = callsComponent
                    let values = try context.liftValues(
                        &arguments.values, types: type.params.map(\.type), maxFlat: maxFlatParameters)
                    // The handles borrows were lifted from stay lent until the call resolves.
                    for lender in context.lenders {
                        subtask.lenders?.append(lender)
                    }
                    context.lenders = []
                    return values
                },
                onResolve: { results in
                    subtask.onProgress()
                    guard let results else {
                        subtask.state = subtask.state == .starting ? .cancelledBeforeStarted : .cancelledBeforeReturned
                        return
                    }
                    subtask.state = .returned
                    var context = CanonicalABIContext(types: types, options: options, store: store, instance: instance)
                    context.callsComponent = callsComponent
                    let resultTypes = type.result.map { [$0] } ?? []
                    guard results.count == resultTypes.count else {
                        throw CanonicalABIError(description: "expected \(resultTypes.count) results, got \(results.count)")
                    }
                    flatResults = try instance.withoutLeaving {
                        try context.lowerValues(
                            results, types: resultTypes, maxFlat: maxFlatResults, outPointer: { try arguments.nextPointer() })
                    }
                })

            subtask.callee = try callee.call(caller: task, callbacks)

            if !options.isAsync {
                if !subtask.isResolved {
                    guard let thread else { throw cannotBlock() }
                    _ = try thread.suspend(until: { subtask.isResolved })
                }
                subtask.deliverResolve()
                return flatResults
            }
            if subtask.isResolved {
                subtask.deliverResolve()
                return [.i32(Subtask.State.returned.rawValue)]
            }
            let index = try instance.table.add(.subtask(subtask))
            subtask.onProgress = { [unowned subtask] in
                subtask.setPendingEvent { [unowned subtask] in
                    if subtask.isResolved {
                        subtask.deliverResolve()
                    }
                    return ComponentEvent(code: .subtask, p1: index, p2: subtask.state.rawValue)
                }
            }
            return [.i32(subtask.state.rawValue | index << 4)]
        }

        // MARK: - Built-ins

        /// A Component Model async built-in: a core function acting on this instance's table and
        /// the running task.
        func processBuiltin(_ builtin: ParsedBuiltin, context: inout InstantiationContext) throws -> InternalFunction {
            let state = context.state
            let store = self.store
            let runtime = store.componentAsync
            let options = try resolveCanonOptions(builtin.options, context: &context)
            let types = CanonicalABITypes(space: context.types)

            /// The running thread, which every built-in acts for.
            func current() throws -> ComponentThread {
                guard let thread = runtime.current else {
                    throw CanonicalABIError(description: "a Component Model async built-in was called outside of a task")
                }
                return thread
            }
            func u32(_ arguments: [Value], _ index: Int) -> UInt32 {
                guard case .i32(let value) = arguments[index] else { preconditionFailure("typed as an i32") }
                return value
            }
            func function(
                _ parameters: [ValueType], _ results: [ValueType], _ body: @escaping ([Value]) throws -> [Value]
            ) -> InternalFunction {
                Function(store: store, parameters: parameters, results: results) { _, arguments in
                    try body(arguments)
                }.handle
            }
            /// The element type of the stream or future type at `index`.
            func elementType(_ index: UInt32, stream: Bool) throws -> ComponentDefValType? {
                let type = try types.despecialize(.inlined(.index(ComponentTypeIndex(rawValue: Int(index)))))
                switch (type, stream) {
                case (.stream(let element, _), true): return try element.map(types.resolve)
                case (.future(let element), false): return try element.map(types.resolve)
                default:
                    throw ComponentLoaderError.instantiationFailed("type \(index) is not a \(stream ? "stream" : "future") type")
                }
            }
            /// Stores an event's payloads at `pointer` in `options`' memory and returns its code:
            /// the reference's `unpack_event`.
            func unpack(_ event: ComponentEvent, at pointer: UInt32) throws -> [Value] {
                let context = CanonicalABIContext(types: types, options: options, store: store, instance: state)
                try context.checkRange(Int(pointer), count: 8, alignment: 4)
                try context.storeInt(event.p1, at: Int(pointer))
                try context.storeInt(event.p2, at: Int(pointer) + 4)
                return [.i32(event.code.rawValue)]
            }

            switch builtin.definition {
            case .backpressureSet:
                return function([.i32], []) { arguments in
                    state.backpressure = u32(arguments, 0) != 0 ? 1 : 0
                    return []
                }
            case .backpressureInc:
                return function([], []) { _ in
                    guard state.backpressure < (1 << 16) - 1 else {
                        throw CanonicalABIError(description: "backpressure counter overflow")
                    }
                    state.backpressure += 1
                    return []
                }
            case .backpressureDec:
                return function([], []) { _ in
                    guard state.backpressure > 0 else {
                        throw CanonicalABIError(description: "backpressure counter underflow")
                    }
                    state.backpressure -= 1
                    return []
                }

            case .taskReturn(let result, _):
                let resultTypes = result.map { [$0] } ?? []
                var parameters = try resultTypes.flatMap(types.flatten)
                if parameters.count > MAX_FLAT_PARAMS { parameters = [.i32] }
                return function(parameters, []) { arguments in
                    let task = try current().task
                    try state.checkMayLeave()
                    guard task.options.isAsync else {
                        throw CanonicalABIError(description: "wasm trap: task.return called by a synchronously lifted function")
                    }
                    // A `task.return` without a result lifts nothing, so its options do not
                    // matter, as in wasmtime (the reference compares them anyway).
                    guard
                        resultTypes.isEmpty
                            || (task.options.memory == options.memory && task.options.stringEncoding == options.stringEncoding)
                    else {
                        throw CanonicalABIError(description: "wasm trap: task.return's options differ from the lift's")
                    }
                    var context = CanonicalABIContext(
                        types: types, options: options, store: store, instance: state, scope: task.scope)
                    var values = CanonicalABIContext.FlatValues(values: arguments)
                    let results = try context.liftValues(&values, types: resultTypes, maxFlat: MAX_FLAT_PARAMS)
                    try task.returnResults(results)
                    return []
                }
            case .taskCancel:
                return function([], []) { _ in
                    let task = try current().task
                    try state.checkMayLeave()
                    guard task.options.isAsync else {
                        throw CanonicalABIError(description: "wasm trap: task.cancel called by a synchronously lifted function")
                    }
                    try task.cancel()
                    return []
                }

            case .contextGet(let index):
                guard index < 2 else { throw ComponentLoaderError.instantiationFailed("context.get of slot \(index)") }
                return function([], [.i32]) { _ in [.i32(try current().context[Int(index)])] }
            case .contextSet(let index):
                guard index < 2 else { throw ComponentLoaderError.instantiationFailed("context.set of slot \(index)") }
                return function([.i32], []) { arguments in
                    try current().context[Int(index)] = u32(arguments, 0)
                    return []
                }

            case .waitableSetNew:
                return function([], [.i32]) { _ in
                    try state.checkMayLeave()
                    return [.i32(try state.table.add(.waitableSet(WaitableSet())))]
                }
            case .waitableSetWait(let cancellable, _):
                return function([.i32, .i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock else { throw cannotBlock() }
                    let set = try state.waitableSet(u32(arguments, 0))
                    let event = try thread.task.wait(until: { true }, thread, set: set, cancellable: cancellable)
                    return try unpack(event, at: u32(arguments, 1))
                }
            case .waitableSetPoll(let cancellable, _):
                return function([.i32, .i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    let set = try state.waitableSet(u32(arguments, 0))
                    let event: ComponentEvent
                    if thread.task.deliverPendingCancel(cancellable: cancellable) {
                        event = .cancelled
                    } else if !set.hasPendingEvent {
                        event = .none
                    } else {
                        event = try set.takePendingEvent()
                    }
                    return try unpack(event, at: u32(arguments, 1))
                }
            case .waitableSetDrop:
                return function([.i32], []) { arguments in
                    try state.checkMayLeave()
                    let index = u32(arguments, 0)
                    let set = try state.waitableSet(index)
                    try set.drop()
                    _ = try state.table.remove(index)
                    return []
                }
            case .waitableJoin:
                return function([.i32, .i32], []) { arguments in
                    try state.checkMayLeave()
                    let waitable = try state.waitable(u32(arguments, 0))
                    let setIndex = u32(arguments, 1)
                    waitable.join(setIndex == 0 ? nil : try state.waitableSet(setIndex))
                    return []
                }

            case .subtaskCancel(let isAsync):
                return function([.i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock || isAsync else { throw cannotBlock() }
                    let index = u32(arguments, 0)
                    let subtask = try state.subtask(index)
                    guard !subtask.resolveDelivered else {
                        throw CanonicalABIError(description: "wasm trap: subtask.cancel of a subtask that already resolved")
                    }
                    guard !subtask.cancellationRequested else {
                        throw CanonicalABIError(description: "wasm trap: subtask.cancel of a subtask already being cancelled")
                    }
                    if !subtask.isResolved {
                        subtask.cancellationRequested = true
                        try subtask.callee?.requestCancellation()
                        if !subtask.isResolved {
                            if isAsync { return [.i32(blocked)] }
                            _ = try thread.suspend(until: { subtask.isResolved })
                        }
                    }
                    _ = try subtask.takePendingEvent()
                    return [.i32(subtask.state.rawValue)]
                }
            case .subtaskDrop:
                return function([.i32], []) { arguments in
                    try state.checkMayLeave()
                    let index = u32(arguments, 0)
                    let subtask = try state.subtask(index)
                    try subtask.drop()
                    _ = try state.table.remove(index)
                    return []
                }

            case .streamNew(let typeIndex), .futureNew(let typeIndex):
                let isStream: Bool
                if case .streamNew = builtin.definition { isStream = true } else { isStream = false }
                _ = try elementType(typeIndex, stream: isStream)
                return function([], [.i64]) { _ in
                    try state.checkMayLeave()
                    let shared: AnyObject = isStream ? SharedStream() : SharedFuture()
                    let readable = try state.table.add(.copyEnd(CopyEnd(isStream ? .readableStream : .readableFuture, shared: shared)))
                    let writable = try state.table.add(.copyEnd(CopyEnd(isStream ? .writableStream : .writableFuture, shared: shared)))
                    return [.i64(UInt64(readable) | UInt64(writable) << 32)]
                }

            case .streamRead(let typeIndex, _), .streamWrite(let typeIndex, _):
                let isRead: Bool
                if case .streamRead = builtin.definition { isRead = true } else { isRead = false }
                let element = try elementType(typeIndex, stream: true)
                return function([.i32, .i32, .i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock || options.isAsync else { throw cannotBlock() }
                    let index = u32(arguments, 0)
                    let end = try state.copyEnd(index, isRead ? .readableStream : .writableStream)
                    try Self.checkIdle(end)
                    let buffer = try GuestBuffer(
                        elementType: element, types: types, options: options, store: store, instance: state,
                        pointer: Int(u32(arguments, 1)), length: Int(u32(arguments, 2)))
                    let code: ComponentEvent.Code = isRead ? .streamRead : .streamWrite
                    func event(_ result: CopyResult, reclaim: () -> Void) -> ComponentEvent {
                        reclaim()
                        end.state = result == .dropped ? .done : .idle
                        return ComponentEvent(code: code, p1: index, p2: result.rawValue | UInt32(buffer.progress) << 4)
                    }
                    // A partial copy that a cancel finds still unreported shows as cancelled,
                    // with what it copied, as wasmtime reports it (the reference reports it as
                    // completed).
                    let onCopy: (@escaping () -> Void) -> Void = { reclaim in
                        end.setPendingEvent {
                            event(end.state == .cancellingCopy ? .cancelled : .completed, reclaim: reclaim)
                        }
                    }
                    let onCopyDone: (CopyResult) -> Void = { result in
                        end.setPendingEvent { event(result, reclaim: {}) }
                    }
                    if isRead {
                        try end.stream.read(state, buffer, onCopy: onCopy, onCopyDone: onCopyDone)
                    } else {
                        try end.stream.write(state, buffer, onCopy: onCopy, onCopyDone: onCopyDone)
                    }
                    return try Self.finishCopy(end, thread: thread, isAsync: options.isAsync)
                }

            case .futureRead(let typeIndex, _), .futureWrite(let typeIndex, _):
                let isRead: Bool
                if case .futureRead = builtin.definition { isRead = true } else { isRead = false }
                let element = try elementType(typeIndex, stream: false)
                return function([.i32, .i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock || options.isAsync else { throw cannotBlock() }
                    let index = u32(arguments, 0)
                    let end = try state.copyEnd(index, isRead ? .readableFuture : .writableFuture)
                    try Self.checkIdle(end)
                    let buffer = try GuestBuffer(
                        elementType: element, types: types, options: options, store: store, instance: state,
                        pointer: Int(u32(arguments, 1)), length: 1)
                    let code: ComponentEvent.Code = isRead ? .futureRead : .futureWrite
                    let onCopyDone: (CopyResult) -> Void = { result in
                        end.setPendingEvent {
                            end.state = result == .dropped || result == .completed ? .done : .idle
                            return ComponentEvent(code: code, p1: index, p2: result.rawValue)
                        }
                    }
                    if isRead {
                        try end.future.read(state, buffer, onCopyDone: onCopyDone)
                    } else {
                        try end.future.write(state, buffer, onCopyDone: onCopyDone)
                    }
                    return try Self.finishCopy(end, thread: thread, isAsync: options.isAsync)
                }

            case .streamCancelRead(let typeIndex, let isAsync), .streamCancelWrite(let typeIndex, let isAsync),
                .futureCancelRead(let typeIndex, let isAsync), .futureCancelWrite(let typeIndex, let isAsync):
                let kind: CopyEnd.Kind
                switch builtin.definition {
                case .streamCancelRead: kind = .readableStream
                case .streamCancelWrite: kind = .writableStream
                case .futureCancelRead: kind = .readableFuture
                default: kind = .writableFuture
                }
                _ = try elementType(typeIndex, stream: kind.isStream)
                return function([.i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock || isAsync else { throw cannotBlock() }
                    let end = try state.copyEnd(u32(arguments, 0), kind)
                    guard end.state == .asyncCopying else {
                        throw CanonicalABIError(description: "wasm trap: cancel of a copy that is not in progress")
                    }
                    end.state = .cancellingCopy
                    if !end.hasPendingEvent {
                        end.cancelShared()
                        if !end.hasPendingEvent {
                            if isAsync { return [.i32(blocked)] }
                            _ = try thread.suspend(until: { end.hasPendingEvent })
                        }
                    }
                    return [.i32(try end.takePendingEvent().p2)]
                }

            case .streamDropReadable(let typeIndex), .streamDropWritable(let typeIndex),
                .futureDropReadable(let typeIndex), .futureDropWritable(let typeIndex):
                let kind: CopyEnd.Kind
                switch builtin.definition {
                case .streamDropReadable: kind = .readableStream
                case .streamDropWritable: kind = .writableStream
                case .futureDropReadable: kind = .readableFuture
                default: kind = .writableFuture
                }
                _ = try elementType(typeIndex, stream: kind.isStream)
                return function([.i32], []) { arguments in
                    try state.checkMayLeave()
                    let index = u32(arguments, 0)
                    let end = try state.copyEnd(index, kind)
                    try end.drop()
                    _ = try state.table.remove(index)
                    return []
                }

            case .threadYield(let cancellable):
                return function([], [.i32]) { _ in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock else { return [.i32(SuspendResult.notCancelled.rawValue)] }
                    let event = try thread.task.yield(until: { true }, thread, cancellable: cancellable)
                    return [.i32(event.code == .taskCancelled ? SuspendResult.cancelled.rawValue : SuspendResult.notCancelled.rawValue)]
                }
            case .threadIndex:
                return function([], [.i32]) { _ in
                    guard let index = try current().index else {
                        throw CanonicalABIError(description: "the thread has no index")
                    }
                    return [.i32(index)]
                }
            case .threadNewIndirect(_, _):
                guard let tableReference = builtin.table, context.coreInstances.indices.contains(tableReference.coreInstanceIndex),
                    let table = Instance(handle: context.coreInstances[tableReference.coreInstanceIndex], store: store)
                        .exports[table: tableReference.tableName]
                else {
                    throw ComponentLoaderError.instantiationFailed("thread.new-indirect needs a core table")
                }
                return function([.i32, .i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    let functionIndex = Int(u32(arguments, 0))
                    guard functionIndex < table.handle.withValue({ $0.elements.count }),
                        case .function(let address?) = table[functionIndex]
                    else {
                        throw CanonicalABIError(description: "wasm trap: thread.new-indirect of a null function")
                    }
                    let reference = Function(handle: InternalFunction(bitPattern: address), store: store)
                    guard reference.type == FunctionType(parameters: [.i32], results: []) else {
                        throw CanonicalABIError(description: "wasm trap: thread.new-indirect of a function of the wrong type")
                    }
                    let argument = u32(arguments, 1)
                    let newThread = try ComponentThread(task: thread.task, runtime: runtime, canBlock: true) { _ in
                        _ = try reference([.i32(argument)])
                    }
                    let index = try state.threads.add(.thread(newThread))
                    newThread.index = index
                    return [.i32(index)]
                }
            case .threadSwitchTo(let cancellable):
                return function([.i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    let other = try state.thread(u32(arguments, 0))
                    guard other.isSuspended else {
                        throw CanonicalABIError(description: "wasm trap: thread.switch-to a thread that is not suspended")
                    }
                    return [.i32(try thread.task.switchTo(thread, cancellable: cancellable, other: other).rawValue)]
                }
            case .threadSuspend(let cancellable):
                return function([], [.i32]) { _ in
                    let thread = try current()
                    try state.checkMayLeave()
                    guard thread.task.mayBlock else { throw cannotBlock() }
                    return [.i32(try thread.task.suspend(thread, cancellable: cancellable).rawValue)]
                }
            case .threadResumeLater:
                return function([.i32], []) { arguments in
                    try state.checkMayLeave()
                    let other = try state.thread(u32(arguments, 0))
                    guard other.isSuspended else {
                        throw CanonicalABIError(description: "wasm trap: thread.resume-later of a thread that is not suspended")
                    }
                    other.resumeLater()
                    return []
                }
            case .threadYieldTo(let cancellable):
                return function([.i32], [.i32]) { arguments in
                    let thread = try current()
                    try state.checkMayLeave()
                    let other = try state.thread(u32(arguments, 0))
                    guard other.isSuspended else {
                        throw CanonicalABIError(description: "wasm trap: thread.yield-to a thread that is not suspended")
                    }
                    return [.i32(try thread.task.yieldTo(thread, cancellable: cancellable, other: other).rawValue)]
                }

            case .errorContextNew:
                return function([.i32, .i32], [.i32]) { arguments in
                    try state.checkMayLeave()
                    // The reference may keep the message or not; this keeps it.
                    let context = CanonicalABIContext(types: types, options: options, store: store, instance: state)
                    let message = try context.loadString(begin: Int(u32(arguments, 0)), taggedCodeUnits: u32(arguments, 1))
                    return [.i32(try state.table.add(.errorContext(ComponentErrorContext(debugMessage: message))))]
                }
            case .errorContextDebugMessage:
                return function([.i32, .i32], []) { arguments in
                    try state.checkMayLeave()
                    let errorContext = try state.errorContext(u32(arguments, 0))
                    var context = CanonicalABIContext(types: types, options: options, store: store, instance: state)
                    try context.store(
                        .string(errorContext.debugMessage), as: .inlined(.primitive(.string)), at: Int(u32(arguments, 1)))
                    return []
                }
            case .errorContextDrop:
                return function([.i32], []) { arguments in
                    try state.checkMayLeave()
                    let index = u32(arguments, 0)
                    _ = try state.errorContext(index)
                    _ = try state.table.remove(index)
                    return []
                }

            case .lift, .lower, .resourceNew, .resourceDrop, .resourceRep:
                throw ComponentLoaderError.instantiationFailed("\(builtin.definition) is not an async built-in")
            }
        }

        /// Traps unless `end` can start a copy.
        static func checkIdle(_ end: CopyEnd) throws {
            switch end.state {
            case .idle: return
            case .done: throw CanonicalABIError(description: end.doneMessage)
            case .syncCopying, .asyncCopying, .cancellingCopy:
                throw CanonicalABIError(description: "wasm trap: a copy is already in progress on the end")
            }
        }

        /// Ends a `stream.read`, `stream.write`, `future.read` or `future.write`: with its result
        /// if the copy finished, or by waiting for it, or `BLOCKED` for an async copy.
        static func finishCopy(_ end: CopyEnd, thread: ComponentThread, isAsync: Bool) throws -> [Value] {
            if !end.hasPendingEvent {
                if isAsync {
                    end.state = .asyncCopying
                    return [.i32(blocked)]
                }
                end.state = .syncCopying
                _ = try thread.suspend(until: { end.hasPendingEvent })
            }
            return [.i32(try end.takePendingEvent().p2)]
        }
    }

#endif
