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

import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation

/// One container of the helper's pod, with the subset of `LinuxContainer`'s interface the helper uses.
struct PodContainer: Sendable {
    let pod: LinuxPod
    let id: String

    /// Whether this container owns the pod: stopping it stops the pod and its VM.
    var ownsPod: Bool { id == pod.id }

    func start() async throws { try await pod.startContainer(id) }

    func wait() async throws -> ExitStatus { try await pod.waitContainer(id) }

    func kill(_ signal: Signal) async throws { try await pod.killContainer(id, signal: signal) }

    func resize(to size: Terminal.Size) async throws { try await pod.resizeContainer(id, to: size) }

    func exec(_ processID: String, configuration: LinuxProcessConfiguration) async throws -> LinuxProcess {
        try await pod.execInContainer(id, processID: processID) { $0 = configuration }
    }

    func statistics() async throws -> ContainerStatistics {
        guard let stats = try await pod.statistics(containerIDs: [id]).first else {
            throw ContainerizationError(.notFound, message: "no statistics for container \(id)")
        }
        return stats
    }

    func copyIn(from source: URL, to destination: URL, mode: UInt32, createParents: Bool) async throws {
        try await pod.copyIn(id, from: source, to: destination, mode: mode, createParents: createParents)
    }

    func copyOut(from source: URL, to destination: URL, createParents: Bool) async throws {
        try await pod.copyOut(id, from: source, to: destination, createParents: createParents)
    }

    func filesystemOperation(operation: FilesystemOperation, path: String) async throws {
        try await pod.filesystemOperation(id, operation: operation, path: path)
    }

    func dialVsock(port: UInt32) async throws -> FileHandle { try await pod.dialVsock(port: port) }

    /// Pauses the whole VM, so every container in the pod. Only the pod's owner can.
    func pause() async throws {
        try requireOwner("pause")
        try await pod.pause()
    }

    func resume() async throws {
        try requireOwner("resume")
        try await pod.resume()
    }

    private func requireOwner(_ operation: String) throws {
        guard ownsPod else {
            throw ContainerizationError(
                .unsupported,
                message: "cannot \(operation) a container that shares another container's network: it would \(operation) that container too"
            )
        }
    }

    /// Stops the container. The pod's owner stops the whole pod and its VM.
    func stop() async throws {
        if ownsPod {
            try await pod.stop()
        } else {
            try await pod.stopContainer(id)
        }
    }
}
