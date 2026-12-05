import Foundation
import Testing
import WasmParser

@testable import WAT

#if ComponentModel
    import WasmTools
#endif

@Suite
struct EncoderTests {

    // MARK: - Constants

    // Memory64, tail calls, extended constant expressions and exceptions are
    // enabled by default since wabt 1.0.42, which also removed their flags.
    private static let wast2jsonFeatures = [
        "--enable-threads"
    ]

    /// Files whose output wast2json cannot produce or encodes differently.
    private static let excludedFiles: [String] = [
        // wast2json 1.0.42 cannot parse these: an `exnref` result, and a global read from a table
        // initializer. wasm-tools encodes them differently from wabt, whose choices WAT follows: it
        // keeps an empty `else`, and writes `(elem funcref ...)` in a form that leaves it nullable.
        "try_table.wast", "elem.wast",
        // wast2json writes no value type for a relaxed-SIMD `either` result.
        "i16x8_relaxed_q15mulr_s.wast", "i8x16_relaxed_swizzle.wast", "relaxed_dot_product.wast",
        "relaxed_laneselect.wast", "relaxed_madd_nmadd.wast", "relaxed_min_max.wast",
        // Written before Wasm 3.0 made text-format limits u64; the top-level memory.wast
        // expects an out-of-range limit to fail validation instead.
        "proposals/threads/memory.wast",
        // Neither wast2json nor wasm-tools accepts a `datacount` placement.
        "annotations/custom_datacount.wast",
    ]

    /// Files with GC types or annotations, which wast2json 1.0.42 cannot parse, so they are
    /// compared with wasm-tools instead.
    private static let wasmToolsFiles: Set<String> = [
        "array.wast", "array_copy.wast", "array_fill.wast", "array_init_data.wast", "array_init_elem.wast",
        "array_new_data.wast", "array_new_elem.wast", "br_on_cast.wast", "br_on_cast_fail.wast", "extern.wast",
        "i31.wast", "ref_cast.wast", "ref_eq.wast", "ref_null.wast", "ref_test.wast", "struct.wast", "tag.wast",
        "type-canon.wast", "type-equivalence.wast", "type-rec.wast", "type-subtyping.wast",
        // wast2json cannot lex arbitrary annotation bodies.
        "annotations.wast",
    ]

    // MARK: - Supporting Types

    /// A module that the reference tool encoded.
    struct ReferenceModule {
        let name: String?
        /// `nil` for a module the tool wrote out as text.
        let bytes: [UInt8]?
    }

    struct CompatibilityTestStats {
        var run: Int = 0
        var failed: Set<String> = []
    }

    // MARK: - Error Diagnostics

    /// Prints the relevant section of the WAST file around the error line
    private static func dumpWastFileContext(wastFile: URL, location: Location, contextLines: Int = 3) -> String {
        guard let wastContent = try? String(contentsOf: wastFile, encoding: .utf8) else {
            return ""
        }
        let lines = wastContent.components(separatedBy: .newlines)
        let (line, _) = location.computeLineAndColumn()
        let startLine = max(1, line - contextLines)
        let endLine = min(lines.count, line + contextLines)

        var context = ""
        for i in (startLine - 1)..<endLine {
            let lineNum = i + 1
            let prefix = lineNum == line ? ">>> " : "    "
            let lineContent = i < lines.count ? lines[i] : ""
            context += "\(prefix)\(String(format: "%4d", lineNum)): \(lineContent)\n"
        }
        return context
    }

    /// Prints WAST file context if error contains line number information
    private static func record(wastFile: URL, error: Error) {
        if let error = error as? WatParserError, let location = error.location {
            Issue.record(
                """
                --- \(wastFile.path):\(error.description) ---
                \(dumpWastFileContext(wastFile: wastFile, location: location))
                --- End of context ---
                """)
        } else {
            Issue.record("\(wastFile.path): unknown error: \(error)")
        }
    }

    // MARK: - WAST File Parsing

