#if ComponentModel
    import WasmParser
    import WasmTypes

    /// Parses a component in the text format: its fields are read, expanded and resolved as
    /// `wast` 244 does, so that ``ComponentEncoder`` writes the bytes `wasm-tools` would.
    public struct ComponentWatParser: ~Copyable {
        let features: WasmFeatureSet

        /// A component, with its fields resolved.
        public struct ComponentDef {
            var id: Name?
            var nameAnnotation: String?
            var fields: [CT.Field]
        }

        /// Parses `(component $id? ...)`.
        consuming func parse(_ parser: inout Parser) throws(WatParserError) -> ComponentDef {
            try parser.expect(.leftParen)
            try parser.expectKeyword("component")
            let id = try parser.takeId()
            return try parseComponentBody(&parser, id: id)
        }

        /// Parses a component once `(component $id?` has been consumed, up to and including its
        /// closing paren.
        consuming func parseComponentBody(_ parser: inout Parser, id: Name?) throws(WatParserError) -> ComponentDef {
            let name = try parser.takeNameAnnotation()
            var textParser = ComponentTextParser(parser, features: features)
            var fields = try textParser.fields()
            parser = textParser.p
            try parser.expect(.rightParen)
            CT.Expander.expand(&fields, gensym: CT.Gensym())
            try CT.Resolver().resolveComponent(id: id, &fields)
            return ComponentDef(id: id, nameAnnotation: name, fields: fields)
        }
    }

    /// Encodes a component parsed by ``ComponentWatParser`` to the binary format.
    public struct ComponentEncoder {
        public init() {}

        public mutating func encode(
            _ component: ComponentWatParser.ComponentDef,
            options: EncodeOptions
        ) throws(WatParserError) -> [UInt8] {
            try CT.BinaryWriter.encode(id: component.id, nameAnnotation: component.nameAnnotation, fields: component.fields, options: options)
        }
    }
#endif
