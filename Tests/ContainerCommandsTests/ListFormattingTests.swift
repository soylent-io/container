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

import ContainerCommands
import ContainerResource
import ContainerizationExtras
import Foundation
import Testing

// MARK: - ManagedContainer conformance tests

struct ManagedContainerDisplayTests {
    @Test
    func tableHeaderHasNineColumns() {
        #expect(ManagedContainer.tableHeader.count == 9)
        #expect(ManagedContainer.tableHeader[0] == "ID")
        #expect(ManagedContainer.tableHeader[4] == "STATE")
        #expect(ManagedContainer.tableHeader[8] == "STARTED")
    }
}

// MARK: - NetworkResource ListDisplayable conformance tests

struct NetworkResourceDisplayTests {
    @Test
    func tableHeaderHasTwoColumns() {
        #expect(NetworkResource.tableHeader.count == 2)
        #expect(NetworkResource.tableHeader == ["NETWORK", "SUBNET"])
    }

    @Test(arguments: [("192.168.70.0/24", "192.168.70.0/24 (not running)"), (nil, "(not running)")])
    func failedNetworkIsMarked(subnet: String?, column: String) throws {
        let configuration = try NetworkConfiguration(name: "net1", mode: .nat, ipv4Subnet: subnet.map { try CIDRv4($0) }, plugin: "test")
        let network = NetworkResource(configuration: configuration, startError: "hangs")
        #expect(network.tableRow == ["net1", column])
        let decoded = try JSONDecoder().decode(NetworkResource.self, from: JSONEncoder().encode(network))
        #expect(decoded.startError == "hangs")
        #expect(decoded.status.ipv4Subnet == network.status.ipv4Subnet)
    }
}
