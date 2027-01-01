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

import ContainerPlugin
import ContainerResource
import ContainerRuntimeClient
import ContainerizationError
import Foundation

/// How `ContainersService` starts, reaches and stops the runtime helpers that run VMs. Tests replace it.
struct RuntimeHelpers: Sendable {
    /// Registers the helper of a container, under the runtime ID `id`, with its bundle at `path`.
    var register: @Sendable (_ plugin: Plugin, _ id: String, _ path: URL) async throws -> Void
    /// Deregisters a helper by its full launchd label. Fails if launchd hasn't removed it in the end.
    var deregister: @Sendable (_ label: String) async throws -> Void
    /// Connects to the helper of the container with the runtime ID `id`.
    var connect: @Sendable (_ id: String, _ runtime: String) async throws -> RuntimeClient

    static func launchd(loader: PluginLoader, debug: Bool) -> RuntimeHelpers {
        RuntimeHelpers(
            register: { plugin, id, path in
                let args = [
                    "start",
                    "--root", path.path,
                    "--uuid", id,
                    debug ? "--debug" : nil,
                ].compactMap { $0 }
                try await offloaded {
                    try loader.registerWithLaunchd(
                        plugin: plugin,
                        pluginStateRoot: path,
                        args: args,
                        instanceId: id
                    )
                }
            },
            deregister: { label in
                try await offloaded {
                    try ServiceManager.deregister(fullServiceLabel: label)
                    try waitUntilRemoved(label) { try ServiceManager.isRegistered(fullServiceLabel: label) }
                }
            },
            connect: { id, runtime in
                try await RuntimeClient.create(id: id, runtime: runtime)
            }
        )
    }

    /// `launchctl bootout` fails for a job that is already gone, and can return while its process is still exiting.
    static func waitUntilRemoved(_ label: String, timeout: Duration = .seconds(10), isRegistered: () throws -> Bool) throws {
        let deadline = ContinuousClock.now + timeout
        while try isRegistered() {
            guard ContinuousClock.now < deadline else {
                throw ContainerizationError(.internalError, message: "launchd didn't remove \(label)")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// Runs `work`, which waits for `launchctl`, off the threads that run tasks: several helpers may be
    /// starting and exiting, for seconds, at the same time.
    private static func offloaded(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(with: Result { try work() }) }
        }
    }
}
