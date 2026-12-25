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
import ContainerTestSupport
import ContainerizationError
import Foundation
import Logging
import SystemPackage
import Testing

@testable import ContainerAPIService

/// Tests of operations that overlap with a container being started or torn down, with a fake runtime.
struct ContainersServiceConcurrencyTests {
    private typealias Fixture = ContainersServiceFixture

    /// A service over stopped containers, running them in a fake runtime.
    private struct Host {
        let appRoot: URL
        let service: ContainersService
        let runtime = FakeRuntime()

        init(appRoot: URL, containers: [ContainerConfiguration]) async throws {
            self.appRoot = appRoot
            for container in containers {
                try Fixture.createBundle(appRoot: appRoot, directory: container.id, configuration: container)
            }
            service = try await Fixture.makeService(appRoot: appRoot, runtimeHelpers: runtime.runtimeHelpers)
            await service.setNetworkPluginLookup { _ in "test" }
        }

        func bootstrap(_ id: String) async throws {
            try await service.bootstrap(id: id, stdio: [], dynamicEnv: [:])
        }

        func start(_ id: String) async throws {
            try await bootstrap(id)
            try await service.startProcess(id: id, processID: id)
        }

        func stop(_ id: String) async throws {
            try await service.stop(id: id, options: .default)
        }

        /// Makes the service remove container `id` when it exits.
        func autoRemove(_ id: String) throws {
            try ContainerResource.Bundle(path: bundle(id)).write(filename: "options.json", value: ContainerCreateOptions(autoRemove: true))
        }

        func bundle(_ id: String) -> URL {
            appRoot.appendingPathComponent("containers").appendingPathComponent(id)
        }

        func status(_ id: String) async throws -> RuntimeStatus? {
            try await service.list().first { $0.id == id }?.status
        }

        /// Waits until the runtime was asked for `step`, which it holds.
        func reached(_ step: FakeRuntime.Step) async throws {
            try await eventually("\(step)") { await runtime.isHeld(step) }
        }
    }

    /// An operation running in the background.
    private actor Operation {
        private(set) var result: Result<Void, any Error>?

        init(_ body: @escaping @Sendable () async throws -> Void) {
            Task {
                do {
                    try await body()
                    await self.finish(.success(()))
                } catch {
                    await self.finish(.failure(error))
                }
            }
        }

        private func finish(_ result: Result<Void, any Error>) {
            self.result = result
        }

        /// The outcome, which must come without anything held being released.
        func value() async throws {
            try await eventually("operation finishes") { await self.result != nil }
            try result?.get()
        }

        /// Whether it still runs after others had time to.
        func isBlocked() async throws -> Bool {
            try await Task.sleep(for: .milliseconds(100))
            return result == nil
        }
    }

    private struct TimedOut: Error {
        let what: String
    }

