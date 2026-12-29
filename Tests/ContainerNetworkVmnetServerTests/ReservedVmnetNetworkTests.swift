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

import ContainerizationError
import Dispatch
import Testing
import vmnet

@testable import ContainerNetworkVmnetServer

struct ReservedVmnetNetworkTests {
    private let queue = DispatchQueue(label: "test")

    @available(macOS 26, *)
    @Test func givesUpOnABlockedCreate() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await ReservedVmnetNetwork.createNetwork(timeout: .milliseconds(100)) { _ in
                release.wait()
                return nil
            }
        }
        #expect(error?.code == .timeout)
    }

    @available(macOS 26, *)
    @Test func reportsAFailedCreate() async {
        let error = await #expect(throws: ContainerizationError.self) {
            _ = try await ReservedVmnetNetwork.createNetwork(timeout: .seconds(30)) { status in
                status = .VMNET_FAILURE
                return nil
            }
        }
        #expect(error?.code == .unsupported)
    }

    @available(macOS 26, *)
    @Test func refusesToAttachWhileTheRequestBlocks() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let error = await #expect(throws: ContainerizationError.self) {
            try await ReservedVmnetNetwork.checkInternetSharing(id: "net1", timeout: .milliseconds(100), on: queue) { _ in
                release.wait()
                return .VMNET_SUCCESS
            }
        }
        #expect(error?.code == .timeout)
        #expect(error?.message.contains("net1") == true)
    }

    @available(macOS 26, *)
    @Test func refusesToAttachWithoutAnAnswer() async {
        let error = await #expect(throws: ContainerizationError.self) {
            try await ReservedVmnetNetwork.checkInternetSharing(id: "net1", timeout: .milliseconds(100), on: queue) { _ in .VMNET_SUCCESS }
        }
        #expect(error?.code == .timeout)
    }

    @available(macOS 26, *)
    @Test func attachesAfterAnAnswer() async throws {
        try await ReservedVmnetNetwork.checkInternetSharing(id: "net1", timeout: .seconds(30), on: queue) { answered in
            answered.complete(.VMNET_SUCCESS)
            return .VMNET_SUCCESS
        }
    }

    @available(macOS 26, *)
    @Test func attachesIfItCannotAsk() async throws {
        try await ReservedVmnetNetwork.checkInternetSharing(id: "net1", timeout: .seconds(30), on: queue) { _ in .VMNET_FAILURE }
    }
}
