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
import ContainerizationExtras
import Foundation
import Testing

@testable import ContainerAPIService

struct NetworksServiceReferenceTests {
    private static func snapshot(id: String, configured: [String], attached: [String], pod: String? = nil) throws -> ContainerSnapshot {
        let image = ImageDescription(
            reference: "docker.io/library/alpine:latest",
            descriptor: .init(mediaType: "application/vnd.oci.image.manifest.v1+json", digest: "sha256:" + String(repeating: "0", count: 64), size: 0)
        )
        let process = ProcessConfiguration(
            executable: "/bin/sh", arguments: [], environment: [], workingDirectory: "/", terminal: false,
            user: .id(uid: 0, gid: 0), supplementalGroups: [], rlimits: [])
        var config = ContainerConfiguration(id: id, image: image, process: process)
        config.networks = configured.map { AttachmentConfiguration(network: $0, options: AttachmentOptions(hostname: id)) }
        config.networkContainer = pod
        let networks = try attached.map {
            Attachment(
                network: $0, hostname: id, ipv4Address: try CIDRv4("192.168.70.2/24"), ipv4Gateway: try IPv4Address("192.168.70.1"),
                ipv6Address: nil, macAddress: nil)
        }
        return ContainerSnapshot(configuration: config, status: attached.isEmpty ? .stopped : .running, networks: networks, startedDate: nil)
    }

    @Test
    func countsGuestsRunningInADeletedContainersVM() throws {
        let containers = [
            try Self.snapshot(id: "stopped", configured: ["net"], attached: []),
            // Shares the network of a deleted container whose VM still runs it.
            try Self.snapshot(id: "guest", configured: [], attached: ["net"], pod: "gone"),
            try Self.snapshot(id: "stoppedGuest", configured: [], attached: [], pod: "gone"),
            try Self.snapshot(id: "other", configured: ["other"], attached: ["other"]),
        ]
        #expect(NetworksService.containers(referringTo: "net", in: containers) == ["stopped", "guest"])
    }

    @Test
    func containerListIncludesRetiredPods() throws {
        let running = try Self.snapshot(id: "guest", configured: [], attached: ["net"], pod: "gone")
        let retired = try Self.snapshot(id: "gone", configured: ["net"], attached: [])
        let snapshots = ContainersService.snapshots(
            of: ["guest": .init(snapshot: running)],
            retired: ["gone": .init(configuration: retired.configuration, bundle: URL(fileURLWithPath: "/gone"), runtimeID: "gone")])
        #expect(Set(snapshots.map(\.id)) == ["guest", "gone"])
        // A guest that hasn't started yet has no attachments; its retired pod still holds the network.
        let starting = try Self.snapshot(id: "guest", configured: [], attached: [], pod: "gone")
        let withStarting = ContainersService.snapshots(
            of: ["guest": .init(snapshot: starting)],
            retired: ["gone": .init(configuration: retired.configuration, bundle: URL(fileURLWithPath: "/gone"), runtimeID: "gone")])
        #expect(NetworksService.containers(referringTo: "net", in: withStarting) == ["gone"])
    }
}
