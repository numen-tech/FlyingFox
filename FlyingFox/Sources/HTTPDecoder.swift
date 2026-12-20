//
//  HTTPDecoder.swift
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

struct HTTPDecoder {

    var sharedRequestBufferSize: Int
    var sharedRequestReplaySize: Int
    var maximumEagerRequestBodySize: Int? = nil
    var requestHeaderLimits: HTTPServer.RequestHeaderLimits? = nil

    func decodeRequest(from bytes: some AsyncBufferedSequence<UInt8>) async throws -> HTTPRequest {
        try await decodeRequest(from: bytes, progress: nil)
    }

    func decodeRequest(
        from bytes: some AsyncBufferedSequence<UInt8>,
        progress: RequestHeadProgress?
    ) async throws -> HTTPRequest {
        let (status, headers) = try await readRequestHead(from: bytes, progress: progress)
        if let progress, !progress.markHeadComplete() {
            throw CancellationError()
        }
        let comps = status
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard comps.count == 3 else {
            throw Error("No HTTP Method")
        }

        let method = HTTPMethod(String(comps[0]))
        let version = HTTPVersion(String(comps[2]))
        let target = makeTarget(from: comps[1])
        let body = try await readBody(
            from: bytes,
            contentLength: try singleValue(of: .contentLength, in: headers),
            transferEncoding: headers[.transferEncoding],
            maximumEagerBodySize: maximumEagerRequestBodySize ?? sharedRequestBufferSize
        )

        return HTTPRequest(
            method: method,
            version: version,
            target: target,
            headers: headers,
            body: body
        )
    }

    /// The request line and every header field, each value kept (a repeated field
    /// keeps all its values, e.g. two `Host` lines). With `requestHeaderLimits`,
    /// a line or the field count over its limit throws `HeaderLimitError`.
    func readRequestHead(
        from bytes: some AsyncBufferedSequence<UInt8>,
        progress: RequestHeadProgress?
    ) async throws -> (requestLine: String, headers: HTTPHeaders) {
        guard let limits = requestHeaderLimits else {
            let status = try await bytes.lines.takeNext()
            progress?.markStarted()
            return (status, try await readHeaders(from: bytes))
        }
        var iterator = bytes.makeAsyncIterator()
        guard let status = try await Self.readLine(
            from: &iterator,
            maximumLength: limits.maximumLineLength,
            progress: progress
        ) else {
            throw SequenceTerminationError()
        }
        var headers = HTTPHeaders()
        var count = 0
        while let line = try await Self.readLine(
            from: &iterator,
            maximumLength: limits.maximumLineLength,
            progress: progress
        ), !line.isEmpty {
            count += 1
            guard count <= limits.maximumCount else {
                throw HeaderLimitError()
            }
            if let (header, value) = readHeader(from: line) {
                headers.addValue(value, for: header)
            }
        }
        return (status, headers)
    }

    /// One line without its `\r\n` / `\n`, `nil` at the end of the stream.
    private static func readLine<I: AsyncIteratorProtocol>(
        from iterator: inout I,
        maximumLength: Int,
        progress: RequestHeadProgress?
    ) async throws -> String? where I.Element == UInt8 {
        var buffer = [UInt8]()
        while let byte = try await iterator.next() {
            progress?.markStarted()
            if byte == UInt8(ascii: "\n") {
                if buffer.last == UInt8(ascii: "\r") {
                    buffer.removeLast()
                }
                guard let line = String(bytes: buffer, encoding: .utf8) else {
                    throw AsyncSequenceError("Invalid String Conversion")
                }
                return line
            }
            buffer.append(byte)
            guard buffer.count <= maximumLength else {
                throw HeaderLimitError()
            }
        }
        guard !buffer.isEmpty else { return nil }
        throw SocketError.disconnected
    }

    /// The one value of a framing header. RFC 9112 §6.3 #5: differing repeated
    /// `Content-Length` values are an unrecoverable framing error.
    private func singleValue(of header: HTTPHeader, in headers: HTTPHeaders) throws -> String? {
        let values = Set(headers.values(for: header))
        guard values.count <= 1 else {
            throw Error("Conflicting \(header.rawValue) values")
        }
        return values.first
    }

    func decodeResponse(from bytes: some AsyncBufferedSequence<UInt8>) async throws -> HTTPResponse {
        let comps = try await bytes.lines.takeNext()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard comps.count == 3,
              let code = Int(comps[1]) else {
            throw Error("Invalid Status Line")
        }

        let version = HTTPVersion(String(comps[0]))
        let statusCode = HTTPStatusCode(code, phrase: String(comps[2]))

        let headers = try await readHeaders(from: bytes)
        let body = try await readBody(
            from: bytes,
            contentLength: headers[.contentLength],
            transferEncoding: headers[.transferEncoding]
        )

        return HTTPResponse(
            version: version,
            statusCode: statusCode,
            headers: headers,
            body: try await body.get()
        )
    }

    func readComponents(from target: String) -> (path: String, query: [HTTPRequest.QueryItem]) {
        makeComponents(from: makeTarget(from: target))
    }

    func makeTarget(from target: some StringProtocol) -> HTTPRequest.Target {
        let comps = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = comps.first ?? ""
        let query = comps.count > 1 ? comps[1] : ""
        return HTTPRequest.Target(
            path: String(path),
            query: String(query)
        )
    }

    func makeComponents(from target: HTTPRequest.Target) -> (path: String, query: [HTTPRequest.QueryItem]) {
        makeComponents(from: URLComponents(string: target.rawValue))
    }

