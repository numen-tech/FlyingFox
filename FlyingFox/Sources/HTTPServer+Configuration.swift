//
//  HTTPServer+Configuration.swift
//  FlyingFox
//
//  Created by Simon Whitty on 06/08/2024.
//  Copyright © 2024 Simon Whitty. All rights reserved.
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

import Foundation
import FlyingSocks

public extension HTTPServer {

    struct Configuration: Sendable {
        public var address: any SocketAddress
        public var timeout: TimeInterval
        public var sharedRequestBufferSize: Int
        /// Largest request body read before the request reaches its handler.
        /// `nil` preserves the legacy `sharedRequestBufferSize` threshold; `0`
        /// exposes every positive `Content-Length` as a lazy body sequence.
        public var maximumEagerRequestBodySize: Int?
        public var sharedRequestReplaySize: Int
        public var pool: any AsyncSocketPool
        public var logger: any Logging
        /// Most connections open at once. A connection accepted over the limit is
        /// closed at once, before any byte of it is read. `nil` is unlimited.
        public var maximumConnections: Int?
        /// Limits on the request line and header section, checked as they arrive.
        /// `nil` keeps the legacy unlimited reading.
        public var requestHeaderLimits: RequestHeaderLimits?
        /// Called with the listening socket after the server's own options are set
        /// and before it is bound, e.g. to scope it to one interface (`IP_BOUND_IF`).
        public var prepareListeningSocket: (@Sendable (Socket) throws -> Void)?

        public init(address: some SocketAddress,
                    timeout: TimeInterval = 15,
                    sharedRequestBufferSize: Int = 4_096,
                    maximumEagerRequestBodySize: Int? = nil,
                    sharedRequestReplaySize: Int = 2_097_152,
                    pool: any AsyncSocketPool = HTTPServer.defaultPool(),
                    logger: any Logging = HTTPServer.defaultLogger(),
                    maximumConnections: Int? = nil,
                    requestHeaderLimits: RequestHeaderLimits? = nil,
                    prepareListeningSocket: (@Sendable (Socket) throws -> Void)? = nil) {
            self.address = address
            self.timeout = timeout
            self.sharedRequestBufferSize = sharedRequestBufferSize
            self.maximumEagerRequestBodySize = maximumEagerRequestBodySize
            self.sharedRequestReplaySize = sharedRequestReplaySize
            self.pool = pool
            self.logger = logger
            self.maximumConnections = maximumConnections
            self.requestHeaderLimits = requestHeaderLimits
            self.prepareListeningSocket = prepareListeningSocket
        }
    }

    /// Limits on the request line and header section of each request.
    ///
    /// A line over `maximumLineLength` bytes or more than `maximumCount` header
    /// fields is answered `431 Request Header Fields Too Large`; a request line and
    /// headers not complete within `timeout` seconds of the server starting to wait
    /// for them is answered `408 Request Timeout` (or closed without an answer when
    /// no byte of the request has arrived, an idle keep-alive connection). The
    /// connection is closed after either answer.
    struct RequestHeaderLimits: Sendable, Equatable {
        public var maximumLineLength: Int
        public var maximumCount: Int
        public var timeout: TimeInterval

        public init(maximumLineLength: Int = 16_384, maximumCount: Int = 100, timeout: TimeInterval = 30) {
            self.maximumLineLength = maximumLineLength
            self.maximumCount = maximumCount
            self.timeout = timeout
        }
    }
}

extension HTTPServer.Configuration {

    init(port: UInt16,
         timeout: TimeInterval = 15,
         logger: any Logging = HTTPServer.defaultLogger()
    ) {
#if canImport(WinSDK)
        let address = sockaddr_in.inet(port: port)
#else
        let address = sockaddr_in6.inet6(port: port)
#endif
        self.init(
            address: address,
            timeout: timeout,
            logger: logger
        )
    }
}