    private static func eventually(_ what: String, _ condition: @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                throw TimedOut(what: what)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private static func withHost(_ containers: [ContainerConfiguration], _ body: @escaping @Sendable (Host) async throws -> Void) async throws {
        try await TemporaryStorage.withTempDir { root in
            let host = try await Host(appRoot: URL(fileURLWithPath: root.string), containers: containers)
            do {
                try await body(host)
            } catch {
                await host.runtime.releaseAll()
                throw error
            }
            await host.runtime.releaseAll()
        }
    }

    private static func withHost(_ ids: String..., body: @escaping @Sendable (Host) async throws -> Void) async throws {
        try await withHost(ids.map { Fixture.configuration(id: $0) }, body)
    }

    @Test
    func unrelatedStartsOverlap() async throws {
        try await Self.withHost("a", "b") { host in
            for step in [FakeRuntime.Step.bootstrap("a"), .bootstrap("b"), .start("a", "a"), .start("b", "b")] {
                await host.runtime.hold(step)
            }
            let starts = ["a", "b"].map { id in Operation { try await host.start(id) } }
            // Each VM boots, and then each process starts, while the other one does.
            try await host.reached(.bootstrap("a"))
            try await host.reached(.bootstrap("b"))
            await host.runtime.release(.bootstrap("a"))
            await host.runtime.release(.bootstrap("b"))
            try await host.reached(.start("a", "a"))
            try await host.reached(.start("b", "b"))
            await host.runtime.releaseAll()
            for start in starts {
                try await start.value()
            }
            #expect(try await host.status("a") == .running)
            #expect(try await host.status("b") == .running)
        }
    }

    @Test(arguments: [FakeRuntime.Step.bootstrap("slow"), .start("slow", "slow"), .state("slow"), .deregister("slow")])
    func operationsOnOthersDoNotWait(step: FakeRuntime.Step) async throws {
        try await Self.withHost("slow", "running", "deleted") { host in
            try await host.start("running")
            try await host.start("deleted")
            await host.runtime.hold(step)
            let slow = Operation {
                try await host.start("slow")
                try await host.stop("slow")
            }
            try await host.reached(step)

            try await Operation { try await host.service.startProcess(id: "running", processID: "exec") }.value()
            try await Operation { try await host.stop("running") }.value()
            try await Operation { try await host.start("running") }.value()
            try await Operation { try await host.service.delete(id: "deleted", force: true) }.value()
            #expect(await slow.result == nil)
            #expect(Set(try await host.service.list().map(\.id)) == ["slow", "running"])

            await host.runtime.releaseAll()
            try await slow.value()
            #expect(await host.runtime.helpers == ["running"])
        }
    }

    @Test
    func deleteDuringStartWaitsAndRemoves() async throws {
        try await Self.withHost("a") { host in
            await host.runtime.hold(.bootstrap("a"))
            let start = Operation { try await host.bootstrap("a") }
            try await host.reached(.bootstrap("a"))
            let delete = Operation { try await host.service.delete(id: "a", force: true) }
            #expect(try await delete.isBlocked())
            #expect(try await host.service.list().map(\.id) == ["a"])

            await host.runtime.releaseAll()
            try await start.value()
            try await delete.value()
            #expect(try await host.service.list().isEmpty)
            #expect(await host.runtime.helpers.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: host.bundle("a").path))
            await Fixture.expectError(.notFound) { try await host.bootstrap("a") }
        }
    }

    @Test(arguments: [FakeRuntime.Step.bootstrap("a"), .start("a", "a"), .state("a")])
    func deleteWithoutForceDuringStartIsRefused(step: FakeRuntime.Step) async throws {
        try await Self.withHost("a") { host in
            await host.runtime.hold(step)
            let start = Operation {
                try await host.bootstrap("a")
                // The delete waiting for the bootstrap is refused before the process starts.
                try await Task.sleep(for: .milliseconds(50))
                try await host.service.startProcess(id: "a", processID: "a")
            }
            try await host.reached(step)
            let delete = Operation { try await host.service.delete(id: "a", force: false) }
            #expect(try await delete.isBlocked())
            await host.runtime.releaseAll()
            try await start.value()
            await Fixture.expectError(.invalidState) { try await delete.value() }
            #expect(try await host.status("a") == .running)
            #expect(await host.runtime.helpers == ["a"])

            try await host.service.delete(id: "a", force: true)
            #expect(try await host.service.list().isEmpty)
            #expect(await host.runtime.helpers.isEmpty)
        }
    }

    @Test
    func forcedDeleteDuringProcessStartRemoves() async throws {
        try await Self.withHost("a") { host in
            await host.runtime.hold(.start("a", "a"))
            let start = Operation { try await host.start("a") }
            try await host.reached(.start("a", "a"))
            let delete = Operation { try await host.service.delete(id: "a", force: true) }
            #expect(try await delete.isBlocked())
            await host.runtime.releaseAll()
            try await start.value()
            try await delete.value()
            #expect(try await host.service.list().isEmpty)
            #expect(await host.runtime.helpers.isEmpty)
        }
    }

    @Test
    func stopAndExitDuringStartLeaveContainerStopped() async throws {
        try await Self.withHost("a", "b") { host in
            try await host.bootstrap("a")
            try await host.bootstrap("b")
            // Their processes have started, and the service doesn't know yet.
            await host.runtime.hold(.state("a"))
            await host.runtime.hold(.state("b"))
            let starts = ["a", "b"].map { id in Operation { try await host.service.startProcess(id: id, processID: id) } }
            try await host.reached(.state("a"))
            try await host.reached(.state("b"))

            let stop = Operation { try await host.stop("a") }
            await host.runtime.exit("b")
            #expect(try await stop.isBlocked())

            await host.runtime.releaseAll()
            for start in starts {
                try await start.value()
            }
            try await stop.value()
            #expect(try await host.status("a") == .stopped)
            try await Self.eventually("b is stopped") { try await host.status("b") == .stopped }
            try await Self.eventually("helpers are gone") { await host.runtime.helpers.isEmpty }
            try await host.start("a")
            try await host.start("b")
        }
    }

    @Test
    func exitOfEarlierRunIsIgnored() async throws {
        try await Self.withHost("a") { host in
            let id = "a"
            try await host.start(id)
            await host.runtime.hold(.exit(id))
            try await host.stop(id)
            try await host.reached(.exit(id))
            try await host.start(id)

            // The first run's exit is reported only now.
            await host.runtime.release(.exit(id))
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await host.status(id) == .running)
            #expect(await host.runtime.helpers == ["a"])

            // The second run's own exit still counts.
            await host.runtime.exit(id)
            try await Self.eventually("\(id) is stopped") { try await host.status(id) == .stopped }
        }
    }

