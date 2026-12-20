//
//  HTTPServerLimitsTests.swift
//  FlyingFox
//
//  Distributed under the permissive MIT license
//  Get the latest version from here:
//
//  https://github.com/swhitty/FlyingFox
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

@testable import FlyingFox
@testable import FlyingSocks

@testable import FlyingFox
@testable import FlyingSocks
import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#endif

/// A response sent without reading the request body, then `Connection: close`: the
/// client must read it, not lose it to a TCP reset (`HTTPServer.LingeringClose`).
struct HTTPServerLingeringCloseTests {

    private func start(_ config: HTTPServer.Configuration, handler: some HTTPHandler) async throws -> (HTTPServer, UInt16) {
        let server = HTTPServer(config: config, handler: handler)
        Task { _ = try? await server.run() }
        return (server, try await server.waitForListeningPort())
    }

    private func connect(_ port: UInt16) async throws -> AsyncSocket {
        let socket = try await AsyncSocket.connected(to: .inet(ip4: "127.0.0.1", port: port))
#if canImport(Darwin)
        try socket.socket.setValue(true, for: .noSIGPIPE)
#endif
        return socket
    }

    /// Answers 401 and closes without ever reading the body.
    private static let refuse = ClosureHTTPHandler { _ in
        HTTPResponse(statusCode: .unauthorized, headers: [.connection: "close"])
    }

    private static func head(announcing length: Int) -> String {
        "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(length)\r\n\r\n"
    }

    /// Writes `chunk` until the server's end refuses it or `limit` chunks went; true
    /// when it refused.
    private func writeUntilRefused(_ socket: AsyncSocket, chunk: Data, limit: Int, pause: TimeInterval = 0) async throws -> Bool {
        for _ in 0..<limit {
            do {
                try await socket.write(chunk)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return true
            }
            if pause > 0 { try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
        }
        return false
    }

#if canImport(Darwin)
    /// Each row sends the whole request, head and body, and reads until the server ends the
    /// stream, as a client does that waits for a `Connection: close` response to finish. The
    /// response itself arrives before the server closes; what the unread body used to cost is
    /// the reset that followed it, which fails the read that should have seen the end.
    @Test(arguments: [
        ("401 with a 100 byte body", Self.head(announcing: 100), 100),
        ("401 with a 10 KB body", Self.head(announcing: 10_000), 10_000),
        ("401 with a 100 KB body", Self.head(announcing: 100_000), 100_000),
        ("401 with a 900 KB body", Self.head(announcing: 900_000), 900_000),
    ])
    func refusalWithoutReadingTheBody_EndsCleanlyForTheClient(_ name: String, _ head: String, _ bodySize: Int) async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), maximumEagerRequestBodySize: 0, logger: .disabled),
            handler: Self.refuse
        )
        defer { Task { await server.stop() } }

        let result = await Self.exchange(port: port, request: Data(head.utf8) + Data(repeating: 0x61, count: bodySize))
        #expect(result.text.hasPrefix("HTTP/1.1 401"), "\(name): \(result.text)")
        #expect(result.endedCleanly, "\(name): the stream ended in an error, not end-of-stream")
    }

    @Test
    func requestHeadOverTheLimitsWithABodyBehindIt_EndsCleanlyAfter431() async throws {
        let (server, port) = try await start(
            .init(
                address: .inet(port: 0),
                maximumEagerRequestBodySize: 0,
                logger: .disabled,
                requestHeaderLimits: .init(maximumLineLength: 100, maximumCount: 4, timeout: 30)
            ),
            handler: Self.refuse
        )
        defer { Task { await server.stop() } }

        let head = "POST / HTTP/1.1\r\nContent-Length: 100000\r\nX-Long: \(String(repeating: "a", count: 200))\r\n\r\n"
        let result = await Self.exchange(port: port, request: Data(head.utf8) + Data(repeating: 0x61, count: 100_000))
        #expect(result.text.hasPrefix("HTTP/1.1 431"), "\(result.text)")
        #expect(result.endedCleanly)
    }

    /// Connects, sends `request` whole, then reads until the stream ends. `endedCleanly` is
    /// false when the read failed (a reset) instead of returning end-of-stream.
    private static func exchange(port: UInt16, request: Data) async -> (text: String, endedCleanly: Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: blockingExchange(port: port, request: request))
            }
        }
    }

    private static func blockingExchange(port: UInt16, request: Data) -> (text: String, endedCleanly: Bool) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return ("socket failed", false) }
        defer { Darwin.close(descriptor) }
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return ("connect failed", false) }

        var sent = 0
        let bytes = [UInt8](request)
        while sent < bytes.count {
            let written = bytes[sent...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            // A send that fails still leaves the response to be read, if it arrived.
            guard written > 0 else { break }
            sent += written
        }
        var received = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count == 0 { return (String(decoding: received, as: UTF8.self), sent == bytes.count) }
            guard count > 0 else { return (String(decoding: received, as: UTF8.self), false) }
            received.append(contentsOf: buffer[..<count])
        }
    }
