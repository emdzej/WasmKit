import WasmParser
import WasmTypes

internal struct Parser {
    var lexer: Lexer

    /// The token after `before`, and the lexer past it.
    ///
    /// Parsing peeks at the next token, often several times, before consuming it, and each
    /// peek lexed it afresh. The cache is shared by copies of the parser, which is safe because
    /// it is keyed by the lexer state it was lexed from.
    private final class PeekCache {
        var before: Lexer?
        var token: Token?
        var after: Lexer?
    }
    private let peekCache = PeekCache()

    init(_ input: String) {
        self.lexer = Lexer(input: input)
    }

    init(_ lexer: Lexer) {
        self.lexer = lexer
    }

    /// The next token and the lexer past it, from the cache when it holds this position.
    private func nextTokenCached() throws(WatParserError) -> (token: Token?, after: Lexer) {
        if let before = peekCache.before, let after = peekCache.after, before.isInSameState(as: lexer) {
            return (peekCache.token, after)
        }
        var after = lexer
        let token = try Self.nextToken(from: &after)
        peekCache.before = lexer
        peekCache.token = token
        peekCache.after = after
        return (token, after)
    }

    /// The branch hinting proposal's annotation, `(@metadata.code.branch_hint "\00")`.
    static let branchHintAnnotation = "metadata.code.branch_hint"

    /// Annotation IDs the parser knows how to handle. Tokens with any other
    /// `.annotation(id, _)` kind are skipped transparently by `nextToken`, so
    /// callers never see them.
    private static let recognizedAnnotations: Set<String> = ["custom", "name", Parser.branchHintAnnotation]

    /// Fetch the next token from `lexer`, skipping past any annotations whose
    /// id isn't in `recognizedAnnotations`. Shared by `peek`-family methods
    /// (which call this on a temporary copy of the lexer) and `consume`
    /// (which calls this on `self.lexer` directly).
    private static func nextToken(from lexer: inout Lexer) throws(WatParserError) -> Token? {
        while let token = try lexer.lex() {
            if case .annotation(let id, _) = token.kind,
                !Parser.recognizedAnnotations.contains(id)
            {
                continue
            }
            return token
        }
        return nil
    }

    func peek(_ kind: TokenKind? = nil) throws(WatParserError) -> Token? {
        guard let token = try nextTokenCached().token else { return nil }
        if let kind {
            guard token.kind == kind else { return nil }
        }
        return token
    }

    func peekKeyword() throws(WatParserError) -> String? {
        guard let token = try peek(.keyword) else {
            return nil
        }
        return token.text(from: lexer)
    }

    /// Peek at the keyword after a left paren without consuming any tokens.
    /// Returns nil if the next token is not `(` or the token after that is not a keyword.
    func peekKeywordAfterLeftParen() throws(WatParserError) -> String? {
        var lexer = lexer
        // First token should be (
        guard let first = try Self.nextToken(from: &lexer), first.kind == .leftParen else {
            return nil
        }
        // Second token should be a keyword
        guard let second = try Self.nextToken(from: &lexer), second.kind == .keyword else {
            return nil
        }
        return second.text(from: self.lexer)
    }

    mutating func take(_ kind: TokenKind) throws(WatParserError) -> Bool {
        guard try peek(kind) != nil else { return false }
        try consume()
        return true
    }

    mutating func takeKeyword(_ keyword: String) throws(WatParserError) -> Bool {
        guard let token = try peek(.keyword), token.text(from: lexer) == keyword else {
            return false
        }
        try consume()
        return true
    }

    /// Consume a `(keyword` sequence, returning whether the tokens were consumed.
    mutating func takeParenBlockStart(_ keyword: String) throws(WatParserError) -> Bool {
        let original = lexer
        guard try take(.leftParen), try takeKeyword(keyword) else {
            lexer = original
            return false
        }
        return true
    }

    mutating func takeUnsignedInt<IntegerType: UnsignedInteger & FixedWidthInteger>(_: IntegerType.Type = IntegerType.self) throws(WatParserError) -> IntegerType? {
        guard let token = try peek() else { return nil }
        guard case .integer(nil, let pattern) = token.kind else {
            return nil
        }
        try consume()
        switch pattern {
        case .hexPattern(let pattern):
            guard let index = IntegerType(pattern, radix: 16) else {
                throw WatParserError("invalid index \(pattern)", location: token.location(in: lexer))
            }
            return index
        case .decimalPattern(let pattern):
            guard let index = IntegerType(pattern) else {
                throw WatParserError("invalid index \(pattern)", location: token.location(in: lexer))
            }
            return index
        }
    }