    @Test
    func stopOfEarlierRunIsIgnored() async throws {
        try await Self.withHost("a") { host in
            try await host.start("a")
            await host.runtime.hold(.stop("a"))
            let stop = Operation { try await host.stop("a") }
            try await host.reached(.stop("a"))
            // It exits by itself and starts again before the stop returns.
            await host.runtime.exit("a")
            try await Self.eventually("a is stopped") { await host.runtime.helpers.isEmpty }
            try await host.start("a")
            await host.runtime.release(.stop("a"))
            try await stop.value()
            #expect(try await host.status("a") == .running)
            #expect(await host.runtime.helpers == ["a"])
        }
    }

    /// The containers holding network `id`, as deleting it sees them.
    private static func containers(on id: String, of host: Host) async throws -> Set<String> {
        try await host.service.withContainerList { containers in
            Set(containers.filter { $0.configuration.networks.contains { $0.network == id } }.map(\.id))
        }
    }

    @Test
    func networkAndVolumeAreInUseDuringStart() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            var configuration = Fixture.configuration(id: "a")
            configuration.mounts = [.volume(name: "data", format: "ext4", source: "/data.img", destination: "/data", options: [])]
            let host = try await Host(appRoot: appRoot, containers: [configuration])
            let volumes = try await VolumesService(
                resourceRoot: FilePath(appRoot.path).appending("volumes"), containersService: host.service, log: Logger(label: "test"))
            _ = try await volumes.create(name: "data", driverOpts: ["size": "8m", "journal": "none"])
            try host.autoRemove("a")

            await host.runtime.hold(.bootstrap("a"))
            let start = Operation { try await host.start("a") }
            try await host.reached(.bootstrap("a"))
            await #expect(throws: VolumeError.self) { try await Operation { try await volumes.delete(name: "data") }.value() }
            #expect(try await Self.containers(on: "default", of: host) == ["a"])
            await host.runtime.releaseAll()
            try await start.value()

