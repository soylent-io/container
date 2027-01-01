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
import Foundation
import Logging

/// The helper of the container with the runtime ID `id`, running in launchd.
public struct RuntimeHelper: Sendable, Hashable {
    let runtime: String
    let id: String
}

/// Reconnects a restarted API server to the runtime helpers, which keep their VMs when it crashes.
struct RuntimeReconnector: Sendable {
    enum Outcome {
        case running(ContainersService.ContainerState)
        /// Counts as stopped. `status` is how it ended since the API server crashed, if that is known. If
        /// `isHelperLeft`, its helper couldn't be deregistered, and its VM may still run.
        case stopped(status: ExitStatus?, isHelperLeft: Bool)
    }

    struct Member: Sendable {
        let configuration: ContainerConfiguration
        /// What the bundle records as `ContainersService.ContainerState.runtimeID`.
        let recordedRuntimeID: String?
        var runtimeID: String { recordedRuntimeID ?? configuration.id }
    }

    let helpers: RuntimeHelpers
    /// How long a helper may take to report its container.
    let timeout: Duration
    let log: Logger

    /// Finds the `containers` that run in `remaining`, and deregisters the helpers that run none.
    ///
    /// A helper that doesn't answer, or whose answer can't be read because it is of another version, is
    /// deregistered too: its container couldn't be managed, nor started again while it has the label.
    ///
    /// - Returns: What is known about containers, by ID.
    func reconnect(to remaining: [RuntimeHelper], containers: [Member]) async -> [String: Outcome] {
        // A container whose ID is still the runtime ID of one that was renamed doesn't run: it would have recorded another.
        let recorded = Set(containers.compactMap(\.recordedRuntimeID))
        let owners = containers.filter { $0.recordedRuntimeID != nil || !recorded.contains($0.runtimeID) }
        return await withTaskGroup(of: (String, Outcome)?.self) { group in
            for helper in remaining {
                let owner = owners.first { $0.runtimeID == helper.id && $0.configuration.runtimeHandler == helper.runtime }
                group.addTask {
                    // Another runtime may have left a helper with the same ID.
                    let outcome = await self.reconnect(to: helper, configuration: owner?.configuration)
                    return owner.map { ($0.configuration.id, outcome) }
                }
            }
            return await group.reduce(into: [:]) { result, known in
                if let (id, outcome) = known {
                    result[id] = outcome
                }
            }
        }
    }

    private func reconnect(to helper: RuntimeHelper, configuration: ContainerConfiguration?) async -> Outcome {
        var exitStatus: ExitStatus?
        if let configuration {
            do {
                // The connection to a helper that hangs only ends with the helper.
                let (client, sandbox, status) = try await HelperReadiness.awaitReady(
                    timeout: self.timeout,
                    request: { try await self.query(helper) },
                    expire: { _ = await self.deregister(helper) }
                )
                guard sandbox.status == .stopped else {
                    self.log.info("reconnected to a runtime helper", metadata: ["id": "\(helper.id)"])
                    let snapshot = ContainerSnapshot(
                        configuration: configuration, status: .running, networks: sandbox.networks, startedDate: sandbox.containers.first?.startedDate)
                    return .running(.init(snapshot: snapshot, client: client))
                }
                exitStatus = status
            } catch {
                self.log.error(
                    "failed to reconnect to a runtime helper: its container is stopped", metadata: ["id": "\(helper.id)", "error": "\(error)"])
            }
        }
        let isHelperLeft = await !self.deregister(helper)
        return .stopped(status: exitStatus, isHelperLeft: isHelperLeft)
    }

    /// What `helper` reports about its container, and how it ended if that is known.
    private func query(_ helper: RuntimeHelper) async throws -> (RuntimeClient, SandboxSnapshot, ExitStatus?) {
        let client = try await self.helpers.connect(helper.id, helper.runtime)
        let sandbox = try await client.state()
        guard sandbox.status == .stopped else {
            return (client, sandbox, nil)
        }
        // It may be bootstrapped and not started: `wait` would wait for that.
        try await client.stop(options: .default)
        return (client, sandbox, try await client.wait(helper.id).ifKnown)
    }

    /// Returns false if the helper may still be there.
    private func deregister(_ helper: RuntimeHelper) async -> Bool {
        self.log.info("deregistering runtime service left from an earlier run", metadata: ["id": "\(helper.id)"])
        do {
            try await self.helpers.deregister(ContainersService.fullLaunchdServiceLabel(runtimeName: helper.runtime, instanceId: helper.id))
            return true
        } catch {
            self.log.warning("failed to deregister service", metadata: ["id": "\(helper.id)", "error": "\(error)"])
            return false
        }
    }
}

extension ExitStatus {
    /// Nil if the runtime doesn't know the status, which it reports as -1.
    var ifKnown: ExitStatus? {
        self.exitCode >= 0 ? self : nil
    }
}
