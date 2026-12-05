# Audit follow-ups

What remains from the codebase audit after commits `fa0d0ac`..`6552153` (phases 0–5: test
harness, host safety, spec conformance, Component Model canonical ABI, performance, hygiene).
Each item says where the code is, what is wrong, and how it could be fixed. Remove an item when
it is done.

Tests must pass with the default traits and with
`--traits FileSystem,MultiThread,ComponentModel,WasmDebuggingSupport,Disassembler`. The vendored
suites come from `./Vendor/checkout-dependency <name>` (`testsuite`, `wasi-testsuite`,
`wasi-threads`, and `--category component-model`). The encoder comparison needs `wast2json` from
wabt 1.0.42.

## Notes

- **WASI 0.1:** every `wasi_snapshot_preview1` function is implemented. Rights are not checked
  but where `fd_fdstat_set_rights` took them away: then `fd_read`, `fd_write`, `fd_seek`,
  `fd_tell`, `fd_allocate` and the socket calls fail with `ENOTCAPABLE` without theirs. Sockets
  come only from the embedder (`FileSystemOptions.withPreopenedSockets`, `run --tcplisten`),
  after the preopened directories, as wasi-libc stops looking for those at the first descriptor
  that is not one. `fd_allocate` grows the file on Darwin, which has no `posix_fallocate`.
  `proc_raise` takes a signal's default action, as a guest cannot handle one: it ends the guest
  with exit code 128 plus the signal, or does nothing. The CPU-time clocks are the host's, and
  `ENOTSUP` on Windows and on a WASI host. The wasi-testsuite runs on Windows with the skips
  `IntegrationTests.skipTests` lists.
- **Component imports:** an imported component is checked to import nothing its declared type
  does not and to export everything it does, with the same sorts (`checkComponent` in
  `ComponentLoader.swift`). The types of what it imports and exports are not compared: they are
  only known once it is instantiated.
- **Value import encoding:** the parser reads a value import's type as wasm-tools 1.244 writes
  it, with nothing before it. `Binary.md` has a `0x00` (an `eq` bound) or `0x01` (a type) there
  instead, and the two cannot be told apart, as `0x00` and `0x01` are type indices too. Value
  imports are not standard yet; if wasm-tools moves to `Binary.md`'s form, so should
  `parseValueBound` in `ComponentParser.swift`.
- **GC:** type definitions are canonical iso-recursively, by recursion group, in the engine's
  `TypeRegistry` (`Sources/WasmKit/TypeCanonicalization.swift`). Structs and arrays are
  `GCObject`s in their store's `GCHeap` (`Sources/WasmKit/Execution/GC.swift`), which a
  mark-and-sweep collection frees once no root reaches them. It scans the slots of every stack in
  use conservatively, and reads globals and tables, and fields, precisely; an object the host
  holds an `AnyReference` to stays alive through its reference count. The direct-threaded
  interpreter's accumulator registers are not scanned: the translator hands a value through one
  only to the instruction right after the one producing it (`AccRecords` in `Translator.swift`),
  and no GC instruction reads or writes one, so none is live across an allocation. The heap asks
  the store's `ResourceLimiter` (`limitGCHeapGrowth(to:)`) before it grows, a MiB at a time,
  collecting and asking for the exact bytes when a step is denied; it stays capped at 4 GiB
  (`GCHeap.byteLimit`) whatever the limiter allows. Not done:
  - `Reference.any` is a new case of a public enum, which breaks an exhaustive `switch` over it,
    and an `ExternAddress` must now be below 2^60 rather than 2^63, as the `any` and `extern`
    hierarchies share their values: see `GCBits`.
  - Embedded Swift builds of the collector (`ManagedBuffer`, `isKnownUniquelyReferenced`) are only
    checked by CI.
- **Branch hints:** the text format's `@metadata.code.branch_hint` is encoded as the
  `metadata.code.branch_hint` section before the code section, with offsets from the start of the
  function body (its locals), as wasm-tools writes it. A module's section is checked when it is
  parsed (`Sources/WasmKit/BranchHints.swift`): each hint must be one byte, 0 or 1, on an `if` or
  `br_if` of a function the module defines, functions and their hints in increasing order, each
  once, and the section once, before the code section. That decodes each function with a hint a
  second time, before translation does. The interpreter does not use the hints.
- **Custom page sizes:** behind `WasmFeatureSet.customPageSizes`, as the core testsuite has the
  limits flag it uses be malformed. A memory's page size is `Limits.pageSizeLog2`, 16 unless the
  memory has 1-byte pages. Such a memory is never backed by `MprotectLinearMemory`, which commits
  whole host pages, but allocated whole, so its bounds stay exact. A shared memory of 1-byte pages
  may end inside a host page, where no guard page bounds it, so its `Ms` is its exact size; as
  another thread may grow it, an access that fails the software check looks the memory up by its
  base (`SharedMemoryStorage.isInBoundsAfterGrowth`) and checks against its current size before
  it traps. Growth commits whole host pages, whose bytes past the end no access reaches.
  `WasmFeatureSet.Feature` has a new case, which breaks an exhaustive `switch` over it.
