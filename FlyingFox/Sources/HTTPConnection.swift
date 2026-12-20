//
//  HTTPConnection.swift
//  FlyingFox
//
//  Created by Simon Whitty on 13/02/2022.
//  Copyright © 2022 Simon Whitty. All rights reserved.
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

import FlyingSocks
import Foundation

struct HTTPConnection: Sendable {

    let hostname: String
    private let socket: AsyncSocket
    private let bytes: AsyncBufferingSequence<AsyncSocketReadSequence>
    private let decoder: HTTPDecoder
    private let logger: any Logging
    let requests: HTTPRequestSequence<AsyncBufferingSequence<AsyncSocketReadSequence>>

    init(socket: AsyncSocket, decoder: HTTPDecoder, logger: some Logging) {
        self.socket = socket
        self.decoder = decoder
        self.logger = logger

        // Wrap socket.bytes once per connection so header parsing, body
        // reading, and any subsequent protocol upgrade all share a single
        // 4 KB read buffer. Without this, the HTTP decoder pulls one byte
        // per syscall through `iterator.next()` while parsing the status
        // line and headers.
        let bytes = AsyncBufferingSequence(socket.bytes)
        let (peer, identifier) = HTTPConnection.makeIdentifier(from: socket.socket)
        self.hostname = identifier
        self.bytes = bytes
        self.requests = HTTPRequestSequence(
            bytes: bytes,
            decoder: decoder,
            remoteAddress: peer,
            socket: socket.socket
        )
    }

    func complete() async {
        await requests.complete()
    }

    func sendResponse(_ response: HTTPResponse) async throws {
        var response = response
        // RFC 9110 §6.6.1: an origin server with a clock MUST send Date on
        // 2xx/3xx/4xx responses and MAY on 1xx/5xx; handler-supplied values win.
        if response.headers[.date] == nil {
            response.headers[.date] = HTTPDate.string(from: Date())
        }
        let header = HTTPEncoder.encodeResponseHeader(response)

        switch response.payload {
        case .httpBody(let sequence):
            try await socket.write(header)
            var sent = 0
            for try await chunk in sequence {
                do {
                    try await socket.write(chunk)
                    sent += chunk.count
                } catch {
                    let total = sequence.count.map(String.init) ?? "unknown"
                    throw Error("\(error.localizedDescription), sent: \(sent)/\(total).")
                }
            }
        case .webSocket(let handler):
            try await switchToWebSocket(with: handler, response: header)
        }
    }

    func switchToWebSocket(with handler: some WSHandler, response: Data) async throws {
        // Reuse the connection-wide buffered stream so any bytes already
        // pulled past the upgrade request remain available to the WS framer.
        // Client frames must be masked (RFC 6455 §5.1); an unmasked frame
        // fails the stream. MessageFrameWSHandler responds with a 1002 close
        // frame; custom handlers own their error handling.
        let client = AsyncThrowingStream.decodingClientFrames(from: bytes)
        let server = try await handler.makeFrames(for: client)
        try await socket.write(response)
        logger.logSwitchProtocol(self, to: "websocket")
        await requests.complete()
        for await frame in server {
            try await socket.write(WSFrameEncoder.encodeFrame(frame))
        }
    }

    func close() throws {
        try socket.close()
    }

    /// Closes the connection after a lingering close (`HTTPServer.LingeringClose`):
    /// shuts down the sending half, then reads and discards the client's remaining
    /// input until it closes, `linger.timeout` seconds pass or `linger.maximumBytes`
    /// have been read, and closes the socket. With `nil`, or when the task is
    /// cancelled (the server is stopping), the socket is closed at once.
    func close(lingering linger: HTTPServer.LingeringClose?) async {
        defer { try? close() }
        // A bound that is not a positive, representable time or size closes at once.
        guard let linger, !Task.isCancelled,
              linger.timeout.isFinite, linger.timeout > 0, linger.timeout <= HTTPServer.LingeringClose.longestTimeout,
              linger.maximumBytes > 0 else { return }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(linger.timeout * 1_000_000_000)
        // Fails when the peer has already gone; reading then ends at once.
        try? socket.socket.shutdownWrite()
        let socket = self.socket
        try? await withThrowingTimeout(seconds: linger.timeout) {
            var discarded = 0
            // A read that has data does not suspend, so the clock is checked here as well as
            // by the timeout's cancellation.
            while discarded < linger.maximumBytes, DispatchTime.now().uptimeNanoseconds < deadline {
                // A read ends with `disconnected` at end-of-stream or a reset, and with a
                // cancellation error at the deadline.
                discarded += try await socket.read(atMost: min(4_096, linger.maximumBytes - discarded)).count
            }
        }
    }