    mutating func takeSignedInt<IntegerType: FixedWidthInteger, UnsignedType: FixedWidthInteger & UnsignedInteger>(
        fromBitPattern: (UnsignedType) -> IntegerType
    ) throws(WatParserError) -> IntegerType? {
        guard let token = try peek() else { return nil }
        guard case .integer(let sign, let pattern) = token.kind else {
            return nil
        }
        try consume()
        let value: UnsignedType
        let makeError = { [lexer] in
            WatParserError("invalid literal \(token.text(from: lexer))", location: token.location(in: lexer))
        }
        switch pattern {
        case .hexPattern(let pattern):
            guard let index = UnsignedType(pattern, radix: 16) else { throw makeError() }
            value = index
        case .decimalPattern(let pattern):
            guard let index = UnsignedType(pattern) else { throw makeError() }
            value = index
        }
        switch sign {
        case nil: return fromBitPattern(value)
        case .plus:
            // An explicit `+` makes the literal signed, so `+0xFFFFFFFF` is out of range for i32
            // where an unsigned `0xFFFFFFFF` is its bit pattern.
            let casted = fromBitPattern(value)
            guard casted >= 0 else { throw makeError() }
            return casted
        case .minus:
            let casted = fromBitPattern(~value &+ 1)
            guard casted <= 0 else { throw makeError() }
            return casted
        }
    }

    mutating func takeStringBytes() throws(WatParserError) -> [UInt8]? {
        guard let token = try peek(), case .string(let bytes) = token.kind else { return nil }
        try consume()
        return bytes
    }