- **Custom descriptors:** behind `WasmFeatureSet.customDescriptors`, with its testsuite run as
  part of the spec tests. An exact heap type is `HeapType.exact(typeIndex:)`, an exact function
  import `ImportDescriptor.exactFunction`, and a type's `(descriptor)` and `(describes)` clauses
  `SubType.descriptor` and `SubType.describes`, all part of a group's canonical key. A struct's
  descriptor lives in its object's header, in the word an array's length takes, so an object
  grows by nothing; the collector traces it. With the feature, allocations and `ref.func` push
  exact types, and a branching cast needs its two types in one hierarchy only, not one below the
  other. `br_on_cast_desc_eq` traps on a null descriptor before it branches, by a
  `checkDescriptor` instruction ahead of the branch. The new `HeapType`, `ImportDescriptor` and
  `WasmFeatureSet.Feature` cases break an exhaustive `switch` over them.
- **Compact import section:** the binary parser flattens a group of imports into the
  `Import`s it stands for, so nothing after it knows of groups. It is not behind a feature flag:
  an empty import name followed by `0x7F` or `0x7E` was a malformed import kind before, and no
  core test has one. The text format's `(import "m" (item ...) ...)` is encoded as one import per
  item, not as a group.
- **Extended name section:** the text format takes `@name` on types, fields, functions,
  parameters, locals, labels, tables, memories, globals, tags and segments, and writes them to the
  name section in place of `$id`s, as wasm-tools does. The parameter names of types and tags
  (subsections 12 and 13) are parsed but not written, as wasm-tools 1.244 does not write them,
  and `EncoderTests` compares name sections with it. A `(@custom "name" ...)` annotation's
  contents are checked to decode, and to name only what the module has, as the reference
  interpreter does for `assert_invalid_custom` (`Sources/WAT/NameSectionCheck.swift`). The engine
  reads only function names, and ignores a name section it cannot decode, as it does any custom
  section.
- **Nesting limits:** components may nest 32 deep (`maxComponentNestingDepth` in
  `ParsedComponentBuilder.swift`), and instantiations 32 deep (`maxInstantiationDepth` in
  `ComponentLoader.swift`), which nesting does not bound: a component can instantiate one defined
  before it in an enclosing component. Both recurse; in a debug build a 512 KiB test-thread stack
  overflowed at 40 to 60 levels of nesting, and at 50 to 70 instantiations. Real components go a
  handful deep, so the limits stay rather than the recursion becoming iterative.
- **Reentrance:** a call traps, "cannot enter component instance", when the caller's instance
  encloses the callee's or is enclosed by it, or, for a call from the host, when any task the
  host is called from does (`callMightBeRecursive` in `Resources.swift`), as the spec's
  `call_might_be_recursive`. Start functions run in an implicitly synchronous task of their
  instance, so a function lowered in the instance that lifts it traps even when a start
  function calls it, as wasmtime's `adapter.wast` expects.
- **Component Model async:** tasks, threads, subtasks, waitable sets, streams and futures follow
  the reference `definitions.py` of the pinned spec, and every file of the suite's `async`
  directory passes (`ComponentAsyncTests`, which runs them from the text format, as wasm-tools
  cannot write their values to JSON). A thread that may block, of an `async`-typed function or
  one lifted `async`, runs on a POSIX thread of its own with an 8 MiB stack, handed control in
  lock step, so it needs the `MultiThread` trait and POSIX threads; without them such a call
  traps. A synchronous task runs on its caller's stack, and its `thread.switch-to` and
  `thread.yield-to` run the other thread there. Where the reference and wasmtime differ, this
  follows wasmtime, which the suite is written against: a yield always lets others run, a
  partial copy that a cancel finds unreported shows as cancelled with its progress, and a
  `task.return` without a result does not compare its options with the lift's. An error
  context keeps the message it was created with, which the reference may drop; the suite has
  no test of error contexts, so `ComponentAsyncTests.errorContexts` checks them. The cases of
  `ComponentValue` for async (`stream`, `future`, `errorContext`) are new, so a `switch` over
  it outside WasmKit needs them or a `default`.
- **Component test coverage:** `ComponentResourceTests.suite` runs every file in
  `Vendor/component-model/test` but `async` from the binaries wasm-tools encodes, apart from
  those its `unsupported` list gives a reason for: files whose `assert_return` values
  wasm-tools cannot write to JSON, which `ComponentTests` and `ComponentAsyncTests` run from
  the text format.
- **Component text format:** parsed, expanded, resolved and encoded as `wast` 244 does
  (`Sources/WAT/Component`), so that every component of the suite, `async` included, encodes to
  the bytes wasm-tools 1.244 writes, name section included (`ComponentTextFormatTests`), and the
  suite's malformed text is rejected, with wast's messages but one. Two differences from wast:
  the core modules of a component are parsed by the WAT parser here, which writes an element
  segment's table index whenever the segment names its table, as wasm-tools does, but writes
  the rest of a module as wabt does; and a core type of a component may only be a function or
  module type, not a GC type or a `rec` group. Components, types and value types nest at most
  100 parens deep, as in wast; each phase handles nested components in a small stack frame of
  its own, so that the deepest still fit the 512 KiB stack of a test thread in a debug build.