    struct Error: LocalizedError {
        var errorDescription: String?

        init(_ description: String) {
            self.errorDescription = description
        }
    }
}

extension HTTPConnection: Hashable {

    static func == (lhs: HTTPConnection, rhs: HTTPConnection) -> Bool {
        lhs.socket.socket.file == rhs.socket.socket.file
    }

    func hash(into hasher: inout Hasher) {
        socket.socket.file.hash(into: &hasher)
    }
}

actor HTTPRequestSequence<S: AsyncBufferedSequence & Sendable>: AsyncSequence, AsyncIteratorProtocol where S.Element == UInt8 {
    typealias Element = HTTPRequest
    private let bytes: S
    private let remoteAddress: HTTPRequest.Address?
    private let decoder: HTTPDecoder

    private var isComplete: Bool
    private var task: Task<Element, any Error>?

    private let socket: Socket?

    init(bytes: S, decoder: HTTPDecoder, remoteAddress: Socket.Address?, socket: Socket? = nil) {
        self.bytes = bytes
        self.decoder = decoder
        self.remoteAddress = remoteAddress.map(HTTPRequest.Address.make)
        self.socket = socket
        self.isComplete = false
    }

    fileprivate func complete() {
        isComplete = true
        task?.cancel()
    }

    nonisolated func makeAsyncIterator() -> HTTPRequestSequence { self }

    func next() async throws -> HTTPRequest? {
        guard !isComplete else { return nil }

        let progress = RequestHeadProgress()
        do {
            let task = Task { [decoder, bytes] in try await decoder.decodeRequest(from: bytes, progress: progress) }
            self.task = task
            defer { self.task = nil }
            let deadline = startHeaderDeadline(for: task, progress: progress)
            defer { deadline?.cancel() }
            var request = try await task.getValue(cancelling: .whenParentIsCancelled)
            request.remoteAddress = remoteAddress
            request.connectionSocket = socket
            if !request.shouldKeepAlive {
                isComplete = true
            }
            return request
        } catch where progress.hasExpired {
            isComplete = true
            throw HTTPDecoder.HeaderTimeoutError(receivedBytes: progress.hasStarted)
        } catch SocketError.disconnected, is SequenceTerminationError {
            return nil
        } catch {
            throw error
        }
    }

    /// Cancels the decode when the request line and headers are not in within
    /// `RequestHeaderLimits.timeout`; the body is not timed here.
    private func startHeaderDeadline(
        for task: Task<Element, any Error>,
        progress: RequestHeadProgress
    ) -> Task<Void, Never>? {
        guard let timeout = decoder.requestHeaderLimits?.timeout else { return nil }
        return Task {
            try? await Task.sleep(nanoseconds: UInt64(Swift.max(timeout, 0) * 1_000_000_000))
            guard !Task.isCancelled, progress.expireIfHeadIncomplete() else { return }
            task.cancel()
        }
    }
}

extension HTTPConnection {

    static func makeIdentifier(from socket: Socket) -> (address: Socket.Address?, identifier: String) {
        guard let peer = try? socket.remotePeer() else {
            return (nil, "unknown")
        }

        if case .unix = peer, let unixAddress = try? socket.sockname() {
            return (peer, makeIdentifier(from: unixAddress))
        } else {
            return (peer, makeIdentifier(from: peer))
        }
    }

    static func makeIdentifier(from peer: Socket.Address) -> String {
        switch peer {
        case .ip4(let address, port: _):
            return address
        case .ip6(let address, port: _):
            return address
        case .unix(let path):
            return path
        }
    }
}
