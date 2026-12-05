#if ComponentModel
    import ComponentModel
    import Foundation
    import Testing
    import WAT
    import WasmParser
    import WasmTools

    /// The text format parser and encoder against wasm-tools 1.244, on every component of
    /// `Vendor/component-model/test`: each must encode to the bytes wasm-tools writes, name
    /// section included, and each the suite has wasm-tools reject as malformed text must be
    /// rejected. `ComponentResourceTests` checks the files it runs; this checks the others.
    @Suite
    struct ComponentTextFormatTests {
        static let componentHeader: [UInt8] = [0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00]

        /// The files `ComponentResourceTests` does not run: those whose `assert_return` values
        /// wasm-tools cannot write to JSON, and those needing Component Model async.
        static let otherFiles: [String] = {
            let async = ((try? FileManager.default.contentsOfDirectory(atPath: ComponentResourceTests.testPath.appendingPathComponent("async").path)) ?? [])
                .filter { $0.hasSuffix(".wast") }
                .map { "async/\($0)" }
            return (ComponentResourceTests.unsupported.keys + async).sorted()
        }()

        @Test(.enabled(if: ComponentResourceTests.available), arguments: otherFiles)
        func otherFile(_ path: String) throws {
            let source = try String(contentsOf: ComponentResourceTests.testPath.appendingPathComponent(path), encoding: .utf8)
            let (json, files) = try wast2json(wastContent: Array(Self.blankingValueDirectives(source).utf8), wastFileName: (path as NSString).lastPathComponent)
            try Self.check(path, source: source, commands: json.commands, files: files)
        }

        /// Checks the components of `source` against the binaries wast2json wrote for it.
        static func check(_ path: String, source: String, commands: [WAST2JSONCommand], files: [String: [UInt8]]) throws {
            var components: [Int: ComponentWatParser.ComponentDef] = [:]
            var notText: Set<Int> = []
            var wast = try parseComponentWAST(source, features: .default)
            while true {
                let next: (directive: ComponentWASTDirective, location: Location)?
                do {
                    next = try wast.nextDirective()
                } catch {
                    // A directive about values this does not read, such as `assert_return`.
                    wast.skipCurrentDirective()
                    continue
                }
                guard let (directive, location) = next else { break }
                let line = location.computeLineAndColumn().line
                var component: ComponentDirective?
                switch directive {
                case .assertMalformed(let c, let message):
                    guard case .quote(let bytes) = c.source else { break }
                    let text = "(component " + String(decoding: bytes, as: UTF8.self) + ")"
                    #expect(throws: WatParserError.self, "\(path):\(line): parses, but should be malformed: \(message)") {
                        _ = try wat2wasm(text, features: .default)
                    }
                case .component(let c), .assertInvalid(let c, _), .assertUnlinkable(let c, _), .assertTrap(.component(let c), _):
                    component = c
                default:
                    break
                }
                guard let component else { continue }
                // wast2json gives the line of `(component`, inside an assertion.
                let lines = [line, component.location.computeLineAndColumn().line]
                if case .text(let def) = component.source {
                    for line in lines { components[line] = def }
                } else {
                    notText.formUnion(lines)
                }
            }

            for command in commands where command.type != "assert_malformed" {
                guard let filename = command.filename, let expected = files[filename], expected.starts(with: componentHeader),
                    !notText.contains(command.line)
                else { continue }
                guard let def = components[command.line] else {
                    Issue.record("\(path):\(command.line): the text format parser did not read this component")
                    continue
                }
                var encoder = ComponentEncoder()
                let actual = try encoder.encode(def, options: .init(nameSection: true))
                #expect(actual == expected, "\(path):\(command.line): encodes to \(actual.count) bytes other than wasm-tools' \(expected.count)")
            }
        }

        /// The script with its `assert_return`s, `invoke`s and `assert_trap`s of an `invoke`
        /// blanked out, line breaks kept, as wasm-tools cannot write some of their values to JSON.
        static func blankingValueDirectives(_ source: String) -> String {
            var chars = Array(source.unicodeScalars)
            var i = 0
            var depth = 0
            var blankFrom: Int?
            func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" }
            while i < chars.count {
                let c = chars[i]
                if c == "\"" {
                    i += 1
                    while i < chars.count, chars[i] != "\"" {
                        if chars[i] == "\\" { i += 1 }
                        i += 1
                    }
                } else if c == ";", i + 1 < chars.count, chars[i + 1] == ";" {
                    while i < chars.count, chars[i] != "\n" { i += 1 }
                    continue
                } else if c == "(", i + 1 < chars.count, chars[i + 1] == ";" {
                    var nesting = 1
                    i += 2
                    while i < chars.count, nesting > 0 {
                        if chars[i] == "(", i + 1 < chars.count, chars[i + 1] == ";" {
                            nesting += 1
                            i += 1
                        } else if chars[i] == ";", i + 1 < chars.count, chars[i + 1] == ")" {
                            nesting -= 1
                            i += 1
                        }
                        i += 1
                    }
                    continue
                } else if c == "(" {
                    if depth == 0 {
                        var j = i + 1
                        var word = ""
                        while j < chars.count, !isSpace(chars[j]), chars[j] != "(", chars[j] != ")" {
                            word.unicodeScalars.append(chars[j])
                            j += 1
                        }
                        while j < chars.count, isSpace(chars[j]) { j += 1 }
                        let next = String(String.UnicodeScalarView(chars[j..<min(j + 7, chars.count)]))
                        if word == "assert_return" || word == "invoke" || (word == "assert_trap" && next == "(invoke") {
                            blankFrom = i
                        }
                    }
                    depth += 1
                } else if c == ")" {
                    depth -= 1
                    if depth == 0, let start = blankFrom {
                        for k in start...i where chars[k] != "\n" { chars[k] = " " }
                        blankFrom = nil
                    }
                }
                i += 1
            }
            var result = ""
            result.unicodeScalars.append(contentsOf: chars)
            return result
        }
    }
#endif
