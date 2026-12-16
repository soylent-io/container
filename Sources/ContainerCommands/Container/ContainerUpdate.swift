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

extension Application {
    public struct ContainerUpdate: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "update",
            abstract: "Update the resources of one or more running containers",
            discussion: """
                --memory sets the container's memory limit, up to the memory it was started with. \
                The VM's memory balloon asks the guest for the memory above the limit; a container sharing another \
                container's network only gets the limit. Lowering the limit below what the \
                container uses can make the kernel kill processes in it. The change lasts until the container stops.
                """)

        @OptionGroup
        public var logOptions: Flags.Logging

        @Option(name: .shortAndLong, help: "Memory limit, with an optional K, M, G, T, or P suffix")
        var memory: String

        @Argument(help: "Container IDs")
        var containerIds: [String]

        public mutating func run() async throws {
            let bytes = try Parser.memoryInBytes(memory)
            try await forEachContainer(containerIds) { try await $0.setMemory(id: $1, bytes: bytes) }
        }
    }
}
