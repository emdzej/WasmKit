import WASI

package struct WASIConfiguration: Sendable {
    package let arguments: [String]
    package let environment: [String: String]
    package let preopens: [WASIBridgeToHost.Preopen]
    /// Listening sockets for the guest, which the configuration's owner keeps open.
    package let sockets: [CInt]

    package init(
        arguments: [String],
        environment: [String: String],
        preopens: [WASIBridgeToHost.Preopen],
        sockets: [CInt] = []
    ) {
        self.arguments = arguments
        self.environment = environment
        self.preopens = preopens
        self.sockets = sockets
    }
}

extension WASIBridgeToHost {
    package convenience init(configuration: WASIConfiguration) throws {
        try self.init(
            args: configuration.arguments,
            environment: configuration.environment,
            preopens: configuration.preopens,
            sockets: configuration.sockets
        )
    }
}
