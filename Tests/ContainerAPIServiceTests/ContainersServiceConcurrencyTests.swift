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
        try await Self.withHost("slow", "running", "deleted", "stopped") { host in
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
            try await Operation { try await host.service.rename(id: "stopped", newId: "renamed") }.value()
            let share = Filesystem.virtiofs(source: host.appRoot.path, destination: "/data", options: [])
            try await Operation { try await host.service.updateMounts(id: "renamed", add: [share], remove: []) }.value()
            #expect(await slow.result == nil)
            #expect(Set(try await host.service.list().map(\.id)) == ["slow", "running", "renamed"])

            await host.runtime.releaseAll()
            try await slow.value()
            #expect(await host.runtime.helpers == ["running"])
        }
    }

    @Test
    func changesWaitForStartAndAreRefused() async throws {
        try await Self.withHost("a") { host in
            await host.runtime.hold(.bootstrap("a"))
            let start = Operation { try await host.bootstrap("a") }
            try await host.reached(.bootstrap("a"))

            let share = Filesystem.virtiofs(source: host.appRoot.path, destination: "/data", options: [])
            let changes = [
                Operation { try await host.service.rename(id: "a", newId: "b") },
                Operation { try await host.service.updateMounts(id: "a", add: [share], remove: []) },
            ]
            for change in changes {
                #expect(try await change.isBlocked())
            }

            await host.runtime.releaseAll()
            try await start.value()
            for change in changes {
                await Fixture.expectError(.invalidState) { try await change.value() }
            }
            #expect(try await host.service.list().map(\.id) == ["a"])
            #expect(try ContainerResource.Bundle(path: host.bundle("a")).configuration.mounts.isEmpty)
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

    /// `a` runs in its own VM, `guest` in that of `pod`, and `pod` starts again in its VM, which `guest` keeps.
    @Test(arguments: ["a", "guest", "pod"])
    func exitOfEarlierRunIsIgnored(id: String) async throws {
        let configurations = [
            Fixture.configuration(id: "a"), Fixture.configuration(id: "pod"), Fixture.guestConfiguration(id: "guest", pod: "pod"),
        ]
        try await Self.withHost(configurations) { host in
            for id in ["a", "pod", "guest"] {
                try await host.start(id)
            }
            await host.runtime.hold(.exit(id))
            try await host.stop(id)
            try await host.reached(.exit(id))
            try await host.start(id)

            // The first run's exit is reported only now.
            await host.runtime.release(.exit(id))
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await host.status(id) == .running)
            #expect(await host.runtime.helpers == ["a", "pod"])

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

    @Test
    func containersSharingVMStartInOrder() async throws {
        let configurations = [Fixture.configuration(id: "pod")] + ["g1", "g2"].map { Fixture.guestConfiguration(id: $0, pod: "pod") }
        try await Self.withHost(configurations) { host in
            try await host.start("pod")
            await host.runtime.hold(.bootstrap("g1"))
            let first = Operation { try await host.start("g1") }
            try await host.reached(.bootstrap("g1"))
            let others = [
                Operation { try await host.start("g2") },
                Operation { try await host.service.startProcess(id: "pod", processID: "exec") },
            ]
            for other in others {
                #expect(try await other.isBlocked())
            }
            #expect(await !host.runtime.steps.contains(.bootstrap("g2")))
            await host.runtime.releaseAll()
            for operation in [first] + others {
                try await operation.value()
            }
            #expect(await host.runtime.helpers == ["pod"])

            // Deleted, its VM keeps running the guests, holding its ID and network, until the last one stops.
            try await host.service.delete(id: "pod", force: true)
            #expect(Set(try await host.service.list().map(\.id)) == ["g1", "g2"])
            #expect(await host.runtime.helpers == ["pod"])
            #expect(try await Self.containers(on: "default", of: host) == ["pod"])

            await host.runtime.hold(.deregister("pod"))
            let stops = ["g1", "g2"].map { id in Operation { try await host.stop(id) } }
            try await host.reached(.deregister("pod"))
            // Its ID is free only once its VM is gone; the rename waits for that.
            let rename = Operation { try await host.service.rename(id: "g1", newId: "pod") }
            #expect(try await rename.isBlocked())
            await host.runtime.releaseAll()
            for stop in stops {
                try await stop.value()
            }
            try await rename.value()
            #expect(await host.runtime.steps.filter { $0 == .deregister("pod") }.count == 1)
            #expect(await host.runtime.helpers.isEmpty)
            #expect(try await Self.containers(on: "default", of: host).isEmpty)
        }
    }

    @Test
    func restartInLiveVMIsOrderedWithGuests() async throws {
        try await Self.withHost([Fixture.configuration(id: "pod"), Fixture.guestConfiguration(id: "guest", pod: "pod")]) { host in
            try await host.start("pod")
            try await host.start("guest")
            try await host.stop("pod")
            #expect(await host.runtime.helpers == ["pod"])

            // The guest stops while the pod's container starts again in the VM, so the VM stays.
            await host.runtime.hold(.start("pod", "pod"))
            let start = Operation { try await host.start("pod") }
            try await host.reached(.start("pod", "pod"))
            let stop = Operation { try await host.stop("guest") }
            #expect(try await stop.isBlocked())
            await host.runtime.releaseAll()
            try await start.value()
            try await stop.value()
            #expect(try await host.status("pod") == .running)
            #expect(await host.runtime.helpers == ["pod"])
            try await host.stop("pod")
            #expect(await host.runtime.helpers.isEmpty)
        }
    }

    @Test
    func guestOperationFollowsRenameOfPod() async throws {
        try await Self.withHost([Fixture.configuration(id: "pod"), Fixture.guestConfiguration(id: "guest", pod: "pod")]) { host in
            try await host.start("pod")
            await host.runtime.hold(.deregister("pod"))
            let stop = Operation { try await host.stop("pod") }
            try await host.reached(.deregister("pod"))
            let rename = Operation { try await host.service.rename(id: "pod", newId: "pod2") }
            #expect(try await rename.isBlocked())
            // It waits for the container it shares the network of, whose ID changes meanwhile.
            let start = Operation { try await host.bootstrap("guest") }
            #expect(try await start.isBlocked())
            await host.runtime.releaseAll()
            try await stop.value()
            try await rename.value()
            await #expect {
                try await start.value()
            } throws: {
                ($0 as? ContainerizationError)?.message.contains("container pod2 must be running") == true
            }
            try await host.start("pod2")
            try await host.start("guest")
            #expect(await host.runtime.helpers == ["pod2"])
        }
    }

    @Test
    func listWaitsForRemovalThroughRenameOfPod() async throws {
        try await Self.withHost([Fixture.configuration(id: "pod"), Fixture.guestConfiguration(id: "guest", pod: "pod")]) { host in
            try await host.start("pod")
            await host.runtime.hold(.deregister("pod"))
            let stop = Operation { try await host.stop("pod") }
            try await host.reached(.deregister("pod"))
            let rename = Operation { try await host.service.rename(id: "pod", newId: "pod2") }
            #expect(try await rename.isBlocked())
            let delete = Operation { try await host.service.delete(id: "guest", force: false) }
            #expect(try await delete.isBlocked())
            let list = Operation {
                let ids = try await host.service.withContainerList { $0.map(\.id) }
                #expect(ids == ["pod2"])
            }
            #expect(try await list.isBlocked())
            await host.runtime.releaseAll()
            for operation in [stop, rename, delete, list] {
                try await operation.value()
            }
        }
    }

    /// The containers holding network `id`, as deleting it sees them.
    private static func containers(on id: String, of host: Host) async throws -> Set<String> {
        try await host.service.withContainerList { NetworksService.containers(referringTo: id, in: $0) }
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
    func reservationsWaitForTeardown() async throws {
        try await Self.withHost("a", "b") { host in
            try host.autoRemove("a")
            try await host.start("a")
            await host.runtime.hold(.deregister("a"))
            await host.runtime.exit("a")
            try await host.reached(.deregister("a"))

            // It isn't found any more, but its ID and hostname are taken until it's gone.
            #expect(try await host.service.list().map(\.id) == ["b"])
            // It is stopped already.
            try await Operation { try await host.stop("a") }.value()
            let rename = Operation { try await host.service.rename(id: "b", newId: "a") }
            #expect(try await rename.isBlocked())
            // Waits for the removal, and leaves the container that takes the ID.
            let delete = Operation { try await host.service.delete(id: "a", force: false) }
            #expect(try await delete.isBlocked())
            await host.runtime.releaseAll()
            try await delete.value()
            try await rename.value()
            #expect(try await host.service.list().map(\.id) == ["a"])
            #expect(try ContainerResource.Bundle(path: host.bundle("a")).configuration.id == "a")
            try await host.start("a")

            // Only a container being torn down is waited for.
            await Fixture.expectError(.exists) {
                try await host.service.create(configuration: Fixture.configuration(id: "a"), kernel: Fixture.kernel, options: .default)
            }

            // Nor is a container being deleted.
            try await host.stop("a")
            await host.runtime.hold(.deregister("a"))
            let secondDelete = Operation { try await host.service.delete(id: "a", force: false) }
            try await host.reached(.deregister("a"))
            #expect(try await host.service.list().isEmpty)
            var other = Fixture.configuration(id: "a")
            other.runtimeHandler = "missing"
            let create = Operation { [other] in
                try await host.service.create(configuration: other, kernel: Fixture.kernel, options: .default)
            }
            #expect(try await create.isBlocked())
            await host.runtime.releaseAll()
            try await secondDelete.value()
            // Past the check of its ID, it fails for its runtime.
            await Fixture.expectError(.notFound) { try await create.value() }
        }
    }

    /// Its process may still run, so it isn't reported stopped, and can be stopped later.
    @Test
    func failedStartWhoseStopFailsKeepsHelper() async throws {
        try await Self.withHost("a") { host in
            await host.runtime.fail(.state("a"))
            await host.runtime.fail(.stop("a"))
            await #expect(throws: (any Error).self) { try await host.start("a") }
            #expect(await host.runtime.helpers == ["a"])
            await Fixture.expectError(.invalidState) { try await host.service.rename(id: "a", newId: "b") }

            try await host.stop("a")
            #expect(await host.runtime.helpers.isEmpty)
            try await host.service.rename(id: "a", newId: "b")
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

    @Test(arguments: ["a", "guest"])
    func failedStartReleasesEverything(id: String) async throws {
        let configurations = [
            Fixture.configuration(id: "a"), Fixture.configuration(id: "pod"), Fixture.guestConfiguration(id: "guest", pod: "pod"),
        ]
        try await Self.withHost(configurations) { host in
            try await host.start("pod")
            await host.runtime.fail(.bootstrap(id))
            await #expect(throws: (any Error).self) { try await host.start(id) }
            #expect(await host.runtime.helpers == ["pod"])

            // It is stopped, not starting, and starts again.
            try await Operation { try await host.service.rename(id: id, newId: "renamed") }.value()
            try await Operation { try await host.start("renamed") }.value()
            try await host.stop("renamed")

            for step in [FakeRuntime.Step.start("renamed", "renamed"), .state("renamed")] {
                await host.runtime.fail(step)
                await #expect(throws: (any Error).self) { try await host.start("renamed") }
                #expect(await host.runtime.helpers == ["pod"])
            }
            try await Operation { try await host.start("renamed") }.value()
            try await host.stop("renamed")

            // Stopped before its process starts.
            try await host.bootstrap("renamed")
            try await host.stop("renamed")
            #expect(await host.runtime.helpers == ["pod"])

            // Its helper is gone.
            await host.runtime.fail(.start("renamed", "renamed"), .interrupted)
            await host.runtime.fail(.stop("renamed"), .interrupted)
            await #expect(throws: (any Error).self) { try await host.start("renamed") }
            try await Operation { try await host.start("renamed") }.value()
            try await host.stop("renamed")

            await host.runtime.fail(.start("renamed", "renamed"))
            await #expect(throws: (any Error).self) { try await host.start("renamed") }
            try await Operation { try await host.service.delete(id: "renamed", force: false) }.value()
            #expect(await host.runtime.helpers == ["pod"])
            #expect(try await host.service.list().contains { $0.id == "renamed" } == false)
        }
    }

    @Test
    func mixedOperationsLeaveNothingBehind() async throws {
        let guests = ["g1", "g2", "g3"]
        let singles = ["a", "b", "c"]
        let configurations =
            (["pod"] + singles).map { Fixture.configuration(id: $0) } + guests.map { Fixture.guestConfiguration(id: $0, pod: "pod") }
        try await Self.withHost(configurations) { host in
            // Whether each succeeds depends on the order; the fake runtime fails if a helper is registered twice.
            let operations = (0..<200).map { _ in
                let id = (["pod"] + guests + singles).randomElement()!
                let operation = Int.random(in: 0..<6)
                return Operation {
                    switch operation {
                    case 0, 1, 2: try await host.start(id)
                    case 3: try await host.stop(id)
                    case 4: await host.runtime.exit(id)
                    default: try await host.service.updateMounts(id: id, add: [.tmpfs(destination: "/tmp", options: [])], remove: [])
                    }
                }
            }
            for operation in operations {
                try? await operation.value()
                #expect(await operation.result != nil)
            }
            for id in guests + singles + ["pod"] {
                try await host.service.delete(id: id, force: true)
            }
            #expect(try await host.service.list().isEmpty)
            try await Self.eventually("helpers are gone") { await host.runtime.helpers.isEmpty }
        }
    }
}
