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
import ContainerRuntimeClient
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOS
import Foundation
import Logging

/// The helper of the container with the runtime ID `id`, running in launchd.
public struct RuntimeHelper: Sendable, Hashable {
    let runtime: String
    let id: String
}

/// Reconnects a restarted API server to the runtime helpers, which keep their VMs when it crashes.
struct RuntimeReconnector: Sendable {
    struct Member: Sendable {
        let configuration: ContainerConfiguration
        let bundle: URL
        /// What the bundle records as `ContainersService.ContainerState.runtimeID`.
        let recordedRuntimeID: String?
        var runtimeID: String { recordedRuntimeID ?? configuration.id }
    }
    /// The containers that run, how others ended since the API server crashed, and those that may still run
    /// but can't be reached.
    typealias Outcome = (running: [String: ContainersService.ContainerState], exits: [String: ExitStatus], unreachable: Set<String>)

    let helpers: RuntimeHelpers
    /// How long a helper may take to report a container.
    let timeout: Duration
    let log: Logger

    /// Finds the containers that run in `remaining`, and deregisters the helpers that run none.
    ///
    /// A helper that doesn't answer, or whose answer can't be read because it is of another version, is
    /// deregistered too: its containers couldn't be managed, nor started again while it has their label.
    ///
    /// - Parameters:
    ///   - containers: The known containers with their bundles.
    ///   - retired: Deleted containers whose VM may still run containers sharing their network.
    func reconnect(to remaining: [RuntimeHelper], containers: [Member], retired: [Member]) async -> Outcome {
        // A container whose ID is still the runtime ID of one that was renamed doesn't run: it would have recorded another.
        let recorded = Set((containers + retired).compactMap(\.recordedRuntimeID))
        func mayRun(_ member: Member) -> Bool { member.recordedRuntimeID != nil || !recorded.contains(member.runtimeID) }
        let owners = (containers + retired).filter { $0.configuration.networkContainer == nil && mayRun($0) }
        let pods = Dictionary(owners.map { (RuntimeHelper(runtime: $0.configuration.runtimeHandler, id: $0.runtimeID), $0.configuration.id) }) { first, _ in first }
        let membersByPod = Dictionary(grouping: containers.filter(mayRun)) { $0.configuration.networkContainer ?? $0.configuration.id }
        return await withTaskGroup(of: Outcome.self) { group in
            for helper in remaining {
                let pod = pods[helper]
                let members = pod.flatMap { membersByPod[$0] } ?? []
                group.addTask { await self.reconnect(to: helper, pod: pod, members: members) }
            }
            return await group.reduce(into: ([:], [:], [])) { result, helper in
                result.unreachable.formUnion(helper.unreachable)
                result.running.merge(helper.running) { first, _ in first }
                result.exits.merge(helper.exits) { first, _ in first }
            }
        }
    }

