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
import ContainerizationError
import Foundation
import Logging

extension Application {
    public struct ContainerPrune: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "prune",
            abstract: "Remove all stopped containers"
        )

        @OptionGroup
        public var logOptions: Flags.Logging

        public func run() async throws {
            let client = ContainerClient()
            let filters = ContainerListFilters(status: .stopped).withoutPlugins([ResourcePluginValues.machine, ResourcePluginValues.cluster])
            let containersToPrune = try await client.list(filters: filters).map { $0.id }
            let (prunedContainerIds, totalSize) = await Self.prune(
                containersToPrune, log: log, diskUsage: { try await client.diskUsage(id: $0) }, delete: { try await client.delete(id: $0) })

            let formatter = ByteCountFormatter()
            let freed = formatter.string(fromByteCount: Int64(totalSize))

            for name in prunedContainerIds {
                print(name)
            }
            log.info("Reclaimed \(freed) in disk space")
        }

        /// Deletes the containers `ids`, listed as stopped, but those started since. Returns the deleted
        /// ones and the disk space they used.
        static func prune(
            _ ids: [String],
            log: Logger,
            diskUsage: (String) async throws -> UInt64,
            delete: (String) async throws -> Void
        ) async -> (ids: [String], size: UInt64) {
            var pruned = [String]()
            var totalSize: UInt64 = 0
            for id in ids {
                do {
                    let size = try await diskUsage(id)
                    try await delete(id)
                    totalSize += size
                    pruned.append(id)
                } catch let error as ContainerizationError where error.code == .invalidState {
                    // Normally started since it was listed; the error says why.
                    log.warning("skipped container", metadata: ["id": "\(id)", "error": "\(error)"])
                } catch {
                    log.error(
                        "failed to prune container",
                        metadata: [
                            "id": "\(id)",
                            "error": "\(error)",
                        ])
                }
            }
            return (pruned, totalSize)
        }
    }
}