    func makeComponents(from comps: URLComponents?) -> (path: String, query: [HTTPRequest.QueryItem]) {
        let path = (comps?.percentEncodedPath).flatMap(HTTPDecoder.standardizePath) ?? ""
        let query = comps?.queryItems?.map {
            HTTPRequest.QueryItem(name: $0.name, value: $0.value ?? "")
        }
        return (path, query ?? [])
    }

    @Sendable
    func readHeader(from line: String) -> (header: HTTPHeader, value: String)? {
        let comps = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
        guard comps.count > 1 else { return nil }
        let name = comps[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = comps[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return (HTTPHeader(name), value)
    }

    func readHeaders(from bytes: some AsyncBufferedSequence<UInt8>) async throws -> HTTPHeaders {
        try await bytes
            .lines
            .prefix { $0 != "\r" && $0 != "" }
            .compactMap(readHeader)
            .reduce(into: HTTPHeaders()) { $0.addValue($1.value, for: $1.header) }
    }

    func readBody(
        from bytes: some AsyncBufferedSequence<UInt8>,
        contentLength: String?,
        transferEncoding: String?
    ) async throws -> HTTPBodySequence {
        // Response decoding and direct callers retain the legacy eager-body
        // threshold. Only request decoding consults maximumEagerRequestBodySize.
        try await readBody(
            from: bytes,
            contentLength: contentLength,
            transferEncoding: transferEncoding,
            maximumEagerBodySize: sharedRequestBufferSize
        )
    }

    private func readBody(
        from bytes: some AsyncBufferedSequence<UInt8>,
        contentLength: String?,
        transferEncoding: String?,
        maximumEagerBodySize: Int
    ) async throws -> HTTPBodySequence {
        guard sharedRequestBufferSize > 0 else {
            throw SocketError.disconnected
        }

        // RFC 9112 §6.1 — reject simultaneous Content-Length and Transfer-Encoding.
        if transferEncoding != nil && contentLength != nil {
            throw Error("Content-Length and Transfer-Encoding cannot both be present")
        }

        // RFC 9112 §6.3 #3 — Transfer-Encoding takes precedence. §6.1 requires
        // `chunked` to be the final coding when present; only `chunked` is supported here.
        if let transferEncoding {
            let tokens = transferEncoding
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard tokens.last == "chunked" else {
                throw Error("Unsupported Transfer-Encoding: \(transferEncoding)")
            }
            return HTTPBodySequence(
                chunked: bytes,
                suggestedBufferSize: sharedRequestBufferSize
            )
        }

        // RFC 9112 §6.3 #5 — invalid Content-Length is an unrecoverable framing error.
        let length: Int
        if let contentLength {
            guard let parsed = Int(contentLength), parsed >= 0 else {
                throw Error("Invalid Content-Length: \(contentLength)")
            }
            length = parsed
        } else {
            length = 0
        }

        if length <= maximumEagerBodySize {
            return try await HTTPBodySequence(data: readData(from: bytes, length: length), suggestedBufferSize: length)
        } else if length <= sharedRequestReplaySize {
            return HTTPBodySequence(shared: bytes, count: length, suggestedBufferSize: sharedRequestBufferSize)
        } else {
            let prefix = AsyncBufferedPrefixSequence(base: bytes, count: length)
            return HTTPBodySequence(from: prefix, count: length, suggestedBufferSize: sharedRequestBufferSize)
        }
    }

    private func readData(from bytes: some AsyncBufferedSequence<UInt8>, length: Int) async throws -> Data {
        var iterator = bytes.makeAsyncIterator()
        guard let buffer = try await iterator.nextBuffer(count: length),
              buffer.count == length else {
            throw SocketError.disconnected
        }
        return Data(buffer)
    }
}

extension HTTPDecoder {

    init() {
        self.init(sharedRequestBufferSize: 128, sharedRequestReplaySize: 1024)
    }

    struct Error: LocalizedError {
        var errorDescription: String?

        init(_ description: String) {
            self.errorDescription = description
        }
    }

    /// A request line or header field over `RequestHeaderLimits` (answered 431).
    struct HeaderLimitError: LocalizedError {
        var errorDescription: String? { "Request header fields too large" }
    }

    /// The request line and headers did not arrive within `RequestHeaderLimits.timeout`
    /// (answered 408 when part of the request had arrived).
    struct HeaderTimeoutError: LocalizedError {
        var receivedBytes: Bool
        var errorDescription: String? { "Request header timeout" }
    }
}

/// Whether any byte of a request head has arrived, and whether its deadline fired.
final class RequestHeadProgress: Sendable {
    private let state = Mutex((started: false, completed: false, expired: false))

    var hasStarted: Bool { state.withLock { $0.started } }
    var hasExpired: Bool { state.withLock { $0.expired } }

    func markStarted() { state.withLock { $0.started = true } }

    /// The head is in; `false` when its deadline fired first.
    func markHeadComplete() -> Bool {
        state.withLock {
            guard !$0.expired else { return false }
            $0.completed = true
            return true
        }
    }

    /// The deadline fired; `false` when the head was already in.
    func expireIfHeadIncomplete() -> Bool {
        state.withLock {
            guard !$0.completed else { return false }
            $0.expired = true
            return true
        }
    }
}

extension AsyncSequence where Element == UInt8 {

    // some AsyncSequence<String>
    var lines: AsyncThrowingMapSequence<CollectUntil<Self>, String> {
        collectStrings(separatedBy: "\n")
    }
}