    /// `pod` is the ID of the container whose helper it is, if it's known.
    private func reconnect(to helper: RuntimeHelper, pod: String?, members: [Member]) async -> Outcome {
        var running: [String: ContainersService.ContainerState] = [:]
        var stopped: [String: RuntimeClient] = [:]
        do {
            for (member, client, sandbox) in try await self.sandboxes(of: members, in: helper) {
                let configuration = member.configuration
                if sandbox.status == .stopped {
                    stopped[configuration.id] = client
                } else {
                    var state = ContainersService.ContainerState(snapshot: .init(configuration: configuration, status: .stopped, networks: []))
                    state.markActive(sandbox, client: client)
                    running[configuration.id] = state
                }
            }
        } catch {
            self.log.error(
                "failed to reconnect to a runtime helper: its containers are stopped", metadata: ["id": "\(helper.id)", "error": "\(error)"])
        }

        var exits = await withTaskGroup(of: (String, ExitStatus?).self) { group in
            for member in members {
                guard let client = stopped[member.configuration.id] else { continue }
                group.addTask { (member.configuration.id, await self.exitStatus(of: member, client: client)) }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        guard !running.isEmpty else {
            self.log.info("deregistering runtime service left from an earlier run", metadata: ["id": "\(helper.id)"])
            do {
                try await self.helpers.deregister(ContainersService.fullLaunchdServiceLabel(runtimeName: helper.runtime, instanceId: helper.id))
            } catch {
                self.log.warning("failed to deregister service", metadata: ["id": "\(helper.id)", "error": "\(error)"])
                // The pod may be a retired one, which is no member.
                return ([:], exits, Set(members.map(\.configuration.id)).union([pod].compactMap { $0 }))
            }
            return ([:], exits, [])
        }
        // They count as stopped, but may be bootstrapped, which would keep them from starting again, or run
        // without having answered.
        let others = members.filter { running[$0.configuration.id] == nil }
        var unreachable: Set<String> = []
        await withTaskGroup(of: (String, stopped: Bool, ExitStatus?).self) { group in
            for member in others {
                let id = member.configuration.id
                let client = stopped[id]
                group.addTask {
                    guard let stoppedClient = await self.stop(member, client: client, in: helper) else {
                        return (id, false, nil)
                    }
                    return (id, true, client == nil ? await self.exitStatus(of: member, client: stoppedClient) : nil)
                }
            }
            for await (id, isStopped, status) in group {
                if !isStopped {
                    unreachable.insert(id)
                }
                if let status {
                    exits[id] = status
                }
            }
        }
        self.log.info("reconnected to a runtime helper", metadata: ["id": "\(helper.id)", "running": "\(running.keys.sorted())"])
        return (running, exits, unreachable)
    }

    /// What `helper` reports about each of `members`. Fails if it doesn't about its own container; others
    /// it doesn't report, as a runtime that can't run them, are left out.
    private func sandboxes(
        of members: [Member], in helper: RuntimeHelper
    ) async throws -> [(Member, RuntimeClient, SandboxSnapshot)] {
        try await withThrowingTaskGroup(of: (Member, RuntimeClient, SandboxSnapshot)?.self) { group in
            for member in members {
                group.addTask {
                    do {
                        return try await self.withTimeout {
                            let client = try await self.connect(to: member, in: helper)
                            return (member, client, try await client.state())
                        }
                    } catch {
                        guard member.runtimeID != helper.id, !Task.isCancelled else { throw error }
                        self.log.warning(
                            "failed to reconnect to a container sharing the network of another",
                            metadata: ["id": "\(member.configuration.id)", "helper": "\(helper.id)", "error": "\(error)"])
                        return nil
                    }
                }
            }
            return try await group.reduce(into: []) { result, sandbox in
                if let sandbox {
                    result.append(sandbox)
                }
            }
        }
    }

    /// How `member`, which doesn't run, ended. Nil if its process never started, or it isn't known.
    private func exitStatus(of member: Member, client: RuntimeClient) async -> ExitStatus? {
        // A runtime that knows the status answers at once. One that is bootstrapped waits for the process
        // to start and end, and one that never was reports -1.
        do {
            let status = try await Timeout.abandon(after: .seconds(5)) { try await client.wait(member.runtimeID) }
            return status.exitCode >= 0 ? status : nil
        } catch {
            self.log.info("no exit status of a container that doesn't run", metadata: ["id": "\(member.configuration.id)", "error": "\(error)"])
            return nil
        }
    }

    private func connect(to member: Member, in helper: RuntimeHelper) async throws -> RuntimeClient {
        let id = member.runtimeID
        return try await self.helpers.connect(id, helper.runtime, id == helper.id ? nil : (pod: helper.id, root: member.bundle))
    }

    /// Returns the client it was stopped with. Nil if that failed.
    private func stop(_ member: Member, client: RuntimeClient?, in helper: RuntimeHelper) async -> RuntimeClient? {
        var options = ContainerStopOptions.default
        // The runtime refuses to stop with one it doesn't know.
        options.signal = member.configuration.stopSignal.flatMap { (try? Signal($0)) == nil ? nil : $0 }
        do {
            // Longer than its processes get to exit.
            let limit = Duration.seconds(Int(options.timeoutInSeconds) + 5)
            return try await self.withTimeout(min(self.timeout, limit)) { [options] in
                let client = if let client { client } else { try await self.connect(to: member, in: helper) }
                try await client.stop(options: options)
                return client
            }
        } catch {
            self.log.warning("failed to stop a container", metadata: ["id": "\(member.configuration.id)", "error": "\(error)"])
            return nil
        }
    }

    private func withTimeout<T: Sendable>(_ timeout: Duration? = nil, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let timeout = timeout ?? self.timeout
        do {
            return try await Timeout.abandon(after: timeout, operation: operation)
        } catch let error as CancellationError {
            guard !Task.isCancelled else { throw error }
            throw ContainerizationError(.timeout, message: "no answer from the runtime helper within \(timeout)")
        }
    }
}