    mutating func takeString() throws(WatParserError) -> String? {
        guard let bytes = try takeStringBytes() else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Parse a `u32` raw index or a symbolic `id` identifier.
    /// https://webassembly.github.io/function-references/core/text/modules.html#indices
    mutating func takeIndexOrId() throws(WatParserError) -> IndexOrId? {
        let location = lexer.location()
        if let index: UInt32 = try takeUnsignedInt() {
            return .index(index, location)
        } else if let id = try takeId() {
            return .id(id, location)
        }
        return nil
    }

    @discardableResult
    mutating func expect(_ kind: TokenKind) throws(WatParserError) -> Token {
        guard let token = try Self.nextToken(from: &lexer) else {
            throw WatParserError("expected \(kind)", location: lexer.location())
        }
        guard token.kind == kind else {
            throw WatParserError("expected \(kind)", location: token.location(in: lexer))
        }
        return token
    }

    @discardableResult
    mutating func expectKeyword(_ keyword: String? = nil) throws(WatParserError) -> String {
        let token = try expect(.keyword)
        let text = token.text(from: lexer)
        if let keyword {
            guard text == keyword else {
                throw WatParserError("expected \(keyword)", location: token.location(in: lexer))
            }
        }
        return text
    }

    mutating func expectStringBytes() throws(WatParserError) -> [UInt8] {
        guard let token = try Self.nextToken(from: &lexer) else {
            throw WatParserError("expected string", location: lexer.location())
        }
        guard case .string(let text) = token.kind else {
            throw WatParserError("expected string but got \(token.kind)", location: token.location(in: lexer))
        }
        return text
    }
    mutating func expectString() throws(WatParserError) -> String {
        // TODO: Use SE-0405 once we can upgrade minimum-supported Swift version to 6.0
        let bytes = try expectStringBytes()
        return try bytes.withUnsafeBufferPointer { buffer throws(WatParserError) in
            guard let value = String._tryFromUTF8(buffer) else {
                throw WatParserError("invalid UTF-8 string", location: lexer.location())
            }
            return value
        }
    }

    mutating func expectStringList() throws(WatParserError) -> [UInt8] {
        var data: [UInt8] = []
        while try !take(.rightParen) {
            data += try expectStringBytes()
        }
        return data
    }

    mutating func expectUnsignedInt<IntegerType: UnsignedInteger & FixedWidthInteger>(_: IntegerType.Type = IntegerType.self) throws(WatParserError) -> IntegerType {
        guard let value: IntegerType = try takeUnsignedInt() else {
            throw WatParserError("expected decimal index without sign", location: lexer.location())
        }
        return value
    }

    mutating func expectSignedInt<IntegerType: FixedWidthInteger, UnsignedType: FixedWidthInteger & UnsignedInteger>(
        fromBitPattern: (UnsignedType) -> IntegerType
    ) throws(WatParserError) -> IntegerType {
        guard let value: IntegerType = try takeSignedInt(fromBitPattern: fromBitPattern) else {
            throw WatParserError("expected decimal index with sign", location: lexer.location())
        }
        return value
    }

    mutating func expectFloatingPoint<F: BinaryFloatingPoint & LosslessStringConvertible, BitPattern: FixedWidthInteger>(
        _: F.Type, toBitPattern: (F) -> BitPattern, isNaN: (BitPattern) -> Bool,
        buildBitPattern: (
            _ sign: FloatingPointSign,
            _ exponentBitPattern: UInt,
            _ significandBitPattern: UInt
        ) -> BitPattern
    ) throws(WatParserError) -> BitPattern {
        let token = try consume()

        var infinityExponent: UInt {
            return 1 &<< UInt(F.exponentBitCount) - 1
        }

        /// The widest NaN payload the format can hold.
        var significandMask: BitPattern {
            (1 &<< BitPattern(F.significandBitCount)) - 1
        }

        let makeError = { [lexer] in
            WatParserError("invalid float literal \(token.text(from: lexer))", location: token.location(in: lexer))
        }
        let parse = { (pattern: String) throws(WatParserError) -> F in
            // Swift's Float{32,64} initializer returns +/- infinity for too large/too small values.
            // We know that the given pattern will not be expected to be parsed as infinity,
            // so we can check if the parsing succeeded by checking if the returned value is infinite.
            guard let value = F(pattern), !value.isInfinite else { throw makeError() }
            return value
        }
        switch token.kind {
        case .float(let sign, let pattern):
            let float: F
            switch pattern {
            case .decimalPattern(let pattern):
                float = try parse(pattern)
            case .hexPattern(let pattern):
                float = try parse("0x" + pattern)
            case .inf:
                float = .infinity
            case .nan(hexPattern: nil):
                float = .nan
            case .nan(let hexPattern?):
                guard let significandBitPattern = BitPattern(hexPattern, radix: 16) else { throw makeError() }
                // The payload has to fit the significand before it is assembled;
                // `buildBitPattern` shifts and adds in a fixed-width integer and
                // would trap on a wider one.
                guard significandBitPattern <= significandMask else { throw makeError() }
                let bitPattern = buildBitPattern(sign ?? .plus, infinityExponent, UInt(significandBitPattern))
                // Ensure that the given bit pattern is a NaN.
                guard isNaN(bitPattern) else { throw makeError() }
                return bitPattern
            }
            return toBitPattern(sign == .minus ? -float : float)
        case .integer(let sign, let pattern):
            let float: F
            switch pattern {
            case .hexPattern(let pattern):
                float = try parse("0x" + pattern)
            case .decimalPattern(let pattern):
                float = try parse(pattern)
            }
            return toBitPattern(sign == .minus ? -float : float)
        default:
            throw WatParserError("expected float but got \(token.kind)", location: token.location(in: lexer))
        }
    }

    mutating func expectFloat32() throws(WatParserError) -> IEEE754.Float32 {
        let bitPattern = try expectFloatingPoint(
            Float32.self, toBitPattern: { $0.bitPattern },
            isNaN: { Float32(bitPattern: $0).isNaN },
            buildBitPattern: {
                UInt32(
                    ($0 == .minus ? 1 : 0) << (Float32.exponentBitCount + Float32.significandBitCount)
                        + ($1 << Float32.significandBitCount) + $2
                )
            }
        )
        return IEEE754.Float32(bitPattern: bitPattern)
    }

    mutating func expectFloat64() throws(WatParserError) -> IEEE754.Float64 {
        let bitPattern = try expectFloatingPoint(
            Float64.self, toBitPattern: { $0.bitPattern },
            isNaN: { Float64(bitPattern: $0).isNaN },
            buildBitPattern: {
                UInt64(
                    ($0 == .minus ? 1 : 0) << (Float64.exponentBitCount + Float64.significandBitCount)
                        + ($1 << Float64.significandBitCount) + $2
                )
            }
        )
        return IEEE754.Float64(bitPattern: bitPattern)
    }

    mutating func expectIndex() throws(WatParserError) -> UInt32 { try expectUnsignedInt(UInt32.self) }

    mutating func expectParenBlockStart(_ keyword: String) throws(WatParserError) {
        guard try takeParenBlockStart(keyword) else {
            throw WatParserError("expected \(keyword)", location: lexer.location())
        }
    }

    enum IndexOrId {
        case index(UInt32, Location)
        case id(Name, Location)
        var location: Location {
            switch self {
            case .index(_, let location), .id(_, let location):
                return location
            }
        }
        var name: Name? {
            switch self {
            case .id(let name, _):
                return name
            case .index:
                return nil
            }
        }
    }

    mutating func expectIndexOrId() throws(WatParserError) -> IndexOrId {
        guard let indexOrId = try takeIndexOrId() else {
            throw WatParserError("expected index or id", location: lexer.location())
        }
        return indexOrId
    }

    func isEndOfParen() throws(WatParserError) -> Bool {
        guard let token = try peek() else { return true }
        return token.kind == .rightParen
    }

    @discardableResult
    mutating func consume() throws(WatParserError) -> Token {
        let (token, after) = try nextTokenCached()
        guard let token else {
            throw WatParserError("unexpected EOF", location: lexer.location())
        }
        lexer = after
        return token
    }

    /// Consumes a `(@custom "name" [(before|after kind)] "content"*)` annotation if present.
    /// Returns the parsed declaration, or nil if no `@custom` annotation is next.
    mutating func takeCustomAnnotation() throws(WatParserError) -> CustomSectionDecl? {
        guard let token = try peek(), case .annotation(id: "custom", body: let body) = token.kind else {
            return nil
        }
        try consume()

        var subParser = Parser(Lexer(parent: lexer, range: body))

        guard let nameBytes = try subParser.takeStringBytes() else {
            throw WatParserError(
                "@custom annotation: missing section name", location: token.location(in: lexer)
            )
        }
        let name = try nameBytes.withUnsafeBufferPointer { buffer throws(WatParserError) in
            guard let value = String._tryFromUTF8(buffer) else {
                throw WatParserError(
                    "@custom annotation: malformed UTF-8 encoding", location: token.location(in: lexer)
                )
            }
            return value
        }

        // Optional placement directive: (before|after sectionKind)
        var placement: CustomSectionDecl.Placement = .after(.last)
        if try subParser.peek(.leftParen) != nil {
            try subParser.consume()
            let kw = try subParser.expectKeyword()
            guard kw == "before" || kw == "after" else {
                throw WatParserError(
                    "@custom annotation: malformed placement", location: token.location(in: lexer)
                )
            }
            guard let sectionKw = try subParser.peekKeyword() else {
                throw WatParserError(
                    "@custom annotation: malformed section kind", location: token.location(in: lexer)
                )
            }
            guard let sectionKind = CustomSectionDecl.SectionKind(rawValue: sectionKw) else {
                throw WatParserError(
                    "@custom annotation: malformed section kind", location: token.location(in: lexer)
                )
            }
            guard (sectionKind != .first || kw == "before") && (sectionKind != .last || kw == "after") else {
                throw WatParserError(
                    "@custom annotation: malformed placement", location: token.location(in: lexer)
                )
            }
            try subParser.consume()
            try subParser.expect(.rightParen)
            placement = kw == "before" ? .before(sectionKind) : .after(sectionKind)
        }

        var content: [UInt8] = []
        while let bytes = try subParser.takeStringBytes() {
            content.append(contentsOf: bytes)
        }

        if try subParser.peek() != nil {
            throw WatParserError(
                "@custom annotation: unexpected token", location: token.location(in: lexer)
            )
        }

        if name == "name" {
            do throws(WatParserError) {
                try NameSectionCheck.check(content)
            } catch {
                throw WatParserError(error.message, location: token.location(in: lexer))
            }
        }

        return CustomSectionDecl(
            name: name, placement: placement, content: content
        )
    }

    mutating func takeId() throws(WatParserError) -> Name? {
        guard let token = try peek(.id) else { return nil }
        try consume()
        let location = token.location(in: lexer)
        let text = token.text(from: lexer)
        guard text.utf8.count > 1 else {
            throw WatParserError("empty identifier", location: location)
        }
        return Name(value: try Self.canonicalId(text, location: location), location: location)
    }

    /// Spells a quoted identifier such as `$"a\62"` as `$ab`, the same id written without quotes.
    private static func canonicalId(_ text: String, location: Location) throws(WatParserError) -> String {
        guard text.utf8.dropFirst().first == UInt8(ascii: "\"") else { return text }
        var lexer = Lexer(input: String(text.dropFirst()))
        guard let token = try lexer.lex(), case .string(let bytes) = token.kind else {
            throw WatParserError("malformed identifier", location: location)
        }
        guard !bytes.isEmpty else {
            throw WatParserError("empty identifier", location: location)
        }
        let decoded = bytes.withUnsafeBufferPointer { String._tryFromUTF8($0) }
        guard let decoded else {
            throw WatParserError("malformed UTF-8 encoding", location: location)
        }
        return "$" + decoded
    }

    /// Consumes a `(@name "string")` annotation if present.
    /// Returns the annotation's string argument, or nil if no such annotation is next.
    mutating func takeNameAnnotation() throws(WatParserError) -> String? {
        guard let token = try peek(), case .annotation(id: "name", body: let body) = token.kind else {
            return nil
        }
        try consume()
        var subParser = Parser(Lexer(parent: lexer, range: body))
        let name = try subParser.expectString()
        if try subParser.peek() != nil {
            throw WatParserError(
                "@name annotation: unexpected token", location: token.location(in: lexer)
            )
        }
        return name
    }

    /// Consumes a `(@metadata.code.branch_hint "\00")` annotation if present.
    /// Returns the hint byte: 0 for a branch unlikely to be taken, 1 for one likely to be.
    mutating func takeBranchHintAnnotation() throws(WatParserError) -> UInt8? {
        guard let token = try peek(), case .annotation(id: Parser.branchHintAnnotation, body: let body) = token.kind else {
            return nil
        }
        try consume()
        let location = token.location(in: lexer)
        var subParser = Parser(Lexer(parent: lexer, range: body))
        let bytes = try subParser.expectStringBytes()
        guard try subParser.peek() == nil else {
            throw WatParserError("@metadata.code.branch_hint annotation: unexpected token", location: location)
        }
        guard bytes.count == 1, bytes[0] <= 1 else {
            throw WatParserError("@metadata.code.branch_hint annotation: invalid hint", location: location)
        }
        return bytes[0]
    }

    /// Consumes the `(@name "...")` annotation naming the binding just parsed, if there is one.
    /// There may be only one: `what` names the binding in the error for a second.
    mutating func takeBindingNameAnnotation(_ what: String) throws(WatParserError) -> String? {
        let location = lexer.location()
        guard let name = try takeNameAnnotation() else { return nil }
        if try takeNameAnnotation() != nil {
            throw WatParserError("@name annotation: multiple \(what) names", location: location)
        }
        return name
    }

    mutating func skipParenBlock() throws(WatParserError) {
        try lexer.skipBalancedParens()
    }

    /// Raw source representation for binary or quote forms in WAST.
    enum RawSource {
        case binary([UInt8])
        case quote([UInt8])
    }

    /// Parse binary or quote source if present.
    /// Returns nil if the next token is not "binary" or "quote".
    /// Consumes the keyword and string list, but NOT the closing paren.
    mutating func parseBinaryOrQuote() throws(WatParserError) -> RawSource? {
        guard let keyword = try peekKeyword() else { return nil }
        if keyword == "binary" {
            try consume()
            return .binary(try expectStringList())
        } else if keyword == "quote" {
            try consume()
            return .quote(try expectStringList())
        }
        return nil
    }
}

extension Parser {
    /// Parse a list of `(param ...)` clauses with optional names.
    /// The `parseType` closure is called for each type token.
    mutating func parseParamList<T>(
        mayHaveName: Bool,
        parseType: (inout Parser) throws(WatParserError) -> T
    ) throws(WatParserError) -> ([T], [Name?]) {
        let (types, names, _) = try parseParamListWithAnnotations(mayHaveName: mayHaveName, parseType: parseType)
        return (types, names)
    }

