//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerizationError
import Foundation
import Logging
import Testing

@testable import ContainerXPC

struct XPCServerTests {
    @Test
    func unknownRouteFails() async throws {
        nonisolated(unsafe) let listener = xpc_connection_create(nil, nil)
        let server = XPCServer(connection: listener, routes: [:], log: Logger(label: "test"))
        let client = XPCClient(connection: xpc_connection_create_from_endpoint(xpc_endpoint_create(listener)), label: "test")
        let listening = Task { try await server.listen() }
        defer { listening.cancel() }
        await #expect {
            try await client.send(XPCMessage(route: "missing"), responseTimeout: .seconds(20))
        } throws: {
            ($0 as? ContainerizationError)?.code == .unsupported
        }
    }
}
