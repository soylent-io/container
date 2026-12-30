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
        let answer: @Sendable (_ id: String, _ earlier: Int) async throws -> Void

        init(registered: Set<String> = [], answer: @escaping @Sendable (_ id: String, _ earlier: Int) async throws -> Void) {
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
                    try await self.answer(client.id, earlier)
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
        stored ids: [String], subnets: [String: String] = [:], _ helpers: FakeHelpers, _ body: @escaping @Sendable (NetworksService) async throws -> Void
    ) async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let networks = FilePath(appRoot.path).appending("networks")
            try FileManager.default.createDirectory(atPath: networks.string, withIntermediateDirectories: true)
            let store = try FilesystemEntityStore<NetworkConfiguration>(path: networks, type: "network", log: Logger(label: "test"))
            for id in ids {
                try await store.create(Self.configuration(id, subnet: subnets[id]))
            }
            let service = try await NetworksServiceCreateTests.makeService(
                appRoot: appRoot, pluginName: Self.pluginName, helpers: helpers.helpers)
            try await body(service)
        }
    }

    private static func configuration(_ id: String, subnet: String? = nil) throws -> NetworkConfiguration {
        try NetworkConfiguration(name: id, mode: .nat, ipv4Subnet: subnet.map { try CIDRv4($0) }, plugin: pluginName)
    }

    @available(macOS 26, *)
    @Test func oneHangIsWaitedForOnce() async throws {
        let helpers = FakeHelpers { _, _ in throw Self.hang }
        try await withService(stored: ["net1", "net2", "net3"], helpers) { service in
            let hung = try #require(helpers.asked.first)
            #expect(helpers.asked.count == 1)
            for network in try await service.list() {
                let skipped = network.startError?.contains("skipped, as network \(hung) failed to start")
                #expect(skipped == (network.id != hung))
            }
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
            let running = try await service.list().filter { $0.startError == nil }.map(\.id)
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

    @available(macOS 26, *)
    @Test func containersThatNeedAFailedNetworkShareOneStart() async throws {
        let (recovered, recover) = AsyncStream.makeStream(of: Void.self)
        let helpers = FakeHelpers { _, earlier in
            if earlier == 0 { throw Self.hang }
            for await _ in recovered {}
        }
        try await withService(stored: ["net1"], helpers) { service in
            #expect(helpers.state.withLock { $0.registered }.isEmpty)
            async let first = service.plugin(for: "net1")
            async let second = service.plugin(for: "net1")
            let deadline = ContinuousClock.now + .seconds(20)
            while helpers.asked.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let delete = await #expect(throws: ContainerizationError.self) { try await service.delete(id: "net1") }
            #expect(delete?.message.contains("pending operation") == true)
            recover.finish()
            let plugins = try await [first, second]
            #expect(plugins == [Self.pluginName, Self.pluginName])
            #expect(helpers.asked.count == 2)
            let network = try #require(try await service.list().first)
            #expect(network.startError == nil)
        }
    }

    /// The helpers all report the same subnet.
    @available(macOS 26, *)
    @Test func aFailedNetworkDoesNotGetTheSubnetOfAnother() async throws {
        let helpers = FakeHelpers { _, earlier in
            if earlier == 0 { throw Self.hang }
        }
        try await withService(stored: ["net1", "net2"], subnets: ["net2": "192.168.64.0/24"], helpers) { service in
            // One was skipped, so its helper wasn't asked yet and hangs once more.
            for id in ["net1", "net2"] where !helpers.asked.contains(id) {
                await #expect(throws: ContainerizationError.self) { _ = try await service.plugin(for: id) }
            }
            let error = await #expect(throws: ContainerizationError.self) { _ = try await service.plugin(for: "net1") }
            #expect(error?.message.contains("overlaps the subnet of network net2") == true)
            #expect(helpers.state.withLock { $0.registered }.isEmpty)
            try await service.delete(id: "net2")
            let plugin = try await service.plugin(for: "net1")
            #expect(plugin == Self.pluginName)
        }
    }

    @available(macOS 26, *)
    @Test func failedNetworksWithTheSameSubnetDoNotBlockEachOther() async throws {
        let subnet = "192.168.64.0/24"
        let helpers = FakeHelpers { _, earlier in
            if earlier == 0 { throw Self.hang }
        }
        try await withService(stored: ["net1", "net2"], subnets: ["net1": subnet, "net2": subnet], helpers) { service in
            let hung = try #require(helpers.asked.first)
            let plugin = try await service.plugin(for: hung)
            #expect(plugin == Self.pluginName)
        }
    }

    @available(macOS 26, *)
    @Test func onlyOneOfTwoNetworksWithTheSameSubnetIsStarted() async throws {
        let subnet = "192.168.64.0/24"
        let starts = Mutex(0)
        let helpers = FakeHelpers { _, _ in
            // One hang at startup, then both starts wait for each other.
            let start = starts.withLock { count in
                count += 1
                return count
            }
            if start == 1 { throw Self.hang }
            let deadline = ContinuousClock.now + .seconds(20)
            while starts.withLock({ $0 }) < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await withService(stored: ["net1", "net2"], subnets: ["net1": subnet, "net2": subnet], helpers) { service in
            async let first = try? service.plugin(for: "net1")
            async let second = try? service.plugin(for: "net2")
            let started = await [first, second].compactMap { $0 }
            #expect(started.count == 1)
            let running = try await service.list().filter { $0.startError == nil }
            #expect(running.count == 1)
        }
    }

    @available(macOS 26, *)
    @Test func aFailedStartLeavesNoHelper() async throws {
        let helpers = FakeHelpers { _, _ in throw ContainerizationError(.interrupted, message: "connection interrupted") }
        try await withService(stored: ["net1"], helpers) { service in
            #expect(helpers.state.withLock { $0.registered }.isEmpty)
            let error = await #expect(throws: ContainerizationError.self) { _ = try await service.plugin(for: "net1") }
            #expect(error?.message.contains("exited before it was ready") == true)
            #expect(helpers.asked.count == 3)
            #expect(helpers.state.withLock { $0.registered }.isEmpty)
        }
    }

    @available(macOS 26, *)
    @Test(arguments: ["192.168.64.0/24", nil])
    func aFailedNetworkKeepsItsSubnetUntilDeleted(requested: String?) async throws {
        let helpers = FakeHelpers { id, _ in
            if id == "net1" { throw Self.hang }
        }
        try await withService(stored: ["net1"], subnets: ["net1": "192.168.64.0/24"], helpers) { service in
            let failed = try #require(try await service.list().first)
            #expect(failed.status.ipv4Subnet == (try CIDRv4("192.168.64.0/24")))
            #expect(failed.startError?.contains(Self.hang.message) == true)

            let other = try Self.configuration("net2", subnet: requested)
            let error = await #expect(throws: ContainerizationError.self) { _ = try await service.create(configuration: other) }
            #expect(error?.code == .exists)
            #expect(error?.message.contains("net1") == true)

            try await service.delete(id: "net1")
            let start = await #expect(throws: ContainerizationError.self) { _ = try await service.plugin(for: "net1") }
            #expect(start?.code == .notFound)
            _ = try await service.create(configuration: other)
            let networks = try await service.list().map(\.id)
            #expect(networks == ["net2"])
        }
    }
}