    /// ``parseParamList(mayHaveName:parseType:)``, with the `(@name "...")` annotation of each
    /// parameter. A parameter that is named declares one type only.
    mutating func parseParamListWithAnnotations<T>(
        mayHaveName: Bool,
        parseType: (inout Parser) throws(WatParserError) -> T
    ) throws(WatParserError) -> ([T], [Name?], [String?]) {
        var types: [T] = []
        var names: [Name?] = []
        var annotations: [String?] = []
        while try takeParenBlockStart("param") {
            let id = mayHaveName ? try takeId() : nil
            let location = lexer.location()
            let annotation = try takeBindingNameAnnotation("param")
            if annotation != nil, !mayHaveName {
                throw WatParserError("@name annotation: param names not allowed here", location: location)
            }
            if id != nil || annotation != nil {
                types.append(try parseType(&self))
                names.append(id)
                annotations.append(annotation)
                guard try take(.rightParen) else {
                    throw WatParserError("@name annotation: multiple params declared", location: lexer.location())
                }
                continue
            }
            while try !take(.rightParen) {
                let valueType = try parseType(&self)
                types.append(valueType)
                names.append(nil)
                annotations.append(nil)
            }
        }
        return (types, names, annotations)
    }

    /// Parse a list of `(result ...)` clauses.
    /// The `parseType` closure is called for each type token.
    mutating func parseResultList<T>(
        parseType: (inout Parser) throws(WatParserError) -> T
    ) throws(WatParserError) -> [T] {
        var results: [T] = []
        while try takeParenBlockStart("result") {
            while try !take(.rightParen) {
                let valueType = try parseType(&self)
                results.append(valueType)
            }
        }
        return results
    }
}