#endif

    @Test
    func aSlowSender_IsClosedAtTheTimeBound() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), maximumEagerRequestBodySize: 0, logger: .disabled, lingeringClose: .init(timeout: 0.3, maximumBytes: 1_048_576)),
            handler: Self.refuse
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data(Self.head(announcing: 100_000).utf8))
        #expect(try await withThrowingTimeout(seconds: 5) { try await socket.readResponse() }.statusCode == .unauthorized)

        // One byte at a time, far under the byte bound: only the clock can end it.
        let refused = try await withThrowingTimeout(seconds: 10) {
            try await writeUntilRefused(socket, chunk: Data([0x61]), limit: 200, pause: 0.05)
        }
        #expect(refused)
    }

    @Test
    func aFloodingSender_IsClosedAtTheByteBound() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), maximumEagerRequestBodySize: 0, logger: .disabled, lingeringClose: .init(timeout: 30, maximumBytes: 65_000)),
            handler: Self.refuse
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data(Self.head(announcing: 64 << 20).utf8))
        #expect(try await withThrowingTimeout(seconds: 5) { try await socket.readResponse() }.statusCode == .unauthorized)

        let refused = try await withThrowingTimeout(seconds: 20) {
            try await writeUntilRefused(socket, chunk: Data(repeating: 0x61, count: 1 << 20), limit: 64)
        }
        #expect(refused)
    }

    @Test
    func stoppingTheServer_EndsALingeringConnection() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), maximumEagerRequestBodySize: 0, logger: .disabled, lingeringClose: .init(timeout: 60, maximumBytes: 1_048_576)),
            handler: Self.refuse
        )

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data(Self.head(announcing: 100_000).utf8))
        #expect(try await withThrowingTimeout(seconds: 5) { try await socket.readResponse() }.statusCode == .unauthorized)

        await withThrowingTimeoutOrFail(seconds: 10) { await server.stop() }
        let refused = try await withThrowingTimeout(seconds: 10) {
            try await writeUntilRefused(socket, chunk: Data([0x61]), limit: 200, pause: 0.05)
        }
        #expect(refused)
    }

    @Test(arguments: [
        ("a zero timeout", HTTPServer.LingeringClose(timeout: 0)),
        ("a negative timeout", HTTPServer.LingeringClose(timeout: -1)),
        ("a timeout that is not a number", HTTPServer.LingeringClose(timeout: .nan)),
        ("an infinite timeout", HTTPServer.LingeringClose(timeout: .infinity)),
        ("a timeout past the longest", HTTPServer.LingeringClose(timeout: 1e12)),
        ("no bytes", HTTPServer.LingeringClose(maximumBytes: 0)),
    ])
    func anUnusableBound_ClosesAtOnce(_ name: String, _ linger: HTTPServer.LingeringClose) async throws {
        let closed = AsyncStream.makeStream(of: Void.self)
        let (server, port) = try await start(
            .init(
                address: .inet(port: 0),
                maximumEagerRequestBodySize: 0,
                logger: ConnectionCloseLogger(closed.continuation),
                lingeringClose: linger
            ),
            handler: Self.refuse
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data(Self.head(announcing: 100_000).utf8))
        // The client keeps its end open: only closing without lingering ends the connection.
        let didClose = try await withThrowingTimeout(seconds: 10) {
            for await _ in closed.stream { return true }
            return false
        }
        #expect(didClose, "\(name)")
    }

    @Test
    func aClientThatClosesItsEnd_EndsTheLingerAtOnce() async throws {
        let closed = AsyncStream.makeStream(of: Void.self)
        let logger = ConnectionCloseLogger(closed.continuation)
        let (server, port) = try await start(
            .init(
                address: .inet(port: 0),
                maximumEagerRequestBodySize: 0,
                logger: logger,
                lingeringClose: .init(timeout: 60, maximumBytes: 1_048_576)
            ),
            handler: Self.refuse
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data(Self.head(announcing: 100).utf8))
        #expect(try await withThrowingTimeout(seconds: 5) { try await socket.readResponse() }.statusCode == .unauthorized)
        // The connection is still held while the client has not closed its end.
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!logger.hasClosed)
        try socket.socket.shutdownWrite()

        // The server's linger ends at our end-of-stream, not at its 60 s bound: it logs the
        // connection closed.
        let didClose = try await withThrowingTimeout(seconds: 10) {
            for await _ in closed.stream { return true }
            return false
        }
        #expect(didClose)
    }
}

/// Yields once when the server logs a connection closed.
private final class ConnectionCloseLogger: Logging, Sendable {
    let closed: AsyncStream<Void>.Continuation
    private let didClose = Mutex(false)

    init(_ closed: AsyncStream<Void>.Continuation) { self.closed = closed }

    var hasClosed: Bool { didClose.withLock { $0 } }

    func logDebug(_ debug: @autoclosure () -> String) {}
    func logWarning(_ warning: @autoclosure () -> String) {}
    func logError(_ error: @autoclosure () -> String) {}
    func logCritical(_ critical: @autoclosure () -> String) {}
    func logInfo(_ info: @autoclosure () -> String) {
        if info().hasSuffix("close connection") {
            didClose.withLock { $0 = true }
            closed.yield()
        }
    }
}

private func withThrowingTimeoutOrFail(seconds: TimeInterval, _ body: @escaping @Sendable () async -> Void) async {
    do {
        try await withThrowingTimeout(seconds: seconds) { await body() }
    } catch {
        Issue.record("timed out: \(error)")
    }
}
