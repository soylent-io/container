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

import ContainerAPIClient
import ContainerPersistence
import ContainerResource
import ContainerTestSupport
import ContainerizationError
import ContainerizationExtras
import Foundation
import Logging
import Synchronization
import SystemPackage
import Testing

@testable import ContainerAPIService
@testable import ContainerNetworkClient

/// How `NetworksService` starts stored networks while InternetSharing hangs.
struct NetworksServiceHangTests {
    /// Replaces launchd and the helpers.
    private final class FakeHelpers: Sendable {
        struct State {
            var registered: Set<String>
            var asked: [String] = []
        }

        let state: Mutex<State>
        /// The answer of a network's helper, given how often it was asked before.
        let answer: @Sendable (_ id: String, _ earlier: Int) throws -> Void

        init(registered: Set<String> = [], answer: @escaping @Sendable (_ id: String, _ earlier: Int) throws -> Void) {
            self.state = Mutex(State(registered: registered))
            self.answer = answer
        }

        var asked: [String] { state.withLock { $0.asked } }

        var helpers: NetworkHelpers {
            NetworkHelpers(
                register: { _, id, _, _ in self.state.withLock { _ = $0.registered.insert(id) } },
                deregister: { _, id in self.state.withLock { _ = $0.registered.remove(id) } },
                isRegistered: { _, id in self.state.withLock { $0.registered.contains(id) } },
                status: { client in
                    let earlier = self.state.withLock { state in
                        defer { state.asked.append(client.id) }
                        return state.asked.count { $0 == client.id }
                    }
                    try self.answer(client.id, earlier)
                    return NetworkStatus(
                        ipv4Subnet: try CIDRv4("192.168.64.0/24"), ipv4Gateway: try IPv4Address("192.168.64.1"), ipv6Subnet: nil)
                }
            )
        }
    }

    private static let hang = ContainerizationError(.timeout, message: "InternetSharing doesn't respond")
    private static let defaultNetwork = ContainerAPIClient.NetworkClient.defaultNetworkName
    private static let pluginName = "container-network-vmnet"

    private func withService(
        stored ids: [String], _ helpers: FakeHelpers, _ body: @escaping @Sendable (NetworksService) async throws -> Void
    ) async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let networks = FilePath(appRoot.path).appending("networks")
            try FileManager.default.createDirectory(atPath: networks.string, withIntermediateDirectories: true)
            let store = try FilesystemEntityStore<NetworkConfiguration>(path: networks, type: "network", log: Logger(label: "test"))
            for id in ids {
                try await store.create(Self.configuration(id))
            }
            let service = try await NetworksServiceCreateTests.makeService(
                appRoot: appRoot, pluginName: Self.pluginName, helpers: helpers.helpers)
            try await body(service)
        }
    }

    private static func configuration(_ id: String) throws -> NetworkConfiguration {
        try NetworkConfiguration(name: id, mode: .nat, plugin: pluginName)
    }

    @available(macOS 26, *)
    @Test func oneHangIsWaitedForOnce() async throws {
        let helpers = FakeHelpers { _, _ in throw Self.hang }
        try await withService(stored: ["net1", "net2", "net3"], helpers) { service in
            #expect(helpers.asked.count == 1)
            for id in ["net1", "net2", "net3"] {
                let start = await #expect(throws: ContainerizationError.self) { _ = try await service.plugin(for: id) }
                #expect(start?.message.contains(Self.hang.message) == true)
                let create = await #expect(throws: ContainerizationError.self) {
                    _ = try await service.create(configuration: Self.configuration(id))
                }
                #expect(create?.message.contains(Self.hang.message) == true)
            }
        }
    }

    @available(macOS 26, *)
    @Test func aHelperThatStillHasItsNetworkIsKept() async throws {
        let helpers = FakeHelpers(registered: ["net2"]) { id, _ in
            if id != "net2" { throw Self.hang }
        }
        try await withService(stored: ["net1", "net2", "net3"], helpers) { service in
            let running = try await service.list().map(\.id)
            #expect(running == ["net2"])
            #expect(helpers.asked.count { $0 != "net2" } == 1)
        }
    }

    @available(macOS 26, *)
    @Test func aHangOfTheDefaultNetworkIsReportedAtOnce() async throws {
        let helpers = FakeHelpers { _, _ in throw Self.hang }
        let error = await #expect(throws: ContainerizationError.self) {
            try await withService(stored: [Self.defaultNetwork, "net1"], helpers) { _ in }
        }
        #expect(error?.message.contains(Self.hang.message) == true)
        #expect(helpers.asked.count == 1)
    }

    @available(macOS 26, *)
    @Test func aHelperThatWasExitingIsStartedAgain() async throws {
        let helpers = FakeHelpers { _, earlier in
            if earlier == 0 { throw ContainerizationError(.interrupted, message: "connection interrupted") }
        }
        try await withService(stored: ["net1"], helpers) { service in
            let plugin = try await service.plugin(for: "net1")
            #expect(plugin == Self.pluginName)
            #expect(helpers.asked.count == 2)
        }
    }
}
