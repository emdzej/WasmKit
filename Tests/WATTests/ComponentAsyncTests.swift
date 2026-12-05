#if ComponentModel
    import ComponentModel
    import Foundation
    import Testing
    import WAT
    import WasmKit
    import WasmParser

    /// Runs the component model test suite's Component Model async tests from the text format,
    /// as wasm-tools cannot write the component values of their directives to JSON. Every
    /// directive must pass.
    @Suite
    struct ComponentAsyncTests {
        static let testPath = ComponentResourceTests.testPath

        /// The files, by path from the suite's root. `WASMKIT_ASYNC_TEST` set to one such path
        /// runs only that file.
        static let files: [String] = {
            if let only = ProcessInfo.processInfo.environment["WASMKIT_ASYNC_TEST"] { return [only] }
            let directory = testPath.appendingPathComponent("async")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return names.filter { $0.hasSuffix(".wast") }.map { "async/\($0)" }.sorted() + ["values/trap-in-post-return.wast"]
        }()

        @Test(.enabled(if: FileManager.default.fileExists(atPath: testPath.path)), arguments: files)
        func suite(_ path: String) throws {
            try Self.run(path)
        }

        /// `error-context.new`, `error-context.debug-message` and `error-context.drop`, and an
        /// error context passed to another component and to the host. The suite has no test of
        /// them.
        @Test func errorContexts() throws {
            try Self.run(source: Self.errorContextTest, path: "error-contexts")

            // The host receives the message.
            var wast = try parseComponentWAST(Self.errorContextTest, features: .all)
            guard case (.component(let directive), _)? = try wast.nextDirective(), case .text(let definition) = directive.source else {
                Issue.record("no component")
                return
            }
            var encoder = ComponentEncoder()
            let component = try parseComponent(bytes: try encoder.encode(definition, options: .init()), features: .all)
            let instance = try ComponentLoader(store: Store(engine: Engine())).instantiate(component: component)
            let results = try #require(instance.exportedFunction("make")).invoke([])
            guard results.count == 1, case .errorContext(let errorContext) = results[0] else {
                Issue.record("expected an error context, got \(results)")
                return
            }
            #expect(errorContext.debugMessage == "it")
        }

        static let errorContextTest = #"""
            (component
              (component $Reader
                (core module $Memory
                  (memory (export "mem") 1)
                  (global $next (mut i32) (i32.const 256))
                  (func (export "realloc") (param i32 i32 i32 i32) (result i32)
                    (local $ret i32)
                    (local.set $ret (global.get $next))
                    (global.set $next (i32.add (global.get $next) (local.get 3)))
                    (local.get $ret)))
                (core instance $memory (instantiate $Memory))
                (core module $M
                  (import "" "mem" (memory 1))
                  (import "" "debug-message" (func $debug-message (param i32 i32)))
                  (import "" "drop" (func $drop (param i32)))
                  ;; The length of the message of the error context it receives, which it drops.
                  (func (export "length") (param $e i32) (result i32)
                    (local $length i32)
                    (call $debug-message (local.get $e) (i32.const 8))
                    (local.set $length (i32.load (i32.const 12)))
                    (call $drop (local.get $e))
                    (local.get $length))
                  (func (export "drop-twice") (param $e i32)
                    (call $drop (local.get $e))
                    (call $drop (local.get $e))))
                (canon error-context.debug-message (memory $memory "mem") (realloc (func $memory "realloc"))
                  (core func $debug-message))
                (canon error-context.drop (core func $drop))
                (core instance $m (instantiate $M (with "" (instance
                  (export "mem" (memory $memory "mem"))
                  (export "debug-message" (func $debug-message))
                  (export "drop" (func $drop))))))
                (func (export "length") (param "e" error-context) (result u32) (canon lift (core func $m "length")))
                (func (export "drop-twice") (param "e" error-context) (canon lift (core func $m "drop-twice"))))
              (component $Maker
                (import "length" (func $length-import (param "e" error-context) (result u32)))
                (import "drop-twice" (func $drop-twice-import (param "e" error-context)))
                (core module $Memory
                  (memory (export "mem") 1)
                  (data (i32.const 0) "it failed"))
                (core instance $memory (instantiate $Memory))
                (core func $new (canon error-context.new (memory $memory "mem")))
                (core func $length (canon lower (func $length-import)))
                (core func $drop-twice (canon lower (func $drop-twice-import)))
                (core module $M
                  (import "" "new" (func $new (param i32 i32) (result i32)))
                  (import "" "length" (func $length (param i32) (result i32)))
                  (import "" "drop-twice" (func $drop-twice (param i32)))
                  ;; Passing an error context copies it: this one keeps its handle.
                  (func (export "pass") (result i32)
                    (local $e i32)
                    (local.set $e (call $new (i32.const 0) (i32.const 9)))
                    (if (i32.ne (call $length (local.get $e)) (i32.const 9)) (then unreachable))
                    (call $length (local.get $e)))
                  (func (export "make") (result i32) (call $new (i32.const 0) (i32.const 2)))
                  (func (export "drop-twice") (call $drop-twice (call $new (i32.const 0) (i32.const 2)))))
                (core instance $m (instantiate $M (with "" (instance
                  (export "new" (func $new))
                  (export "length" (func $length))
                  (export "drop-twice" (func $drop-twice))))))
                (func (export "pass") (result u32) (canon lift (core func $m "pass")))
                (func (export "make") (result error-context) (canon lift (core func $m "make")))
                (func (export "drop-twice") (canon lift (core func $m "drop-twice"))))
              (instance $reader (instantiate $Reader))
              (instance $maker (instantiate $Maker
                (with "length" (func $reader "length"))
                (with "drop-twice" (func $reader "drop-twice"))))
              (func (export "pass") (alias export $maker "pass"))
              (func (export "make") (alias export $maker "make"))
              (func (export "drop-twice") (alias export $maker "drop-twice")))

            (assert_return (invoke "pass") (u32.const 9))
            (assert_trap (invoke "drop-twice") "unknown handle index")
            """#

        struct TestError: Error, CustomStringConvertible {
            let description: String
            init(_ description: String) { self.description = description }
        }

        static func run(_ path: String) throws {
            let url = testPath.appendingPathComponent(path)
            try run(source: try String(contentsOf: url, encoding: .utf8), path: path)
        }

        /// Runs the directives of `source`, reporting failures at `path`.
        static func run(source: String, path: String) throws {
            var wast = try parseComponentWAST(source, features: .all)

            let store = Store(engine: Engine())
            let loader = ComponentLoader(store: store)
            var imports = ComponentImports()
            var definitions: [String: ParsedComponent] = [:]
            var current: ComponentInstance?
            var directiveCount = 0

            func parse(_ directive: ComponentDirective) throws -> ParsedComponent {
                guard case .text(let definition) = directive.source else {
                    throw TestError("only text components are supported")
                }
                var encoder = ComponentEncoder()
                return try parseComponent(bytes: try encoder.encode(definition, options: .init()), features: .all)
            }
            func define(_ name: String?, _ instance: ComponentInstance) {
                guard let name else { return }
                imports.define(name: name.hasPrefix("$") ? String(name.dropFirst()) : name, instance: instance)
            }
            func invoke(_ invoke: ComponentWASTInvoke) throws -> [ComponentValue] {
                guard let function = current?.exportedFunction(invoke.name) else {
                    throw TestError("no current instance exports \"\(invoke.name)\"")
                }
                return try function.invoke(invoke.args)
            }

            while let (directive, location) = try wast.nextDirective() {
                directiveCount += 1
                let line = location.computeLineAndColumn().line
                do {
                    switch directive {
                    case .component(let component):
                        let parsed = try parse(component)
                        if component.isDefinition {
                            if let id = component.id { definitions[id] = parsed }
                        } else {
                            current = try loader.instantiate(component: parsed, imports: imports)
                            define(component.id, current!)
                        }
                    case .componentInstance(let instance, let definition):
                        guard let definition, let parsed = definitions[definition] else {
                            throw TestError("no component definition \(definition ?? "")")
                        }
                        current = try loader.instantiate(component: parsed, imports: imports)
                        define(instance, current!)
                    case .invoke(let call):
                        _ = try invoke(call)
                    case .assertReturn(let execute, let expected):
                        guard case .invoke(let call) = execute else { throw TestError("unsupported assert_return") }
                        let results = try invoke(call)
                        #expect(
                            "\(results)" == "\(expected)", "\(path):\(line): expected \(expected), got \(results)")
                    case .assertTrap(let execute, let message):
                        do {
                            switch execute {
                            case .invoke(let call): _ = try invoke(call)
                            case .component(let component):
                                _ = try loader.instantiate(component: try parse(component), imports: imports)
                            case .get: throw TestError("unsupported assert_trap")
                            }
                            Issue.record("\(path):\(line): expected a trap with \"\(message)\"")
                        } catch {
                            let description = String(describing: error)
                            #expect(description.contains(message), "\(path):\(line): expected \"\(message)\", got \"\(description)\"")
                        }
                    case .assertInvalid, .assertMalformed, .assertUnlinkable, .register:
                        throw TestError("unsupported directive")
                    }
                } catch {
                    Issue.record("\(path):\(line): \(error)")
                }
            }
            #expect(directiveCount > 0, "\(path): no directives")
        }
    }
#endif
