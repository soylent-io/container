//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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
import ContainerizationError

extension Application {
    public struct ContainerPause: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "pause",
            abstract: "Pause one or more running containers")

        @OptionGroup
        public var logOptions: Flags.Logging

        @Argument(help: "Container IDs")
        var containerIds: [String]

        public mutating func run() async throws {
            try await forEachContainer(containerIds) { try await $0.pause(id: $1) }
        }
    }

    public struct ContainerUnpause: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "unpause",
            abstract: "Resume one or more paused containers")

        @OptionGroup
        public var logOptions: Flags.Logging

        @Argument(help: "Container IDs")
        var containerIds: [String]

        public mutating func run() async throws {
            try await forEachContainer(containerIds) { try await $0.resume(id: $1) }
        }
    }
}

private func forEachContainer(
    _ containerIds: [String],
    _ operation: (ContainerClient, String) async throws -> Void
) async throws {
    let client = ContainerClient()
    // Cluster nodes are managed by `container cluster`, so naming one reports it as not found.
    let filters = ContainerListFilters().withoutPlugins([ResourcePluginValues.cluster])
    var seen = Set<String>()
    let ids = containerIds.filter { seen.insert($0).inserted }
    let (found, notFoundErrors) = try await client.findContainers(named: ids, filters: filters)
    var errors: [any Error] = notFoundErrors
    for container in found {
        do {
            try await operation(client, container.id)
            print(container.id)
        } catch {
            errors.append(error)
        }
    }
    if !errors.isEmpty {
        throw AggregateError(errors)
    }
}
