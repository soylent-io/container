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

import ArgumentParser
import ContainerAPIClient
import ContainerResource

extension Application {
    public struct ContainerRename: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "rename",
            abstract: "Rename a stopped container")

        @OptionGroup
        public var logOptions: Flags.Logging

        @Argument(help: "Container ID")
        var containerId: String

        @Argument(help: "New container ID")
        var newContainerId: String

        public func run() async throws {
            let client = ContainerClient()
            // Plugin-managed containers are managed through their plugin, so renaming one reports it as not found.
            let filters = ContainerListFilters().withoutPlugins([ResourcePluginValues.machine, ResourcePluginValues.cluster])
            let container = try await client.findContainer(id: containerId, filters: filters)
            try await client.rename(id: container.id, newId: newContainerId)
            print(newContainerId)
        }
    }
}
