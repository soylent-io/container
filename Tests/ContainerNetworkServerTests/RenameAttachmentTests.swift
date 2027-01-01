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
import ContainerResource
import ContainerXPC
import ContainerizationError
import ContainerizationExtras
import Logging
import Testing

@testable import ContainerNetworkServer

struct RenameAttachmentTests {
    private struct FakeNetwork: Network {
        let status: NetworkStatus?
        var id: String { "fake" }
        var variant: String? { nil }

        func withAdditionalData(_ handler: (XPCMessage?) throws -> Void) throws { try handler(nil) }
        func start() async throws {}
    }

    private let session = XPCServerSession()

    private func service() async throws -> DefaultNetworkService {
        let status = NetworkStatus(
            ipv4Subnet: try CIDRv4("192.168.70.0/24"),
            ipv4Gateway: try IPv4Address("192.168.70.1"),
            ipv6Subnet: try CIDRv6("fd00:70::/64")
        )
        return try await DefaultNetworkService(
            network: FakeNetwork(status: status), log: Logger(label: "test"))
    }

    @discardableResult
    private func allocate(_ service: DefaultNetworkService, _ hostname: String, aliases: [String] = []) async throws -> ContainerResource.Attachment {
        try await service.allocate(
            hostname: hostname, macAddress: nil, aliases: aliases, session: session
        ).attachment
    }

    private func expectError(_ code: ContainerizationError.Code, _ body: () async throws -> Void) async {
        let error = await #expect(throws: ContainerizationError.self) { try await body() }
        #expect(error?.code == code)
    }

    @Test func namesMoveAndTheAddressStays() async throws {
        let service = try await service()
        let attachment = try await allocate(service, "web.test.", aliases: ["db.test", "v1.web.test"])
        let address = attachment.ipv4Address.address
        try await service.rename(ipv4Address: address, macAddress: nil, hostname: "api.test.", aliases: ["db.test", "v1.api.test"])
        // Again, as after a crash.
        try await service.rename(ipv4Address: address, macAddress: nil, hostname: "api.test.", aliases: ["db.test", "v1.api.test"])

        for name in ["api.test.", "db.test.", "v1.api.test."] {
            let match = try #require(try await service.lookup(name: name))
            #expect(match.attachment.ipv4Address == attachment.ipv4Address)
            #expect(match.attachment.ipv6Address == attachment.ipv6Address)
            #expect(match.attachment.macAddress == attachment.macAddress)
        }
        for name in ["web.test.", "v1.web.test."] {
            #expect(try await service.lookup(name: name) == nil)
        }
        // The old names are free for another container, at another address.
        let other = try await allocate(service, "web.test.", aliases: ["v1.web.test"])
        #expect(other.ipv4Address != attachment.ipv4Address)
    }

    @Test func takenNamesAreRefused() async throws {
        let service = try await service()
        let address = try await allocate(service, "web.test.", aliases: ["db.test"]).ipv4Address.address
        try await allocate(service, "api.test.", aliases: ["cache.test"])
        for (hostname, aliases) in [("api.test.", []), ("cache.test.", []), ("new.test.", ["cache.test"]), ("new.test.", ["api.test"])] as [(String, [String])] {
            await expectError(.exists) { try await service.rename(ipv4Address: address, macAddress: nil, hostname: hostname, aliases: aliases) }
        }
        for name in ["web.test.", "db.test."] {
            #expect(try await service.lookup(name: name)?.attachment.ipv4Address.address == address)
        }
        #expect(try await service.lookup(name: "new.test.") == nil)
        await expectError(.notFound) {
            try await service.rename(ipv4Address: try IPv4Address("192.168.70.99"), macAddress: nil, hostname: "new.test.", aliases: [])
        }
    }

    /// The address of a container from before the network's helper was started again may belong to another one now.
    @Test func attachmentOfAnotherContainerIsKept() async throws {
        let service = try await service()
        let attachment = try await allocate(service, "web.test.")
        let address = attachment.ipv4Address.address
        await expectError(.notFound) {
            try await service.rename(ipv4Address: address, macAddress: try MACAddress("02:00:00:00:00:01"), hostname: "api.test.", aliases: [])
        }
        #expect(try await service.lookup(name: "web.test.")?.attachment.ipv4Address.address == address)
        #expect(try await service.lookup(name: "api.test.") == nil)
        try await service.rename(ipv4Address: address, macAddress: attachment.macAddress, hostname: "api.test.", aliases: [])
        #expect(try await service.lookup(name: "api.test.")?.attachment.ipv4Address.address == address)
    }
}