    /// The module directives in `wast`, and the line every directive starts on.
    private func parseWastFile(
        wast: URL,
        stats: inout CompatibilityTestStats
    ) throws -> (modules: [ModuleDirective], starts: [Int]) {
        func recordFail() {
            stats.failed.insert(wast.lastPathComponent)
        }

        var script = try parseWAST(
            try String(contentsOf: wast, encoding: .utf8),
            features: Spectest.deriveFeatureSet(wast: wast)
        )
        let skip = Self.skippedDirectives(in: wast)
        var watModules: [ModuleDirective] = []
        var starts: [Int] = []

        while let (result, location) = script.nextDirectiveResult() {
            let line = location.computeLineAndColumn().line
            starts.append(line)
            guard skip[line] == nil else { continue }
            switch try result.get() {
            case .module(let moduleDirective):
                watModules.append(moduleDirective)
            case .assertMalformed(let module, let message):
                try validateMalformedModule(
                    module: module,
                    message: message,
                    wast: wast,
                    recordFail: recordFail
                )
            default:
                break
            }
        }
        return (watModules, starts)
    }

    private func validateMalformedModule(
        module: ModuleDirective,
        message: String,
        wast: URL,
        recordFail: () -> Void
    ) throws {
        let diagnostic: () -> Comment = {
            let (line, column) = module.location.computeLineAndColumn()
            return "\(wast.path):\(line):\(column) should be malformed: \(message)\n\(Self.dumpWastFileContext(wastFile: wast, location: module.location))"
        }

        switch module.source {
        case .text(let wat):
            #expect(throws: (any Error).self, diagnostic()) {
                _ = try wat.encode()
                recordFail()
            }
        case .quote(let bytes):
            #expect(throws: (any Error).self, diagnostic()) {
                // String(decoding:as:) would replace malformed UTF-8 that must be rejected.
                guard let text = String(bytes: bytes, encoding: .utf8) else {
                    throw WatParserError("malformed UTF-8 encoding", location: nil)
                }
                _ = try wat2wasm(text)
                recordFail()
            }
        case .binary:
            break
        }
    }

    private static func skippedDirectives(in wast: URL) -> [Int: String] {
        Spectest.isTopLevel(wast) ? Spectest.skippedDirectives[wast.lastPathComponent] ?? [:] : [:]
    }

    // MARK: - Module Comparison

    private func compareModules(
        watModules: [ModuleDirective],
        referenceModules: [ReferenceModule],
        usesWasmTools: Bool,
        wast: URL,
        tempDir: String,
        stats: inout CompatibilityTestStats
    ) throws {
        func recordFail() {
            stats.failed.insert(wast.lastPathComponent)
        }

        func assertEqual<T: Equatable>(_ lhs: T, _ rhs: T, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(lhs == rhs, sourceLocation: sourceLocation)
            if lhs != rhs {
                recordFail()
            }
        }

        assertEqual(watModules.count, referenceModules.count)

        for (watModule, moduleFile) in zip(watModules, referenceModules) {
            // wasm-tools writes a quoted module out as text.
            guard let expectedBytes = moduleFile.bytes else { continue }
            stats.run += 1

            do {
                // Check module name
                Self.assertEqual(
                    watModule.id,
                    moduleFile.name,
                    description: "module name",
                    watModule: watModule,
                    wast: wast,
                    recordFail: recordFail
                )

                if usesWasmTools {
                    // wasm-tools always writes a name section.
                    let moduleBytes = try TestSupport.encode(watModule.source, options: EncodeOptions(nameSection: true))
                    if try Self.wasmToolsParts(of: moduleBytes) != Self.wasmToolsParts(of: expectedBytes) {
                        recordFail()
                        let (line, column) = watModule.location.computeLineAndColumn()
                        Self.saveBinariesAndRecord(
                            expected: expectedBytes, actual: moduleBytes, description: "module differs from wasm-tools",
                            watModule: watModule, wast: wast, tempDir: tempDir, line: line, column: column)
                    }
                    continue
                }

                // Encode and compare module bytes
                let moduleBytes = try TestSupport.encode(watModule.source)
                try Self.compareModuleBytes(
                    expected: expectedBytes,
                    actual: moduleBytes,
                    watModule: watModule,
                    wast: wast,
                    tempDir: tempDir,
                    recordFail: recordFail
                )
            } catch {
                recordFail()
                Self.recordError(error: error, watModule: watModule, wast: wast)
            }
        }
    }

    private static func compareModuleBytes(
        expected: [UInt8],
        actual: [UInt8],
        watModule: ModuleDirective,
        wast: URL,
        tempDir: String,
        recordFail: () -> Void
    ) throws {
        let (line, column) = watModule.location.computeLineAndColumn()

        // Check size first
        #expect(actual.count == expected.count)
        guard actual.count == expected.count else {
            recordFail()
            Self.saveBinariesAndRecord(
                expected: expected,
                actual: actual,
                description: "module size mismatch (expected: \(expected.count), actual: \(actual.count))",
                watModule: watModule,
                wast: wast,
                tempDir: tempDir,
                line: line,
                column: column
            )
            return
        }

        // Check bytes
        #expect(actual == expected)
        guard actual == expected else {
            recordFail()
            Self.saveBinariesAndRecord(
                expected: expected,
                actual: actual,
                description: "module bytes mismatch",
                watModule: watModule,
                wast: wast,
                tempDir: tempDir,
                line: line,
                column: column
            )
            return
        }
    }

    /// A part of a module compared with wasm-tools.
    private enum WasmToolsPart: Equatable {
        case section(id: UInt8, content: ArraySlice<UInt8>)
        /// wasm-tools picks other element segment forms than wabt, whose choices WAT follows, so
        /// segments are compared decoded.
        case elements([ElementSegment])
    }

    /// The parts of `bytes` that WAT and wasm-tools encode alike.
    private static func wasmToolsParts(of bytes: [UInt8]) throws -> [WasmToolsPart] {
        var parts: [WasmToolsPart] = []
        for (id, content) in try sections(of: bytes[8...]) {
            switch id {
            case 9:
                var parser = WasmParser.Parser(bytes: bytes, features: .all)
                while let payload = try parser.parseNext() {
                    if case .elementSection(let elements) = payload {
                        parts.append(.elements(elements))
                    }
                }
            default:
                parts.append(.section(id: id, content: content))
            }
        }
        return parts
    }

    /// The id and content of each section in `bytes`.
    private static func sections(of bytes: ArraySlice<UInt8>) throws -> [(id: UInt8, content: ArraySlice<UInt8>)] {
        var sections: [(id: UInt8, content: ArraySlice<UInt8>)] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let id = bytes[index]
            index += 1
            var size = 0
            var shift = 0
            while true {
                let byte = bytes[index]
                index += 1
                size |= Int(byte & 0x7F) << shift
                shift += 7
                if byte < 0x80 { break }
            }
            sections.append((id, bytes[index..<(index + size)]))
            index += size
        }
        return sections
    }

    private static func assertEqual<T: Equatable>(
        _ lhs: T,
        _ rhs: T,
        description: String,
        watModule: ModuleDirective,
        wast: URL,
        recordFail: () -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(lhs == rhs, sourceLocation: sourceLocation)
        guard lhs == rhs else {
            recordFail()
            let (line, column) = watModule.location.computeLineAndColumn()
            Issue.record(
                """
                --- \(wast.path):\(line):\(column): \(description) mismatch (expected: \(rhs), actual: \(lhs)) ---
                \(Self.dumpWastFileContext(wastFile: wast, location: watModule.location))
                --- End of context ---
                """)
            return
        }
    }

    private static func saveBinariesAndRecord(
        expected: [UInt8],
        actual: [UInt8],
        description: String,
        watModule: ModuleDirective,
        wast: URL,
        tempDir: String,
        line: Int,
        column: Int
    ) {
        let moduleId = watModule.id ?? "module"
        let timestamp = Int(Date().timeIntervalSince1970)
        let expectedFile = URL(fileURLWithPath: tempDir).appendingPathComponent("expected-\(moduleId)-\(line)-\(timestamp).wasm")
        let actualFile = URL(fileURLWithPath: tempDir).appendingPathComponent("actual-\(moduleId)-\(line)-\(timestamp).wasm")

        do {
            try Data(expected).write(to: expectedFile)
            try Data(actual).write(to: actualFile)

            Issue.record(
                """
                --- \(wast.path):\(line):\(column): \(description) ---
                Expected binary: \(expectedFile.path)
                Actual binary: \(actualFile.path)
                \(Self.dumpWastFileContext(wastFile: wast, location: watModule.location))
                --- End of context ---
                """)
        } catch {
            Issue.record(
                """
                --- \(wast.path):\(line):\(column): \(description) ---
                Failed to save binary files: \(error)
                \(Self.dumpWastFileContext(wastFile: wast, location: watModule.location))
                --- End of context ---
                """)
        }
    }

    private static func recordError(error: Error, watModule: ModuleDirective, wast: URL) {
        let (line, column) = watModule.location.computeLineAndColumn()
        Issue.record(
            """
            --- \(wast.path):\(line):\(column): \(error) ---
            \(Self.dumpWastFileContext(wastFile: wast, location: watModule.location))
            --- End of context ---
            """)
    }

    // MARK: - Test Cases

    #if !(os(iOS) || os(watchOS) || os(tvOS) || os(visionOS))
        @Test(
            arguments: Spectest.wastFiles(include: [], exclude: Self.excludedFiles)
        )
        func spectest(wastFile: URL) throws {
            try onLargeStack { try spectestOnThisThread(wastFile: wastFile) }
        }

        private func spectestOnThisThread(wastFile: URL) throws {
            var stats = CompatibilityTestStats()
            try TestSupport.withTemporaryDirectory { tempDir, shouldRetain in
                let watModules: [ModuleDirective]
                let starts: [Int]
                do {
                    (watModules, starts) = try parseWastFile(wast: wastFile, stats: &stats)
                } catch {
                    stats.failed.insert(wastFile.lastPathComponent)
                    shouldRetain = true
                    Self.record(wastFile: wastFile, error: error)
                    return
                }

                let usesWasmTools = Self.usesWasmTools(wastFile)
                guard
                    let referenceModules = try usesWasmTools
                        ? wasmToolsModules(wastFile: wastFile, starts: starts)
                        : wast2jsonModules(wastFile: wastFile, starts: starts, tempDir: tempDir)
                else {
                    return  // Skip the test if the reference tool is not available
                }
                do {
                    try compareModules(
                        watModules: watModules,
                        referenceModules: referenceModules,
                        usesWasmTools: usesWasmTools,
                        wast: wastFile,
                        tempDir: tempDir,
                        stats: &stats
                    )
                } catch {
                    stats.failed.insert(wastFile.lastPathComponent)
                    shouldRetain = true
                    Self.record(wastFile: wastFile, error: error)
                }

                if !stats.failed.isEmpty {
                    Issue.record("Failed test cases: \(stats.failed.sorted())")
                    shouldRetain = true
                }
            }
        }

        private static func usesWasmTools(_ wastFile: URL) -> Bool {
            ["gc", "annotations"].contains(wastFile.deletingLastPathComponent().lastPathComponent)
                || (Spectest.isTopLevel(wastFile) && wasmToolsFiles.contains(wastFile.lastPathComponent))
        }

        /// The script in `wastFile` with the directives starting on `leftOut` blanked, keeping the
        /// line numbers. `starts` is the line every directive in the file starts on.
        private static func script(of wastFile: URL, leavingOut leftOut: [Int], starts: [Int]) throws -> String {
            var lines = try String(contentsOf: wastFile, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for start in leftOut {
                let end = starts.first { $0 > start } ?? lines.count + 1
                for index in (start - 1)..<(end - 1) {
                    lines[index] = ""
                }
            }
            return lines.joined(separator: "\n")
        }

        /// The modules wast2json writes for `wastFile`, or `nil` if it is not in PATH.
        private func wast2jsonModules(wastFile: URL, starts: [Int], tempDir: String) throws -> [ReferenceModule]? {
            guard let wast2json = TestSupport.lookupExecutable("wast2json") else { return nil }
            var input = wastFile
            let skipped = Array(Self.skippedDirectives(in: wastFile).keys)
            if !skipped.isEmpty {
                input = URL(fileURLWithPath: tempDir).appendingPathComponent(wastFile.lastPathComponent)
                try Self.script(of: wastFile, leavingOut: skipped, starts: starts).write(to: input, atomically: true, encoding: .utf8)
            }
            let json = makeJsonPath(from: wastFile, in: tempDir)
            try runWast2Json(wast2json: wast2json, wastFile: input, json: json)
            return try Spectest.moduleFiles(json: json).map {
                ReferenceModule(name: $0.name, bytes: try Array(Data(contentsOf: $0.binary)))
            }
        }

        /// The modules wasm-tools writes for `wastFile`, or `nil` without the ComponentModel trait,
        /// which runs it. `starts` is the line every directive in the file starts on.
        private func wasmToolsModules(wastFile: URL, starts: [Int]) throws -> [ReferenceModule]? {
            #if ComponentModel
                let leftOut =
                    Array(Self.skippedDirectives(in: wastFile).keys)
                    + (Spectest.unparsedByWasmTools[wastFile.lastPathComponent] ?? [:]).keys
                let script = try Self.script(of: wastFile, leavingOut: leftOut, starts: starts)
                let (json, wasmFiles) = try wast2json(wastContent: Array(script.utf8), wastFileName: wastFile.lastPathComponent)
                return json.commands.filter { ["module", "module_definition"].contains($0.type) }.map {
                    // wasm-tools names a module without its `$`, and writes a quoted module out as text.
                    ReferenceModule(
                        name: $0.name.map { "$" + $0 },
                        bytes: $0.filename.flatMap { $0.hasSuffix(".wasm") ? wasmFiles[$0] : nil })
                }
            #else
                return nil
            #endif
        }

        // MARK: - Test Helpers

        private func makeJsonPath(from wastFile: URL, in tempDir: String) -> URL {
            let jsonFileName = wastFile.deletingPathExtension().lastPathComponent + ".json"
            return URL(fileURLWithPath: tempDir).appendingPathComponent(jsonFileName)
        }

        private func runWast2Json(wast2json: URL, wastFile: URL, json: URL) throws {
            var arguments = [wastFile.path]
            arguments.append(contentsOf: Self.wast2jsonFeatures)
            // With function references enabled, wast2json writes element segments as
            // expressions rather than function indices, so only the files that need it get it.
            if Spectest.usesFunctionReferences(wastFile) {
                arguments.append("--enable-function-references")
            }
            arguments.append(contentsOf: ["-o", json.path])

            let process = try Process.run(wast2json, arguments: arguments)
            process.waitUntilExit()
        }
    #endif

    /// The bytes are what wasm-tools 1.244 writes for this module: offsets are from the start of
    /// the function body, which is at its locals.
    @Test
    func encodeBranchHints() throws {
        let bytes = try wat2wasm(
            """
            (module
              (func $f (param i32) (local i32 i64)
                local.get 0
                (@metadata.code.branch_hint "\\01") if
                  nop
                end
                local.get 0
                (@metadata.code.branch_hint "\\00") br_if 0
              )
            )
            """
        )
        let section: [UInt8] =
            [0x19] + Array("metadata.code.branch_hint".utf8)
            + [0x01, 0x00, 0x02, 0x07, 0x01, 0x01, 0x0d, 0x01, 0x00]
        let expected: [UInt8] = [0x00, UInt8(section.count)] + section
        let codeSection = try #require(bytes.firstRange(of: [0x0a, 0x12]))
        #expect(Array(bytes[(codeSection.lowerBound - expected.count)..<codeSection.lowerBound]) == expected)
    }

    @Test
    func encodeBranchHintsByFunctionIndex() throws {
        // The function index counts the import, and a function without a hint has no entry.
        let bytes = try wat2wasm(
            """
            (module
              (import "env" "f" (func))
              (func)
              (func (param i32) local.get 0 (@metadata.code.branch_hint "\\01") (if (then)))
            )
            """
        )
        var parser = WasmParser.Parser(bytes: bytes)
        while let payload = try parser.parseNext() {
            guard case .customSection(let section) = payload, section.name == "metadata.code.branch_hint" else { continue }
            // One function, number 2, with one hint at offset 3 (the locals, then `local.get 0`).
            #expect(Array(section.bytes) == [0x01, 0x02, 0x01, 0x03, 0x01, 0x01])
            return
        }
        Issue.record("no branch hint section")
    }

    @Test
    func rejectBranchHintsInWrongPlaces() {
        for source in [
            // Not before an instruction
            #"(module (func (@metadata.code.branch_hint "\00")))"#,
            // A hint other than 0 and 1
            #"(module (func i32.const 0 (@metadata.code.branch_hint "\02") if end))"#,
            // In a constant expression
            #"(module (global i32 (@metadata.code.branch_hint "\00") (i32.const 0)))"#,
        ] {
            #expect(throws: (any Error).self, "\(source)") { try wat2wasm(source) }
        }
    }

    /// `@name` annotations give the names of the name section. The bytes are what wasm-tools 1.244
    /// writes for this module, which has no syntax for field names.
    @Test
    func encodeNameAnnotations() throws {
        let features = WasmFeatureSet.default.union([.gc, .functionReferences])
        let bytes = try wat2wasm(
            """
            (module
              (type (@name "T") (func (param i32)))
              (type (@name "S") (struct (field i32)))
              (table (@name "tb") 1 funcref)
              (memory (@name "mem") 1)
              (global (@name "glb") i32 (i32.const 0))
              (tag (@name "tg") (type 0))
              (func (@name "fn") (param (@name "p") i32) (local (@name "l") i64)
                block (@name "lbl") end)
              (elem (@name "el") func 0)
              (data (@name "dt") "x")
            )
            """,
            features: features,
            options: EncodeOptions(nameSection: true)
        )
        let expected = Self.bytes(
            hex: "046e616d650105010002666e020901000200017001016c030801000100036c626c0407020001540101530505010002746206060100036d656d0706010003676c620805010002656c090501000264740b050100027467"
        )
        #expect(Array(bytes.suffix(expected.count)) == expected)
    }

    /// A `(@custom "name" ...)` naming what the module does not have fails with the reference
    /// interpreter's message, on each of `name.wast`'s `assert_invalid_custom`s.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: Spectest.path("proposals/extended-name-section/custom/name.wast").path)))
    func nameSectionIndicesAreChecked() throws {
        let wast = Spectest.path("proposals/extended-name-section/custom/name.wast")
        var script = try parseWAST(try String(contentsOf: wast, encoding: .utf8), features: Spectest.deriveFeatureSet(wast: wast))
        var checked = 0
        while let (result, location) = script.nextDirectiveResult() {
            guard case .assertInvalid(let module, let message) = try result.get(), case .text(let wat) = module.source else { continue }
            let line = location.computeLineAndColumn().line
            do {
                _ = try wat.encode()
                Issue.record("name.wast:\(line): encodes, but should fail with \(message)")
            } catch {
                #expect(error.message == message, "name.wast:\(line)")
            }
            checked += 1
        }
        #expect(checked == 27)
    }

    @Test
    func encodeFieldNameAnnotation() throws {
        let features = WasmFeatureSet.default.union([.gc, .functionReferences])
        let bytes = try wat2wasm(
            #"(module (type (struct (field $a i32) (field (@name "b") i64))))"#,
            features: features, options: EncodeOptions(nameSection: true))
        // Subsection 10: type 0 has fields 0 = "a" and 1 = "b".
        let expected: [UInt8] = [0x0a, 0x09, 0x01, 0x00, 0x02, 0x00, 0x01, 0x61, 0x01, 0x01, 0x62]
        #expect(Array(bytes.suffix(expected.count)) == expected)
    }

    static func bytes(hex: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }

    @Test
    func encodeNameSection() throws {
        let bytes = try wat2wasm(
            """
            (module
                (func $foo)
                (func)
                (func $bar)
            )
            """,
            options: EncodeOptions(nameSection: true)
        )

        var parser = WasmParser.Parser(bytes: bytes)
        var customSections: [CustomSection] = []
        while let payload = try parser.parseNext() {
            guard case .customSection(let section) = payload else {
                continue
            }
            customSections.append(section)
        }
        let nameSection = customSections.first(where: { $0.name == "name" })
        var nameParser = NameSectionParser(
            stream: StaticByteStreamSource(bytes: nameSection?.bytes ?? [])
        )
        let names = try nameParser.parseAll()
        #expect(names.count == 1)
        guard case .functions(let functionNames) = try #require(names.first) else {
            Issue.record("Expected functions name section")
            return
        }
        #expect(functionNames == [0: "foo", 2: "bar"])
    }

    @Test
    func encodeNameSectionAllSubsections() throws {
        // Module exercising all 10 name subsections (0–9)
        let bytes = try wat2wasm(
            """
            (module $testmod
                (type $mytype (func (param i32) (result i32)))
                (import "env" "imported" (func $imported (param i32)))
                (table $mytable 1 funcref)
                (memory $mymem 1)
                (global $myglob i32 (i32.const 0))
                (func $myfunc (param $p i32) (local $l i32)
                    (block $myblock
                        nop
                    )
                )
                (elem $myelem (i32.const 0) func $myfunc)
                (data $mydata (i32.const 0) "hello")
            )
            """,
            options: EncodeOptions(nameSection: true)
        )

        // Extract the name custom section bytes
        var parser = WasmParser.Parser(bytes: bytes)
        var nameBytes: ArraySlice<UInt8>?
        while let payload = try parser.parseNext() {
            if case .customSection(let section) = payload, section.name == "name" {
                nameBytes = section.bytes
            }
        }
        let sectionBytes = Array(nameBytes ?? [])
        var nameParser = NameSectionParser(
            stream: StaticByteStreamSource(bytes: sectionBytes)
        )
        let parsed = try nameParser.parseAll()
        #expect(parsed.count == 10)

        // Collect into a lookup by discriminator for readable assertions
        var moduleName: String?
        var functionNames: NameMap?
        var localNames: [UInt32: NameMap]?
        var labelNames: [UInt32: NameMap]?
        var typeNames: NameMap?
        var tableNames: NameMap?
        var memoryNames: NameMap?
        var globalNames: NameMap?
        var elemNames: NameMap?
        var dataNames: NameMap?
        for entry in parsed {
            switch entry {
            case .moduleName(let v): moduleName = v
            case .functions(let v): functionNames = v
            case .locals(let v): localNames = v
            case .labels(let v): labelNames = v
            case .types(let v): typeNames = v
            case .tables(let v): tableNames = v
            case .memories(let v): memoryNames = v
            case .globals(let v): globalNames = v
            case .elements(let v): elemNames = v
            case .dataSegments(let v): dataNames = v
            }
        }

        #expect(moduleName == "testmod")
        #expect(functionNames == [0: "imported", 1: "myfunc"])
        #expect(localNames == [1: [0: "p", 1: "l"]])
        #expect(labelNames == [1: [0: "myblock"]])
        #expect(try #require(typeNames).values.contains("mytype"))
        #expect(tableNames == [0: "mytable"])
        #expect(memoryNames == [0: "mymem"])
        #expect(globalNames == [0: "myglob"])
        #expect(elemNames == [0: "myelem"])
        #expect(dataNames == [0: "mydata"])
    }
}
