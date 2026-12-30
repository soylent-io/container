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
import ContainerXPC
import ContainerizationExtras
import Logging
import Testing

@testable import ContainerNetworkServer

struct DefaultNetworkServiceTests {
    @Test(arguments: [true, false])
    func allocatesOnlyIfTheNetworkIsAttachable(attachable: Bool) async throws {
        let status = NetworkStatus(ipv4Subnet: try CIDRv4("192.168.70.0/24"), ipv4Gateway: try IPv4Address("192.168.70.1"), ipv6Subnet: nil)
        let network = NetworkLifecycleTests.FakeNetwork(status: status, attachable: attachable)
        let service = try await DefaultNetworkService(network: network, log: Logger(label: "test"))
        let allocated = try? await service.allocate(hostname: "a", macAddress: nil, aliases: [], session: XPCServerSession())
        #expect((allocated != nil) == attachable)
        let found = try await service.lookup(name: "a")
        #expect((found != nil) == attachable)
    }
}
