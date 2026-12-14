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

import ContainerRuntimeClient
import ContainerRuntimeLinuxServer
import ContainerXPC
import ContainerizationError
import Foundation
import Logging
import NIO

/// Runtime services for containers added to this helper's pod (`--network container:<id>`). Each guest
/// gets its own endpoint, served with the same routes as the helper's own container.
actor GuestServices {
    private let host: RuntimeService
    private let interfaceStrategies: [NetworkInterfaceKey: InterfaceStrategy]
    private let eventLoopGroup: any EventLoopGroup
    private let log: Logger
    private var guests: [String: Guest] = [:]

    private struct Guest {
        let service: RuntimeService
        nonisolated(unsafe) let connection: xpc_connection_t
    }

    init(host: RuntimeService, interfaceStrategies: [NetworkInterfaceKey: InterfaceStrategy], eventLoopGroup: any EventLoopGroup, log: Logger) {
        self.host = host
        self.interfaceStrategies = interfaceStrategies
        self.eventLoopGroup = eventLoopGroup
        self.log = log
    }

    @Sendable
    func createEndpoint(_ message: XPCMessage) async throws -> XPCMessage {
        guard let id = message.string(key: RuntimeKeys.id.rawValue),
            let root = message.string(key: RuntimeKeys.guestRoot.rawValue)
        else {
            throw ContainerizationError(.invalidArgument, message: "guest endpoint request needs an id and a bundle")
        }

        let guest: Guest
        if let existing = guests[id], await !existing.service.isShuttingDown {
            guest = existing
        } else {
            var guestLog = log
            guestLog[metadataKey: "guest"] = "\(id)"
            nonisolated(unsafe) let connection = xpc_connection_create(nil, nil)
            let service = RuntimeService(
                root: URL(fileURLWithPath: root),
                interfaceStrategies: interfaceStrategies,
                eventLoopGroup: eventLoopGroup,
                connection: connection,
                host: host,
                log: guestLog
            )
            let server = XPCServer(connection: connection, routes: RuntimeLinuxHelper.Start.routes(service), log: guestLog)
            Task {
                do {
                    try await server.listen()
                } catch {
                    guestLog.error("guest XPC server failed", metadata: ["error": "\(error)"])
                }
            }
            guest = Guest(service: service, connection: connection)
            guests[id] = guest
        }

        let reply = message.reply()
        reply.set(key: RuntimeKeys.runtimeServiceEndpoint.rawValue, value: xpc_endpoint_create(guest.connection))
        return reply
    }
}
