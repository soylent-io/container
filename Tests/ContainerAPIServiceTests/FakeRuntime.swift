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

import ContainerResource
import ContainerXPC
import ContainerizationError
import Foundation
import Logging
import Testing

@testable import ContainerAPIService
@testable import ContainerRuntimeClient

/// Runtime helpers without launchd or VMs. It records each step it is asked for, and can hold or fail a step.
actor FakeRuntime {
    enum Step: Hashable {
        case bootstrap(String)
        /// Starts process `1` of container `0`.
        case start(String, String)
        case state(String)
        case stop(String)
        /// Deregisters the helper of a container.
        case deregister(String)
    }

    private(set) var steps: [Step] = []
    /// The containers whose helper is registered.
    private(set) var helpers: Set<String> = []
    private var running: Set<String> = []
    /// The containers whose last run ended by itself.
    private var exited: Set<String> = []
    private var exits: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Waits for processes that `stop` ended. They never return: the service could handle such an exit after
    /// it started the container again, and would stop it.
    private var stopped: [CheckedContinuation<Void, Never>] = []
    private var held: [Step: [CheckedContinuation<Void, Never>]] = [:]
    private var failing: Set<Step> = []

    /// Makes `step` wait for `release`.
    func hold(_ step: Step) {
        held[step] = []
    }

    /// Whether `step` was asked for and waits for `release`.
    func isHeld(_ step: Step) -> Bool {
        held[step]?.isEmpty == false
    }

    func release(_ step: Step) {
        held.removeValue(forKey: step)?.forEach { $0.resume() }
    }

    func releaseAll() {
        for step in held.keys {
            release(step)
        }
    }

    /// Makes the next `step` fail.
    func fail(_ step: Step) {
        failing.insert(step)
    }

    /// Ends the init process of container `id`.
    func exit(_ id: String) {
        running.remove(id)
        exited.insert(id)
        exits.removeValue(forKey: id)?.forEach { $0.resume() }
    }

    private func run(_ step: Step) async throws {
        steps.append(step)
        if held[step] != nil {
            await withCheckedContinuation { held[step]?.append($0) }
        }
        if failing.remove(step) != nil {
            throw ContainerizationError(.internalError, message: "failed \(step)")
        }
    }

    private func register(_ id: String) throws {
        guard helpers.insert(id).inserted else {
            throw ContainerizationError(.exists, message: "the helper of \(id) is registered")
        }
    }

    private func deregister(_ label: String) async throws {
        let id = String(label.split(separator: ".").last ?? "")
        try await run(.deregister(id))
        helpers.remove(id)
    }

    private func start(_ id: String, processID: String) async throws {
        try await run(.start(id, processID))
        if id == processID {
            running.insert(id)
            exited.remove(id)
        }
    }

    private func wait(_ id: String) async {
        if running.contains(id) {
            await withCheckedContinuation { exits[id, default: []].append($0) }
        } else if !exited.contains(id) {
            await withCheckedContinuation { stopped.append($0) }
        }
    }

    private func stop(_ id: String) async throws {
        try await run(.stop(id))
        running.remove(id)
        stopped += exits.removeValue(forKey: id) ?? []
    }

    private func snapshot(_ id: String) async throws -> SandboxSnapshot {
        try await run(.state(id))
        return SandboxSnapshot(status: running.contains(id) ? .running : .stopped, networks: [], containers: [])
    }

    private func requireHelper(_ id: String) throws {
        guard helpers.contains(id) else {
            throw ContainerizationError(.interrupted, message: "no helper of \(id)")
        }
    }

    private func connect(_ id: String, runtime: String, helper: String) throws -> RuntimeClient {
        try requireHelper(helper)
        // Each handles a request and returns what to set in the reply, which can only be created once.
        typealias Reply = @Sendable (XPCMessage) -> Void
        let empty: Reply = { _ in }
        let handlers: [RuntimeRoutes: @Sendable (XPCMessage) async throws -> Reply] = [
            .bootstrap: { _ in
                try await self.run(.bootstrap(id))
                return empty
            },
            .start: { request in
                try await self.start(id, processID: request.id())
                return empty
            },
            .stop: { _ in
                try await self.stop(id)
                return empty
            },
            .shutdown: { _ in empty },
            .state: { _ in
                let snapshot = try JSONEncoder().encode(await self.snapshot(id))
                return { $0.set(key: RuntimeKeys.snapshot.rawValue, value: snapshot) }
            },
            .wait: { _ in
                await self.wait(id)
                return {
                    $0.set(key: RuntimeKeys.exitCode.rawValue, value: Int64(0))
                    $0.set(key: RuntimeKeys.exitedAt.rawValue, value: Date())
                }
            },
        ]
        let routes = handlers.map { route, handle in
            (
                route.rawValue,
                XPCServer.route { request in
                    let fill = try await handle(request)
                    let reply = request.reply()
                    fill(reply)
                    return reply
                }
            )
        }
        nonisolated(unsafe) let listener = xpc_connection_create(nil, nil)
        let server = XPCServer(connection: listener, routes: Dictionary(uniqueKeysWithValues: routes), log: Logger(label: "test"))
        // Requests to an endpoint wait until its listener is activated.
        let connection = xpc_connection_create_from_endpoint(xpc_endpoint_create(listener))
        Task { try await server.listen() }
        return RuntimeClient(id: id, runtime: runtime, client: XPCClient(connection: connection, label: id))
    }

    nonisolated var runtimeHelpers: RuntimeHelpers {
        RuntimeHelpers(
            register: { _, configuration, _ in try await self.register(configuration.id) },
            deregister: { label in try await self.deregister(label) },
            connect: { id, runtime, guest in try await self.connect(id, runtime: runtime, helper: guest?.pod ?? id) }
        )
    }
}
