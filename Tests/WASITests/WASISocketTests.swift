import Testing
import WasmTypes

@_spi(WASIPlatform) @testable import WASI

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)

    /// `sock_accept`, `sock_recv`, `sock_send` and `sock_shutdown` on sockets the embedder gives
    /// the guest, and `proc_raise`.
    @Suite struct WASISocketTests {
        #if canImport(Glibc)
            static let streamType = CInt(SOCK_STREAM.rawValue)
        #else
            static let streamType = SOCK_STREAM
        #endif

        /// A TCP socket listening on the loopback interface, and a client connected to it.
        struct Connection: ~Copyable {
            let listener: CInt
            let client: CInt

            init() throws {
                let listener = socket(AF_INET, WASISocketTests.streamType, 0)
                try #require(listener >= 0)
                var address = sockaddr_in()
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
                address.sin_port = 0
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let bound = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) }
                }
                try #require(bound == 0)
                try #require(listen(listener, 1) == 0)
                // The port the system chose.
                _ = withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
                }
                let client = socket(AF_INET, WASISocketTests.streamType, 0)
                try #require(client >= 0)
                // The connection completes before it is accepted, in the listen backlog.
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, length) }
                }
                try #require(connected == 0)
                self.listener = listener
                self.client = client
            }

            deinit {
                close(client)
                close(listener)
            }
        }

        private func withSockets(
            _ sockets: [CInt], _ body: (WASIImplementation, TestSupport.TestGuestMemory) throws -> Void
        ) throws {
            let bridge = try WASIBridgeToHost(fileSystem: .host().withPreopenedSockets(sockets))
            try bridge.runAndClose { try body($0.underlying, TestSupport.TestGuestMemory()) }
        }

        private func transmit(_ bytes: [UInt8], on socket: CInt) throws {
            let sent = bytes.withUnsafeBytes { send(socket, $0.baseAddress, $0.count, 0) }
            try #require(sent == bytes.count)
        }

        private func receive(count: Int, from socket: CInt) -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: count)
            let received = buffer.withUnsafeMutableBytes { recv(socket, $0.baseAddress, $0.count, 0) }
            return Array(buffer.prefix(max(received, 0)))
        }

        @Test func aGuestAcceptsReceivesSendsAndShutsDown() throws {
            let connection = try Connection()
            try withSockets([connection.listener]) { wasi, memory in
                // No stdio and no preopened directory: the listener is the first descriptor.
                let accepted = try wasi.sock_accept(fd: 3, flags: [])
                #expect(try wasi.fd_fdstat_get(fileDescriptor: accepted).fsFileType == .SOCKET_STREAM)

                try transmit(Array("ping".utf8), on: connection.client)
                let iovs = try memory.writeIOVecs([[0, 0], [0, 0]])
                let (count, flags) = try wasi.sock_recv(fd: accepted, iovs: iovs, flags: [.RECV_WAITALL], memory: memory)
                #expect(count == 4)
                #expect(flags == [])
                #expect(memory.read(count: 4) == Array("ping".utf8))

                let sent = try wasi.sock_send(fd: accepted, iovs: try memory.writeIOVecs([Array("po".utf8), Array("ng".utf8)]), flags: 0, memory: memory)
                #expect(sent == 4)
                #expect(receive(count: 4, from: connection.client) == Array("pong".utf8))

                // The client sees the end of the stream once the guest stops sending.
                try wasi.sock_shutdown(fd: accepted, how: .WR)
                #expect(receive(count: 1, from: connection.client) == [])
                try wasi.fd_close(fd: accepted)
            }
            // The listener the embedder gave is borrowed: closing the bridge left it open.
            #expect(fcntl(connection.listener, F_GETFD) != -1)
        }

        @Test func peekingLeavesTheDataToReceive() throws {
            var pair: [CInt] = [-1, -1]
            try #require(socketpair(AF_UNIX, Self.streamType, 0, &pair) == 0)
            defer { for end in pair { close(end) } }
            try transmit(Array("abc".utf8), on: pair[1])
            try withSockets([pair[0]]) { wasi, memory in
                for flags: WASIAbi.Riflags in [.RECV_PEEK, []] {
                    let iovs = try memory.writeIOVecs([[0, 0, 0]])
                    let (count, _) = try wasi.sock_recv(fd: 3, iovs: iovs, flags: flags, memory: memory)
                    #expect(count == 3)
                    #expect(memory.read(count: 3) == Array("abc".utf8))
                    // More to receive, so that a peek that took the bytes shows as wrong ones
                    // rather than blocking.
                    try transmit(Array("def".utf8), on: pair[1])
                }
            }
        }

        @Test func aDescriptorThatIsNotASocketFails() throws {
            let directory = try TestSupport.TemporaryDirectory()
            try directory.createFile(at: "a.txt", contents: "hello")
            let bridge = try WASIBridgeToHost(
                fileSystem: .host().withPreopens([.init(guestPath: "/dir", hostPath: directory.path)])
            )
            try bridge.runAndClose { bridge in
                let wasi = bridge.underlying
                let memory = TestSupport.TestGuestMemory()
                let file = try wasi.path_open(
                    dirFd: 3, dirFlags: [], path: "a.txt", oflags: [],
                    fsRightsBase: [.FD_READ, .FD_WRITE], fsRightsInheriting: [], fdflags: [])
                #expect(throws: WASIAbi.Errno.ENOTSOCK) {
                    try wasi.sock_recv(fd: file, iovs: try memory.writeIOVecs([[0]]), flags: [], memory: memory)
                }
                #expect(throws: WASIAbi.Errno.ENOTSOCK) {
                    try wasi.sock_send(fd: file, iovs: try memory.writeIOVecs([[0]]), flags: 0, memory: memory)
                }
                #expect(throws: WASIAbi.Errno.ENOTSOCK) { try wasi.sock_accept(fd: file, flags: []) }
                #expect(throws: WASIAbi.Errno.ENOTSOCK) { try wasi.sock_shutdown(fd: file, how: .RD) }
                // The preopened directory is not a socket either.
                #expect(throws: WASIAbi.Errno.ENOTSOCK) { try wasi.sock_shutdown(fd: 3, how: .RD) }
                #expect(throws: WASIAbi.Errno.EBADF) { try wasi.sock_shutdown(fd: 42, how: .RD) }
            }
        }

        @Test func flagsOutsideTheirSetAreRejected() throws {
            var pair: [CInt] = [-1, -1]
            try #require(socketpair(AF_UNIX, Self.streamType, 0, &pair) == 0)
            defer { for end in pair { close(end) } }
            try withSockets([pair[0]]) { wasi, memory in
                #expect(throws: WASIAbi.Errno.EINVAL) { try wasi.sock_accept(fd: 3, flags: .APPEND) }
                #expect(throws: WASIAbi.Errno.EINVAL) { try wasi.sock_shutdown(fd: 3, how: []) }
                #expect(throws: WASIAbi.Errno.EINVAL) {
                    try wasi.sock_recv(fd: 3, iovs: try memory.writeIOVecs([[0]]), flags: .init(rawValue: 4), memory: memory)
                }
                #expect(throws: WASIAbi.Errno.EINVAL) {
                    try wasi.sock_send(fd: 3, iovs: try memory.writeIOVecs([[0]]), flags: 1, memory: memory)
                }
            }
        }

        @Test func aRaisedSignalTakesItsDefaultAction() throws {
            try withSockets([]) { wasi, _ in
                // NONE, CHLD and WINCH are ignored, STOP has nothing to continue it.
                for signal: UInt32 in [0, 16, 18, 27] {
                    try wasi.proc_raise(signal: signal)
                }
                // TERM ends the guest as a shell reports it.
                #expect(throws: Never.self) {
                    do {
                        try wasi.proc_raise(signal: 15)
                        Issue.record("TERM should end the guest")
                    } catch let exit as WASIExitCode {
                        #expect(exit.code == 128 + 15)
                    }
                }
                #expect(throws: WASIAbi.Errno.EINVAL) { try wasi.proc_raise(signal: 31) }
            }
        }
    }
#endif
