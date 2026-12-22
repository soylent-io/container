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
            abstract: "Update the memory limit of running containers or the mounts of stopped containers",
            discussion: """
                --memory sets the container's memory limit, up to the memory it was started with. \
                The VM's memory balloon asks the guest for the memory above the limit; a container sharing another \
                container's network only gets the limit. Lowering the limit below what the \
                container uses can make the kernel kill processes in it. The change lasts until the container stops.

                --volume, --mount and --tmpfs add mounts to a stopped container, replacing the mounts at the same \
                destinations, and --mount-rm removes the mounts at a destination. The container keeps its ID, root \
                filesystem and the containers sharing its network. A container that starts in a running VM, one \
                sharing another's network or one whose VM still runs containers sharing its network, can't get \
                volume mounts; the latter can't lose them either until those containers stop.
                """)

        @OptionGroup
        public var logOptions: Flags.Logging

        @Option(name: .shortAndLong, help: "Memory limit, with an optional K, M, G, T, or P suffix")
        var memory: String?

        @Option(name: .customLong("mount"), help: "Add a mount to the container (format: type=<>,source=<>,target=<>,readonly)")
        var mounts: [String] = []

        @Option(name: .customLong("mount-rm"), help: .init("Remove the mounts at a destination in the container", valueName: "path"))
        var removedMounts: [String] = []

        @Option(name: .customLong("tmpfs"), help: "Add a tmpfs mount to the container at the given path")
        var tmpFs: [String] = []

        @Option(name: [.customLong("volume"), .short], help: "Bind mount a volume into the container")
        var volumes: [String] = []

        @Argument(help: "Container IDs")
        var containerIds: [String]

        public func validate() throws {
            let updatesMounts = !(mounts.isEmpty && removedMounts.isEmpty && tmpFs.isEmpty && volumes.isEmpty)
            if memory == nil && !updatesMounts {
                throw ValidationError("specify --memory, or mounts to add or remove")
            }
            if memory != nil && updatesMounts {
                throw ValidationError("--memory applies to running containers and mounts to stopped ones; update them separately")
            }
        }

        public mutating func run() async throws {
            if let memory {
                let bytes = try Parser.memoryInBytes(memory)
                try await forEachContainer(containerIds) { try await $0.setMemory(id: $1, bytes: bytes) }
                return
            }
            try await forEachContainer(containerIds) { client, id in
                // Per container: an anonymous volume is created for each.
                let (add, anonymousVolumes) = try await Utility.resolveMounts(tmpfs: tmpFs, volumes: volumes, mounts: mounts, log: log)
                do {
                    try await client.updateMounts(id: id, add: add, remove: removedMounts)
                } catch {
                    await Utility.deleteVolumes(anonymousVolumes)
                    throw error
                }
            }
        }
    }
}
