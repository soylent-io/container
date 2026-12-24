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

import ContainerizationExtras
import Testing

@testable import ContainerNetworkClient
@testable import ContainerNetworkServer

struct ReservedAttachmentTests {
    @Test(arguments: ["192.168.64.2,,web", "192.168.64.2,fd00::2,web.test.", "192.168.64.2,,a,b", "192.168.64.2,,"])
    func roundTrips(text: String) throws {
        #expect(try #require(ReservedAttachment(text)).description == text)
    }

    @Test(arguments: ["", "web", "192.168.64.2", "192.168.64.2,web", "x,,web", "192.168.64.2,x,web"])
    func rejects(text: String) {
        #expect(ReservedAttachment(text) == nil)
    }

    /// As `DefaultNetworkService` reserves the addresses of containers attached to an earlier helper.
    @Test func reservedAddressGoesOnlyToItsHostname() async throws {
        let allocator = try AttachmentAllocator(lower: 10, size: 3)
        try await allocator.allocate(hostname: "web", index: 10)
        #expect(try await allocator.allocate(hostname: "b") != 10)
        #expect(try await allocator.allocate(hostname: "c") != 10)
        #expect(try await allocator.allocate(hostname: "web", index: 10) == 10)
    }
}
