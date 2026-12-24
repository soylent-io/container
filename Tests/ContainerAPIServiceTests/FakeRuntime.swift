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
        /// Reports that the init process of a container ended.
        case exit(String)
        /// Deregisters the helper of a container.
        case deregister(String)
    }

    private(set) var steps: [Step] = []
    /// The containers whose helper is registered.
    private(set) var helpers: Set<String> = []
    /// A run of a container: its ID, and the number of runs before it.
    private struct Run: Hashable {
        let id: String
        let number: Int
    }

    private var runs: [String: Int] = [:]
    private var running: Set<Run> = []
    private var exits: [Run: [CheckedContinuation<Void, Never>]] = [:]
    private var held: [Step: [CheckedContinuation<Void, Never>]] = [:]
    private var failing: [Step: ContainerizationError.Code] = [:]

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
    func fail(_ step: Step, _ code: ContainerizationError.Code = .internalError) {
        failing[step] = code
    }

    /// Ends the init process of container `id`.
    func exit(_ id: String) {
        exit(Run(id: id, number: runs[id, default: 0]))
    }

    private func exit(_ run: Run) {
        running.remove(run)
        exits.removeValue(forKey: run)?.forEach { $0.resume() }
    }

    private func run(_ step: Step) async throws {
        steps.append(step)
        if held[step] != nil {
            await withCheckedContinuation { held[step]?.append($0) }
        }
        if let code = failing.removeValue(forKey: step) {
            throw ContainerizationError(code, message: "failed \(step)")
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

    private func start(_ run: Run, processID: String) async throws {
        try await self.run(.start(run.id, processID))
        if run.id == processID {
            running.insert(run)
        }
    }

    private func wait(_ run: Run) async throws {
        if running.contains(run) {
            await withCheckedContinuation { exits[run, default: []].append($0) }
        }
        try await self.run(.exit(run.id))
    }

    private func stop(_ run: Run) async throws {
        try await self.run(.stop(run.id))
        exit(run)
    }

    private func snapshot(_ run: Run) async throws -> SandboxSnapshot {
        try await self.run(.state(run.id))
        return SandboxSnapshot(status: running.contains(run) ? .running : .stopped, networks: [], containers: [])
    }

    private func requireHelper(_ id: String) throws {
        guard helpers.contains(id) else {
            throw ContainerizationError(.interrupted, message: "no helper of \(id)")
        }
    }

    private func connect(_ id: String, runtime: String, helper: String) throws -> RuntimeClient {
        try requireHelper(helper)
        runs[id, default: 0] += 1
        let run = Run(id: id, number: runs[id, default: 0])
        // Each handles a request and returns what to set in the reply, which can only be created once.
        typealias Reply = @Sendable (XPCMessage) -> Void
        let empty: Reply = { _ in }
        let handlers: [RuntimeRoutes: @Sendable (XPCMessage) async throws -> Reply] = [
            .bootstrap: { _ in
                try await self.run(.bootstrap(id))
                return empty
            },
            .start: { request in
                try await self.start(run, processID: request.id())
                return empty
            },
            .stop: { _ in
                try await self.stop(run)
                return empty
            },
            .shutdown: { _ in empty },
            .state: { _ in
                let snapshot = try JSONEncoder().encode(await self.snapshot(run))
                return { $0.set(key: RuntimeKeys.snapshot.rawValue, value: snapshot) }
            },
            .wait: { _ in
                try await self.wait(run)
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