            // Both are freed by the container's removal, and deleting them waits for one in progress.
            await host.runtime.hold(.deregister("a"))
            await host.runtime.exit("a")
            try await host.reached(.deregister("a"))
            let delete = Operation { try await volumes.delete(name: "data") }
            #expect(try await delete.isBlocked())
            await host.runtime.releaseAll()
            try await delete.value()
            #expect(try await volumes.list().isEmpty)
            #expect(try await Self.containers(on: "default", of: host).isEmpty)
        }
    }

    @Test
    func createWaitsForTeardown() async throws {
        try await Self.withHost("a", "b") { host in
            // Past the checks of its ID and hostname, a create fails for its runtime.
            @Sendable func create(_ id: String, hostname: String) async throws {
                var configuration = Fixture.configuration(id: id)
                configuration.runtimeHandler = "missing"
                configuration.networks = [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: hostname))]
                try await host.service.create(configuration: configuration, kernel: Fixture.kernel, options: .default)
            }
            // Only a container being torn down is waited for.
            await Fixture.expectError(.exists) { try await create("a", hostname: "other.test.") }
            await Fixture.expectError(.exists) { try await create("c", hostname: "a.test.") }

            try host.autoRemove("a")
            try await host.start("a")
            await host.runtime.hold(.deregister("a"))
            await host.runtime.exit("a")
            try await host.reached(.deregister("a"))

            // Its ID and hostname are taken until it's gone.
            #expect(try await host.status("a") == .stopped)
            #expect(await host.service.calculateDiskUsage().0 == 1)
            let stop = Operation { try await host.stop("a") }
            let operations = [
                Operation { try await create("a", hostname: "other.test.") },
                Operation { try await create("c", hostname: "a.test.") },
            ]
            let delete = Operation { try await host.service.delete(id: "a", force: false) }
            for operation in operations + [delete, stop] {
                #expect(try await operation.isBlocked())
            }
            await host.runtime.releaseAll()
            try await delete.value()
            try await stop.value()
            #expect(try await host.service.list().map(\.id) == ["b"])
            for operation in operations {
                await Fixture.expectError(.notFound) { try await operation.value() }
            }

            // Nor is a container being deleted.
            await host.runtime.hold(.deregister("b"))
            let secondDelete = Operation { try await host.service.delete(id: "b", force: false) }
            try await host.reached(.deregister("b"))
            #expect(try await host.status("b") == .stopped)
            let secondCreate = Operation { try await create("c", hostname: "b.test.") }
            #expect(try await secondCreate.isBlocked())
            await host.runtime.releaseAll()
            try await secondDelete.value()
            await Fixture.expectError(.notFound) { try await secondCreate.value() }
        }
    }

    @Test
    func deleteWaitsForFailedStartOfAutoRemoved() async throws {
        try await Self.withHost("a") { host in
            try host.autoRemove("a")
            await host.runtime.fail(.start("a", "a"))
            await host.runtime.hold(.deregister("a"))
            let start = Operation { try await host.start("a") }
            try await host.reached(.deregister("a"))
            let delete = Operation { try await host.service.delete(id: "a", force: false) }
            #expect(try await delete.isBlocked())

            await host.runtime.releaseAll()
            await #expect(throws: (any Error).self) { try await start.value() }
            try await delete.value()
            #expect(!FileManager.default.fileExists(atPath: host.bundle("a").path))
        }
    }

    @Test
    func failedStartReleasesEverything() async throws {
        try await Self.withHost("a") { host in
            // The last one's helper doesn't stop its process.
            let failures: [[FakeRuntime.Step]] = [
                [.bootstrap("a")], [.start("a", "a")], [.state("a")], [.start("a", "a"), .stop("a")],
            ]
            for steps in failures {
                for step in steps {
                    await host.runtime.fail(step)
                }
                await #expect(throws: (any Error).self) { try await host.start("a") }
                #expect(await host.runtime.helpers.isEmpty)
                #expect(try await host.status("a") == .stopped)
                try await Operation { try await host.start("a") }.value()
                try await host.stop("a")
            }

            // Stopped before its process starts.
            try await host.bootstrap("a")
            try await host.stop("a")
            #expect(await host.runtime.helpers.isEmpty)

            await host.runtime.fail(.start("a", "a"))
            await #expect(throws: (any Error).self) { try await host.start("a") }
            try await Operation { try await host.service.delete(id: "a", force: false) }.value()
            #expect(try await host.service.list().isEmpty)
        }
    }

    @Test
    func mixedOperationsLeaveNothingBehind() async throws {
        let ids = ["a", "b", "c"]
        try await Self.withHost(ids.map { Fixture.configuration(id: $0) }) { host in
            // Whether each succeeds depends on the order; the fake runtime fails if a helper is registered twice.
            let operations = (0..<200).map { _ in
                let id = ids.randomElement()!
                let operation = Int.random(in: 0..<5)
                return Operation {
                    switch operation {
                    case 0, 1, 2: try await host.start(id)
                    case 3: try await host.stop(id)
                    default: await host.runtime.exit(id)
                    }
                }
            }
            for operation in operations {
                try? await operation.value()
                #expect(await operation.result != nil)
            }
            for id in ids {
                try await host.service.delete(id: id, force: true)
            }
            #expect(try await host.service.list().isEmpty)
            try await Self.eventually("helpers are gone") { await host.runtime.helpers.isEmpty }
        }
    }
}
