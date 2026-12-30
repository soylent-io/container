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

/// The helper of container `id`, running in launchd.
public struct RuntimeHelper: Sendable, Hashable {
    let runtime: String
    let id: String
}

/// Reconnects a restarted API server to the runtime helpers, which keep their VMs when it crashes.
struct RuntimeReconnector: Sendable {
    enum Outcome {
        case running(ContainersService.ContainerState)
        /// Ended since the API server crashed.
        case ended(ExitStatus)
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
    func reconnect(to remaining: [RuntimeHelper], containers: [ContainerConfiguration]) async -> [String: Outcome] {
        await withTaskGroup(of: (String, Outcome?).self) { group in
            for helper in remaining {
                let configuration = containers.first { $0.id == helper.id && $0.runtimeHandler == helper.runtime }
                group.addTask { (helper.id, await self.reconnect(to: helper, configuration: configuration)) }
            }
            return await group.reduce(into: [:]) { result, helper in
                // Another runtime may have left a helper with the same ID.
                if let outcome = helper.1 {
                    result[helper.0] = outcome
                }
            }
        }
    }

    private func reconnect(to helper: RuntimeHelper, configuration: ContainerConfiguration?) async -> Outcome? {
        var outcome: Outcome?
        if let configuration {
            do {
                // The connection to a helper that hangs only ends with the helper.
                let (client, sandbox, status) = try await HelperReadiness.awaitReady(
                    timeout: self.timeout,
                    request: { try await self.query(helper) },
                    expire: { await self.deregister(helper) }
                )
                guard sandbox.status == .stopped else {
                    self.log.info("reconnected to a runtime helper", metadata: ["id": "\(helper.id)"])
                    let snapshot = ContainerSnapshot(
                        configuration: configuration, status: .running, networks: sandbox.networks, startedDate: sandbox.containers.first?.startedDate)
                    return .running(.init(snapshot: snapshot, client: client))
                }
                outcome = status.map { .ended($0) }
            } catch {
                self.log.error(
                    "failed to reconnect to a runtime helper: its container is stopped", metadata: ["id": "\(helper.id)", "error": "\(error)"])
            }
        }
        await self.deregister(helper)
        return outcome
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

    private func deregister(_ helper: RuntimeHelper) async {
        self.log.info("deregistering runtime service left from an earlier run", metadata: ["id": "\(helper.id)"])
        do {
            try await self.helpers.deregister(ContainersService.fullLaunchdServiceLabel(runtimeName: helper.runtime, instanceId: helper.id))
        } catch {
            self.log.warning("failed to deregister service", metadata: ["id": "\(helper.id)", "error": "\(error)"])
        }
    }
}

extension ExitStatus {
    /// Nil if the runtime doesn't know the status, which it reports as -1.
    var ifKnown: ExitStatus? {
        self.exitCode >= 0 ? self : nil
    }
}
