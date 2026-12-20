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
import Foundation
import Testing

/// Connection and request-head limits, the accepted socket on the request, the
/// listening-socket hook, repeated header fields and routes that match any method.
struct HTTPServerLimitsTests {

    private func start(_ config: HTTPServer.Configuration, handler: some HTTPHandler) async throws -> (HTTPServer, UInt16) {
        let server = HTTPServer(config: config, handler: handler)
        Task { _ = try? await server.run() }
        return (server, try await server.waitForListeningPort())
    }

    private func connect(_ port: UInt16) async throws -> AsyncSocket {
        try await AsyncSocket.connected(to: .inet(ip4: "127.0.0.1", port: port))
    }

    private static let ok = ClosureHTTPHandler { _ in HTTPResponse(statusCode: .ok) }

    @Test
    func connectionOverTheLimit_IsClosedBeforeItIsRead() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), logger: .disabled, maximumConnections: 1),
            handler: Self.ok
        )
        defer { Task { await server.stop() } }

        let first = try await connect(port)
        defer { try? first.close() }
        try await first.writeRequest(.make("/", headers: [.connection: "keep-alive"]))
        #expect(try await first.readResponse().statusCode == .ok)

        let second = try await connect(port)
        defer { try? second.close() }
        try? await second.writeRequest(.make("/"))
        await #expect(throws: (any Error).self) {
            try await withThrowingTimeout(seconds: 2) {
                _ = try await second.readResponse()
            }
        }

        // The first connection still works; closing it frees its place.
        try await first.writeRequest(.make("/", headers: [.connection: "close"]))
        #expect(try await first.readResponse().statusCode == .ok)
        // The server lingers on a closed connection until the client closes its end, and the
        // connection keeps its place meanwhile.
        try? first.close()
        #expect(try await statusOnceAdmitted(port) == .ok)
    }

    /// The server sees the first connection's end asynchronously: retry until a
    /// request on a new connection is answered.
    private func statusOnceAdmitted(_ port: UInt16) async throws -> HTTPStatusCode? {
        for _ in 0..<50 {
            let socket = try await connect(port)
            defer { try? socket.close() }
            try? await socket.writeRequest(.make("/", headers: [.connection: "close"]))
            if let response = try? await withThrowingTimeout(seconds: 0.5, body: { try await socket.readResponse() }) {
                return response.statusCode
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    @Test(arguments: [
        ("a header line over the limit", "GET / HTTP/1.1\r\nX-Long: \(String(repeating: "a", count: 200))\r\n\r\n"),
        ("a request line over the limit", "GET /\(String(repeating: "a", count: 200)) HTTP/1.1\r\n\r\n"),
        ("too many header fields", "GET / HTTP/1.1\r\n" + (0..<5).map { "X-\($0): 1\r\n" }.joined() + "\r\n"),
    ])
    func requestHeadOverTheLimits_Returns431AndCloses(_ name: String, _ request: String) async throws {
        let (server, port) = try await start(
            .init(
                address: .inet(port: 0),
                logger: .disabled,
                requestHeaderLimits: .init(maximumLineLength: 100, maximumCount: 4, timeout: 30)
            ),
            handler: Self.ok
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data(request.utf8))
        let response = try await withThrowingTimeout(seconds: 2) { try await socket.readResponse() }
        #expect(response.statusCode == .requestHeaderFieldsTooLarge, "\(name)")
        #expect(response.headers[.connection] == "close", "\(name)")
    }

    @Test
    func requestHeadWithinTheLimits_IsAnswered() async throws {
        let (server, port) = try await start(
            .init(
                address: .inet(port: 0),
                logger: .disabled,
                requestHeaderLimits: .init(maximumLineLength: 100, maximumCount: 4, timeout: 30)
            ),
            handler: Self.ok
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data("GET / HTTP/1.1\r\nHost: localhost\r\nX-1: 1\r\nX-2: 2\r\nX-3: 3\r\n\r\n".utf8))
        #expect(try await socket.readResponse().statusCode == .ok)
    }

    @Test
    func partialRequestHeadPastItsDeadline_Returns408() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), logger: .disabled, requestHeaderLimits: .init(timeout: 0.2)),
            handler: Self.ok
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data("GET / HTTP/1.1\r\nHost: loc".utf8))
        let response = try await withThrowingTimeout(seconds: 3) { try await socket.readResponse() }
        #expect(response.statusCode == .requestTimeout)
        #expect(response.headers[.connection] == "close")
    }

    @Test
    func idleConnectionPastTheDeadline_IsClosedWithoutAnAnswer() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), logger: .disabled, requestHeaderLimits: .init(timeout: 0.2)),
            handler: Self.ok
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        await #expect(throws: SocketError.disconnected) {
            try await withThrowingTimeout(seconds: 3) {
                _ = try await socket.read(atMost: 1)
            }
        }
    }

    @Test
    func theBodyIsNotTimedByTheHeadDeadline() async throws {
        let (server, port) = try await start(
            .init(
                address: .inet(port: 0),
                maximumEagerRequestBodySize: 0,
                logger: .disabled,
                requestHeaderLimits: .init(timeout: 0.2)
            ),
            handler: ClosureHTTPHandler { request in
                HTTPResponse(statusCode: .ok, body: try await request.bodyData)
            }
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data("POST / HTTP/1.1\r\nContent-Length: 4\r\n\r\nab".utf8))
        try await Task.sleep(nanoseconds: 500_000_000)
        try await socket.write(Data("cd".utf8))
        let response = try await withThrowingTimeout(seconds: 3) { try await socket.readResponse() }
        #expect(response.statusCode == .ok)
        #expect(try await response.bodyString == "abcd")
    }

    @Test
    func theRequestCarriesItsAcceptedSocket() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), logger: .disabled),
            handler: ClosureHTTPHandler { request in
                guard case let .ip4(_, port)? = try request.connectionSocket?.sockname() else {
                    return HTTPResponse(statusCode: .internalServerError)
                }
                return HTTPResponse(statusCode: .ok, body: Data("\(port)".utf8))
            }
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.writeRequest(.make("/"))
        let response = try await socket.readResponse()
        #expect(response.statusCode == .ok)
        #expect(try await response.bodyString == "\(port)")
    }

    @Test
    func theListeningSocketHook_RunsBeforeBindAndCanRefuse() async throws {
        let seen = Mutex<Int32?>(nil)
        let server = HTTPServer(
            config: .init(
                address: .inet(port: 0),
                logger: .disabled,
                prepareListeningSocket: { socket in
                    try socket.setValue(65_536, for: .receiveBufferSize)
                    seen.withLock { $0 = try? socket.getValue(for: .receiveBufferSize) }
                }
            ),
            handler: Self.ok
        )
        Task { _ = try? await server.run() }
        _ = try await server.waitForListeningPort()
        await server.stop()
        #expect(seen.withLock { $0 } != nil)

        struct Refused: Error {}
        let refusing = HTTPServer(
            config: .init(address: .inet(port: 0), logger: .disabled, prepareListeningSocket: { _ in throw Refused() }),
            handler: Self.ok
        )
        await #expect(throws: Refused.self) {
            try await refusing.run()
        }
    }

    @Test
    func repeatedHostFieldsAndTheTargetAreKept() async throws {
        let request = try await HTTPDecoder.make().decodeRequest(
            from: ConsumingAsyncSequence(Data(
                "GET http://example.com/fish?q=1 HTTP/1.1\r\nHost: a.example\r\nHost: b.example\r\nAccept: x\r\nAccept: y\r\n\r\n".utf8
            ))
        )
        #expect(request.headers.values(for: .host) == ["a.example", "b.example"])
        #expect(request.headers[HTTPHeader("Accept")] == "x, y")
        #expect(request.target.rawValue == "http://example.com/fish?q=1")
        #expect(request.path == "/fish")
    }

    @Test
    func conflictingContentLengths_AreAFramingError() async throws {
        await #expect(throws: (any Error).self) {
            _ = try await HTTPDecoder.make().decodeRequest(
                from: ConsumingAsyncSequence(Data(
                    "POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab".utf8
                ))
            )
        }
        let repeated = try await HTTPDecoder.make().decodeRequest(
            from: ConsumingAsyncSequence(Data("POST / HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\nab".utf8))
        )
        #expect(try await repeated.bodyData == Data("ab".utf8))
    }

    @Test(arguments: [
        ("*", "PROPFIND", true),
        ("/fish", "QUERY", true),
        ("*", "GET", true),
        ("GET /fish", "QUERY", false),
        ("GET,POST /fish", "PROPFIND", false),
        ("GET /fish", "GET", true),
    ])
    func routesWithoutAMethod_MatchAnyMethod(_ route: String, _ method: String, _ matches: Bool) async {
        let matched = await HTTPRoute(route) ~= HTTPRequest.make(method: HTTPMethod(method), "/fish")
        #expect(matched == matches, "\(route) \(method)")
    }

    @Test
    func anExtensionMethod_ReachesTheCatchAllHandler() async throws {
        let (server, port) = try await start(
            .init(address: .inet(port: 0), logger: .disabled),
            handler: ClosureHTTPHandler { request in
                HTTPResponse(statusCode: .ok, body: Data(request.method.rawValue.utf8))
            }
        )
        defer { Task { await server.stop() } }

        let socket = try await connect(port)
        defer { try? socket.close() }
        try await socket.write(Data("PROPFIND /fish HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        let response = try await socket.readResponse()
        #expect(response.statusCode == .ok)
        #expect(try await response.bodyString == "PROPFIND")
    }
}
