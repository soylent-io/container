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

import ContainerNetworkClient
import ContainerPlugin
import ContainerResource
import Foundation

/// How `NetworksService` starts, asks and stops the helpers of networks. Tests replace it.
struct NetworkHelpers: Sendable {
    /// Registers the helper of network `id`, with its state in `root`.
    var register: @Sendable (_ plugin: Plugin, _ id: String, _ root: URL, _ args: [String]) async throws -> Void
    /// Deregisters the helper of network `id`, and waits until launchd has removed it.
    var deregister: @Sendable (_ plugin: Plugin, _ id: String) async throws -> Void
    var isRegistered: @Sendable (_ plugin: Plugin, _ id: String) async throws -> Bool
    var status: @Sendable (_ client: ContainerNetworkClient.NetworkClient) async throws -> NetworkStatus

    static func launchd(loader: PluginLoader) -> NetworkHelpers {
        NetworkHelpers(
            register: { plugin, id, root, args in
                try await RuntimeHelpers.offloaded {
                    try loader.registerWithLaunchd(plugin: plugin, pluginStateRoot: root, args: args, instanceId: id)
                }
            },
            deregister: { plugin, id in
                try await RuntimeHelpers.offloaded { try loader.deregisterWithLaunchd(plugin: plugin, instanceId: id) }
            },
            isRegistered: { plugin, id in
                try await RuntimeHelpers.offloaded { try loader.isRegisteredWithLaunchd(plugin: plugin, instanceId: id) }
            },
            status: { try await $0.status() }
        )
    }
}
